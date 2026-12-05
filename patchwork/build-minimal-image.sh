#!/bin/sh
set -eu

here=$(realpath "$(dirname "$0")")
tree="$here"
cd "$tree"

os_reldate="$(sysctl -n kern.osreldate)"
v_maj="${os_reldate%[0-9][0-9][0-9][0-9][0-9]}"
arch="$(sysctl -n hw.machine_arch)"

requested_maj="$v_maj"
requested_arch="$arch"
if [ -n "${ABI:-}" ]; then
    if [ -z "${OSVERSION:-}" ]; then
        echo "error: must set OSVERSION with ABI" >&2
        exit 2
    fi
    requested_maj="${ABI#*:}"
    requested_arch="${requested_maj#*:}"
    requested_maj="${requested_maj%:*}"
fi

repo_conf="${REPO_CONF:-release}"
if [ "$requested_maj" = "14" ]; then
    repo_conf=14-"$repo_conf"
fi

export ABI="${ABI:-FreeBSD:$requested_maj:$requested_arch}"
export OSVERSION="${OSVERSION:-$os_reldate}"

log() { echo "build.sh: $*" >&2; }
die() { echo "build.sh: $*" >&2; exit 1; }

bootstrap_bid=
bootstrap_cid=
bootstrap_jid=
jail_root=

on_exit() {
    status="$?"
    if [ -n "$bootstrap_jid" ]; then
        jail -r "$bootstrap_jid"
        umount -f "$jail_root/dev"
    fi
    if [ -n "$bootstrap_cid" ]; then
        if [ "$status" -eq 0 ]; then
            podman rm "$bootstrap_cid"
        else
            log "build failed; left $bootstrap_cid in place"
            log "remove with: podman rm $bootstrap_cid"
        fi
    fi
    if [ -n "$bootstrap_bid" ]; then
        podman rmi "$bootstrap_bid"
    fi
}
trap on_exit EXIT

check_podman() {
    command -v podman >/dev/null 2>&1 || \
        die "podman not found (pkg install podman)"
}

check_jail() {
    if [ "$(sysctl -n security.jail.jailed)" != 1 ]; then
        return
    fi

    # podman calls chroot(2) with directory descriptors
    # still open, which only works with the value 2. It cannot be set from a
    # jail, and it is a host setting, so only report it.
    value=$(sysctl -n kern.chroot_allow_open_directories)
    [ "$value" = 2 ] ||
        die "kern.chroot_allow_open_directories is $value, must be 2" \
            "(set it on the host: sysctl kern.chroot_allow_open_directories=2," \
            "and keep it in /etc/sysctl.conf; this script will not change it)"

    #TODO check extattr

    if ! jail -c path=/ command=/usr/bin/true; then
        die "inside a jail that cannot create jails at all:" \
            " (children.max is 0, or the jail is not allowed to" \
            "create child jails)"
    fi

    missing=
    for allow in allow.mount allow.mount.devfs allow.mount.fdescfs \
            allow.mount.nullfs allow.mount.tmpfs allow.chflags \
            allow.raw_sockets; do
        if ! jail -c path=/ command=/usr/bin/true "$allow=true"; then
            missing="${missing:+$missing }$allow"
        fi
    done
    if [ -n "$missing" ]; then
        die "inside a jail that lacks the parameters a container build needs:" \
            "$missing (add them to the jail's configuration)"
    fi

    if ! jail -c path=/ command=/usr/bin/true allow.mount.zfs=true; then
        log "note: no allow.mount.zfs; needed if podman uses the zfs storage driver"
    fi
}

prepare_jail() {
    jail_root="$(podman mount "$bootstrap_cid")"
    mkdir -p "$jail_root"/dev "$jail_root"/etc
    cp /etc/resolv.conf "$jail_root"/etc/
    mkdir -p "$jail_root"/usr/local/etc/pkg/repos
    cp FreeBSD-"$repo_conf".conf "$jail_root"/usr/local/etc/pkg/repos/FreeBSD.conf
    printf 'PKG_RWHICH_DATABASE: NO;\n' > "$jail_root"/usr/local/etc/pkg.conf
    pkg --rootdir "$jail_root" \
        -C "$jail_root"/usr/local/etc/pkg.conf \
        -R "$jail_root"/usr/local/etc/pkg/repos \
        -o RUN_SCRIPTS=no install -y \
        FreeBSD-runtime FreeBSD-pkg-bootstrap FreeBSD-caroot
    pkg --rootdir "$jail_root" \
        -C "$jail_root"/usr/local/etc/pkg.conf \
        -R "$jail_root"/usr/local/etc/pkg/repos \
        -o RUN_SCRIPTS=no install -Ay \
        FreeBSD-certctl FreeBSD-openssl FreeBSD-openssl-lib
    jail_opt="persist allow.chflags ip4=inherit ip6=inherit"
    if [ "$(sysctl -n security.jail.jailed)" != 1 ]; then
        jail_opt="$jail_opt mount.devfs"
    else
        mount -t devfs devfs "$jail_root/dev"
    fi
    bootstrap_jid="$(jail -ci path="$jail_root" $jail_opt)"
    log "prepare runtime environment"
    jexec "$bootstrap_jid" pwd_mkdb /etc/master.passwd
    jexec "$bootstrap_jid" certctl rehash
    log "bootstrap jail $bootstrap_jid ready on $jail_root"
}

check_podman
check_jail

#TODO check policy.json (import fails with default reject policy)
bootstrap_bid="$(podman import -q - < /dev/null)"

if [ -z "$bootstrap_bid" ]; then
    echo "importing the bootstrap image failed" >&2
    exit 1
fi

bootstrap_cid="$(podman create --quiet --network=none --no-hosts "$bootstrap_bid")"

if [ -z "$bootstrap_cid" ]; then
    echo "creating bootstrap container failed" >&2
    exit 1
fi

prepare_jail

pkg -j "$bootstrap_jid" upgrade --no-repo-update -fy

pkg -j "$bootstrap_jid" install --no-repo-update -y -r FreeBSD-base \
    FreeBSD-caroot FreeBSD-openssl FreeBSD-zoneinfo \
    FreeBSD-runtime FreeBSD-rc FreeBSD-mtree FreeBSD-fetch \
    FreeBSD-libucl FreeBSD-libexecinfo FreeBSD-kerberos-lib \
    FreeBSD-pkg-bootstrap FreeBSD-certctl FreeBSD-openssl

pkg -j "$bootstrap_jid" install --no-repo-update -fy -r FreeBSD-base \
    FreeBSD-certctl

jexec "$bootstrap_jid" certctl rehash
jexec "$bootstrap_jid" service ldconfig start

tag="$(jexec "$bootstrap_jid" freebsd-version)"

tar -C "$jail_root" -cf - --one-file-system --no-read-sparse \
    --exclude etc/resolv.conf \
    --exclude var/cache/pkg \
    --exclude var/db/pkg/repos \
    --exclude var/run/.containerenv . | \
    podman import -c 'CMD /bin/sh' - freebsd-minimal:"$tag"

podman tag freebsd-minimal:"$tag" freebsd-minimal:latest
