#!/bin/sh
set -eu

# Apply per-VM settings from the kernel command line, the way the FreeBSD
# fwcfg rc script applies them from the loader environment.
#
#   tz=Europe/Vienna
#   fwcfg.timezone=Europe/Vienna
#   fwcfg.swap.enable=NO
#   fwcfg.swap.size=4G
#   fwcfg.search.0=example.lan
#   nameserver=10.0.0.1

cmdline_get()
{
    for arg in $(cat /proc/cmdline); do
        case "$arg" in
        "$1"=*) printf '%s\n' "${arg#*=}"; return 0 ;;
        esac
    done
    return 1
}

size_to_mib()
{
    case "$1" in
    *[Gg]) echo $((${1%[Gg]} * 1024)) ;;
    *[Mm]) echo "${1%[Mm]}" ;;
    *) echo "$1" ;;
    esac
}

link_to()
{
    [ "$(readlink "$2" 2>/dev/null || true)" = "$1" ] || ln -sfn "$1" "$2"
}

fwcfg_hostname()
{
    hostname="$(uname -n)"
    [ -n "$hostname" ] || return 0

    printf '%s\n' "$hostname" > /etc/hostname

    [ -e /etc/hosts ] || : > /etc/hosts
    sed -i '/^127\.0\.1\.1[[:space:]]/d' /etc/hosts

    grep -q '^127\.0\.0\.1[[:space:]].*localhost' /etc/hosts ||
        printf '127.0.0.1 localhost\n' >> /etc/hosts
    grep -q '^::1[[:space:]].*localhost' /etc/hosts ||
        printf '::1 localhost ip6-localhost ip6-loopback\n' >> /etc/hosts
    printf '127.0.1.1 %s\n' "$hostname" >> /etc/hosts

    if [ "$(systemctl is-enabled systemd-resolved 2>/dev/null)" = "enabled" ]; then
        link_to ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
    fi
}

fwcfg_dns()
{
    nameservers=
    for arg in $(cat /proc/cmdline); do
        case "$arg" in
        nameserver=*) nameservers="$nameservers${nameservers:+ }${arg#*=}" ;;
        esac
    done

    search=
    index=0
    while :; do
        domain="$(cmdline_get "fwcfg.search.$index" || true)"
        [ -n "$domain" ] || break
        search="$search${search:+ }$domain"
        index=$((index + 1))
    done

    [ -n "$nameservers$search" ] || return 0

    # with systemd-resolved the search domains are set globally, the
    # nameservers are passed to it by systemd-networkd already
    if [ "$(systemctl is-enabled systemd-resolved 2>/dev/null)" = enabled ]; then
        [ -z "$search" ] && return 0
        mkdir -p /etc/systemd/resolved.conf.d
        printf '[Resolve]\nDomains=%s\n' "$search" \
            > /etc/systemd/resolved.conf.d/fwcfg.conf
        systemctl try-restart systemd-resolved || true
        return 0
    fi

    # /etc/resolv.conf is managed somewhere else here
    [ -L /etc/resolv.conf ] && return 0

    tmp=/etc/resolv.conf.fwcfg
    {
        if [ -n "$search" ]; then
            printf 'search %s\n' "$search"
        fi
        if [ -n "$nameservers" ]; then
            for nameserver in $nameservers; do
                printf 'nameserver %s\n' "$nameserver"
            done
        else
            grep -v '^[[:space:]]*\(search\|domain\)[[:space:]]' \
                /etc/resolv.conf 2>/dev/null || true
        fi
    } > "$tmp" && mv -f "$tmp" /etc/resolv.conf
}

fwcfg_timezone()
{
    tz="$(cmdline_get tz || true)"
    [ -n "$tz" ] || tz="$(cmdline_get fwcfg.timezone || true)"
    [ -n "$tz" ] || return 0

    zone="/usr/share/zoneinfo/$tz"
    if [ ! -r "$zone" ]; then
        echo "fwcfg: unknown timezone: $tz" >&2
        return 0
    fi

    link_to "$zone" /etc/localtime
    printf '%s\n' "$tz" > /etc/timezone
}

fwcfg_swap()
{
    enable="$(cmdline_get fwcfg.swap.enable || true)"
    case "$enable" in
    [Nn][Oo]|[Oo][Ff][Ff]|0) return 0 ;;
    esac

    size_mib="$(cmdline_get fwcfg.swap.size || true)"
    if [ -n "$size_mib" ]; then
        size_mib="$(size_to_mib "$size_mib")"
    else
        mem_kb="$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)"
        avail_kb="$(df -Pk / | awk 'NR == 2 { print $4 }')"
        target_kb="$mem_kb"
        [ "$target_kb" -le 8388608 ] || target_kb=8388608
        limit_kb=$((avail_kb / 2))
        [ "$target_kb" -le "$limit_kb" ] || target_kb="$limit_kb"
        [ "$target_kb" -ge 262144 ] || target_kb=262144
        size_mib=$((target_kb / 1024))
    fi
    [ "$size_mib" -ge 1 ] || return 0

    if pool="$(zfs list -H -o name / 2>/dev/null)"; then
        pool="${pool%%/*}"
        zvol="$pool/swap"
        zfs list "$zvol" >/dev/null 2>&1 ||
            zfs create -V "${size_mib}M" -o compression=off \
                -o sync=disabled "$zvol"
        swap_dev="/dev/zvol/$zvol"
    else
        if [ ! -e /swapfile ]; then
            fallocate -l "${size_mib}M" /swapfile 2>/dev/null ||
                dd if=/dev/zero of=/swapfile bs=1M count="$size_mib" 2>/dev/null
            chmod 600 /swapfile
        fi
        swap_dev="$(losetup -j /swapfile 2>/dev/null |
            sed -n '1s/:.*//p')"
        if [ -z "$swap_dev" ]; then
            swap_dev="$(losetup -f --show /swapfile)" || return 0
        fi
    fi

    if command -v cryptsetup >/dev/null 2>&1; then
        if ! cryptsetup status swap >/dev/null 2>&1; then
            if ! cryptsetup open --type plain --cipher aes-xts-plain64 \
                --key-size 512 --key-file /dev/urandom \
                --keyfile-size 64 "$swap_dev" swap; then
                echo "fwcfg: could not set up encrypted swap" >&2
                return 0
            fi
        fi
        swap_dev=/dev/mapper/swap
    fi

    if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$swap_dev"; then
        return 0
    fi

    if ! mkswap "$swap_dev" >/dev/null; then
        echo "fwcfg: mkswap $swap_dev failed" >&2
        return 0
    fi
    if ! swapon "$swap_dev"; then
        echo "fwcfg: swapon $swap_dev failed" >&2
        return 0
    fi
}

fwcfg_boot()
{
    manifest=/usr/lib/fwcfg/boot.sha256
    if ! [ -r "$manifest" ]; then return; fi

    for link in /boot/*; do
        case "${link##*/}" in
        vmlinuz|initrd.img) ;;
        *) continue ;;
        esac
        [ -L "$link" ] || continue
        [ -e "$link" ] && continue

        target="$(readlink "$link")"
        case "$target" in
        /*) dst="$target" ;;
        *)  dst="/boot/$target" ;;
        esac

        base="${dst##*/}"
        case "$base" in
        vmlinuz-*)
            kver="${base#vmlinuz-}"
            src="/boot/efi/ubuntu/$kver/linux"
            mode=600
            ;;
        initrd.img-*)
            kver="${base#initrd.img-}"
            src="/boot/efi/ubuntu/$kver/$base"
            mode=644
            ;;
        *)
            continue
            ;;
        esac

        if [ ! -r "$src" ]; then
            echo "fwcfg: no $src for $link" >&2
            continue
        fi

        rel="${src#/boot/efi/}"
        expected="$(awk -v f="$rel" '$2 == f { print $1; exit }' "$manifest")"
        if [ -z "$expected" ] ||
            [ "$(sha256sum "$src" | cut -d' ' -f1)" != "$expected" ];
        then
            echo "fwcfg: checksum mismatch for $src" >&2
            continue
        fi

        install -m "$mode" -o root -g root "$src" "$dst" || continue
    done
}

fwcfg_sshkeys()
{
    [ -e /etc/ssh/ssh_host_ed25519_key ] && return 0
    ssh-keygen -A
}

fwcfg_zpool_reguid()
{
    [ -e /var/lib/fwcfg/zpool.reguid ] && return 0
    command -v zpool >/dev/null 2>&1 || return 0

    reguided=

    for pool in $(zpool list -H -o name 2>/dev/null); do
        zpool reguid "$pool" || continue
        reguided="$pool"
    done

    [ -n "$reguided" ] || return 0

    mkdir -p /var/lib/fwcfg
    : > /var/lib/fwcfg/zpool.reguid
}

fwcfg_sshkeys
fwcfg_hostname
fwcfg_dns
fwcfg_timezone
fwcfg_boot
fwcfg_zpool_reguid
fwcfg_swap
