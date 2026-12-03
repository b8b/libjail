#!/bin/sh
set -eu

# network: attach the guest to the host's egress interface through netgraph,
# with the egress MAC and the same address configuration the host has.
egress="${EGRESS_IFACE:-}"
gateway="${EGRESS_GATEWAY:-}"
if [ -z "$egress" ] || [ -z "$gateway" ]; then
    default_route="$(route -n get default 2>/dev/null || true)"
    if [ -z "$egress" ]; then
        egress="$(printf '%s\n' "$default_route" | awk '/interface:/{print $2}')"
    fi
    if [ -z "$gateway" ]; then
        gateway="$(printf '%s\n' "$default_route" | awk '/gateway:/{print $2}')"
    fi
fi
: "${egress:=eth0}"

vm_name="${VM_NAME:-$(hostname)}"
vm_if_config="$(ifconfig -f inet:cidr -f ether:colon "$egress")"
vm_mac="${vm_if_config#*[[:space:]]ether[[:space:]]}"
vm_mac="${vm_mac%%[[:space:]]*}"
vm_cidr="$(printf '%s\n' "$vm_if_config" |
    awk '/[[:space:]]inet[[:space:]]/ { sub(/.*inet[[:space:]]+/, ""); print $1; exit }')"
vm_prefix="${vm_cidr##*/}"
vm_gateway="$gateway"
vm_if_ip=
vm_if_mask=
if [ -n "$vm_cidr" ]; then
    vm_if_ip="${vm_cidr%%/*}"
    vm_if_mask="$(awk -v p="$vm_prefix" 'BEGIN {
        for (i = 0; i < 4; i++) {
            o = p - i * 8
            if (o >= 8)
                b = 255
            else if (o <= 0)
                b = 0
            else {
                x = 1
                for (j = 0; j < 8 - o; j++)
                    x *= 2
                b = 256 - x
            }
            printf "%s%d", (i ? "." : ""), b
        }
        printf "\n"
    }')"
fi

vm_dns="$(awk '/^[[:space:]]*nameserver[[:space:]]/ {
    printf "%s%s", sep, $2
    sep = ","
}' /etc/resolv.conf 2>/dev/null || true)"

vm_search="$(awk '/^[[:space:]]*search[[:space:]]/ {
    $1 = ""
    sub(/^[[:space:]]+/, "")
    printf "%s", $0
    exit
}' /etc/resolv.conf 2>/dev/null || true)"

img_dir=/work
mkdir -p "$img_dir"

esp_image="$img_dir"/disk0.img
root_image="$img_dir"/disk1.img
disk2_image="$img_dir"/disk2.img

if ! [ -e "$root_image" ]; then
    makefs -t zfs -s "${ROOT_SIZE:-10g}" -D -N /vm/disk1/etc \
        -F /vm/disk1/etc/mtree/root.mtree \
        -o poolname=zroot \
        -o rootpath=/ \
        -o bootfs=zroot/ROOT/default \
        -o 'fs=zroot;mountpoint=none' \
        -o 'fs=zroot/ROOT;mountpoint=none' \
        -o 'fs=zroot/ROOT/default;mountpoint=/;canmount=noauto;compression=on' \
        "$root_image" /vm/disk1
    printf '%s\n' \
        "vfs.root.mountfrom=zfs:zroot/ROOT/default" > \
        "$root_image".env
fi

if ! [ -e "$disk2_image" ]; then
    truncate -s "${DISK2_SIZE:-10g}" "$disk2_image"
fi

if ! [ -e "$esp_image" ]; then
    espadm --image "$esp_image" --source /vm/disk1/boot/efi
fi

do_bhyveload()
{
    set -- -m "${MEM_SIZE:-1g}" -h /vm/disk1 \
        -e "fwcfg.hostname=$vm_name" \
        -e "fwcfg.netif.hwaddr=$vm_mac"

    if [ -n "$vm_if_ip" ]; then
        set -- "$@" -e "fwcfg.netif.ip=$vm_if_ip" \
                    -e "fwcfg.netif.netmask=$vm_if_mask"
    else
        set -- "$@" -e "fwcfg.netif.dhcp=YES"
    fi

    if [ -n "$vm_gateway" ]; then
        set -- "$@" -e "fwcfg.netif.gateway=$vm_gateway"
    fi

    i=0
    for nameserver in $(printf '%s' "$vm_dns" | tr ',' ' '); do
        set -- "$@" -e "fwcfg.nameserver.$i=$nameserver"
        i=$((i + 1))
    done

    if [ -n "$vm_search" ]; then
        set -- "$@" -e "fwcfg.search.0=$vm_search"
    fi

    if [ -e "$root_image".env ]; then
        local IFS="
"
        for line in $(cat "$root_image".env); do
            set -- "$@" -e "$line"
        done
    fi

    if [ -n "${TZ:-}" ]; then
        set -- "$@" -e "tz=$TZ"
    fi

    bhyveload "$@" "vm-$vm_name"
}

. /tpm2-secrets-encrypt.sh

# phase 1: host-controlled TPM, seal a fresh age identity, build the ESP bundle
tpm_secrets_encrypt /var/run/secrets "$esp_image"

# phase 2: swtpm control channel only (no --server)
tpm_start_bhyve

do_bhyveload

exec /usr/sbin/bhyve -ADHu \
  -m "${MEM_SIZE:-1g}" \
  -c "${NCPU:-2}" \
  -l com1,stdio \
  -s 0,hostbridge \
  -s 1:0,virtio-blk,"$esp_image" \
  -s 2:0,virtio-blk,"$root_image" \
  -s 3:0,virtio-blk,"$disk2_image" \
  -s 4:0,virtio-net,netgraph,path="$egress":,peerhook=lower,mac="$vm_mac" \
  -s 5,virtio-rnd \
  -s 31,lpc \
  -l "tpm,swtpm,$tpm_data,ctrl_path=$tpm_ctrl" \
  "vm-$vm_name" 2>/var/log/bhyve.log
