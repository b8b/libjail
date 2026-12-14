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
vm_iface="${VM_IFACE:-fwcfg0}"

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
    for (i = 2; i <= NF; i++) {
        printf "%s%s", sep, $i
        sep = ","
    }
}' /etc/resolv.conf 2>/dev/null || true)"

img_dir=/work
mkdir -p "$img_dir"

esp_image="$img_dir"/disk0.img
root_image="$img_dir"/disk1.img
disk2_image="$img_dir"/disk2.img
device_map="$img_dir"/device.map

if ! [ -e "$root_image" ]; then
    if tar tf /vm/disk1/boot/initrd.img usr/sbin/zpool >/dev/null 2>&1; then
        makefs -t zfs -s "${ROOT_SIZE:-10g}" \
            -o poolname=zroot \
            -o rootpath=/ \
            -o bootfs=zroot/ROOT/default \
            -o 'fs=zroot;mountpoint=none' \
            -o 'fs=zroot/ROOT;mountpoint=none' \
            -o 'fs=zroot/ROOT/default;mountpoint=/;canmount=noauto;compression=on' \
            "$root_image" /vm/disk1
        echo "root=zfs:zroot/ROOT/default rw nomodeset" > "$root_image".env
    else
        mke2fs -q -t ext4 -F -L rootfs -O ^orphan_file -d /vm/disk1 "$root_image" "${ROOT_SIZE:-10g}"
        echo "root=LABEL=rootfs rw nomodeset" > "$root_image".env
    fi
fi

if ! [ -e "$disk2_image" ]; then
    truncate -s "${DISK2_SIZE:-10g}" "$disk2_image"
fi

if ! [ -e "$esp_image" ]; then
    espadm --image "$esp_image" --source /vm/disk1/boot/efi
fi

rootdev=
if [ -r "$root_image".env ]; then
    rootdev="$(cat "$root_image".env)"
fi

# panic only for ext4: rootflags=errors=panic
panic="panic=-1 reboot=triple oops=panic panic_on_oops=1"
if [ -n "$vm_if_ip" ]; then
    ipcfg="ip=$vm_if_ip::$vm_gateway:$vm_if_mask::$vm_iface:none"
else
    ipcfg="ip=$vm_iface:dhcp"
fi

dns=
for nameserver in $(printf '%s' "$vm_dns" | tr ',' ' '); do
    dns="$dns nameserver=$nameserver"
done

domain_cfg=
index=0
for domain in $(printf '%s' "$vm_search" | tr ',' ' '); do
    domain_cfg="$domain_cfg fwcfg.search.$index=$domain"
    index=$((index + 1))
done

netcfg="ifname=$vm_iface:$vm_mac $ipcfg systemd.hostname=$vm_name$dns$domain_cfg"
tzcfg=
[ -z "${TZ:-}" ] || tzcfg="tz=$TZ"

break=
case ":${DEBUG:-}:" in
*":initrd:"*)
    break="rd.info rd.debug rd.shell rd.retry=10 rd.break=pre-pivot"
    ;;
esac

#console="console=tty0 console=ttyS0,115200n8 quiet"
console="console=tty0 console=ttyS0,115200n8"
cmdline="$rootdev $console $panic $netcfg $tzcfg $break"

. /tpm2-secrets-encrypt.sh

# phase 1: host-controlled TPM, seal a fresh age identity, build the ESP bundle
tpm_secrets_encrypt /var/run/secrets "$esp_image"

# phase 2: swtpm with data + control channels for bhyve's TPM backend
tpm_start_bhyve

mem_mb="${MEM_SIZE:-1g}"
case "$mem_mb" in
*[Gg]) mem_mb=$((${mem_mb%[Gg]} * 1024)) ;;
*[Mm]) mem_mb="${mem_mb%[Mm]}" ;;
esac

printf '%s\n' \
    "linux /vm/disk1/boot/vmlinuz $cmdline" \
    'initrd /vm/disk1/boot/initrd.img' \
    'boot' |
    grub-bhyve -n -r host -M "$mem_mb" "vm-$vm_name"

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
