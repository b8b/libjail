#!/bin/sh
set -eu

# a locally administered mac (qemu's 52:54:00 oui) in front of the nic
vm_mac="${VM_MAC:-}"
if [ -z "$vm_mac" ]; then
    vm_mac_rnd="$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
    vm_mac="52:54:00:$(printf '%s' "$vm_mac_rnd" | sed -e 's/../&:/g' -e 's/:$//')"
fi
vm_iface="${VM_IFACE:-fwcfg0}"

img_dir=/work
mkdir -p "$img_dir"

esp_image="$img_dir"/disk0.img
root_image="$img_dir"/disk1.img
disk2_image="$img_dir"/disk2.img

if ! [ -e "$root_image" ]; then
    mke2fs -q -t ext4 -F -L rootfs -O ^orphan_file -d /vm/disk1 "$root_image" "${ROOT_SIZE:-10g}"
    echo "root=LABEL=rootfs rw nomodeset" > "$root_image".env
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
netcfg="ifname=$vm_iface:$vm_mac ip=$vm_iface:dhcp systemd.hostname=$(hostname)"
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
tpm_secrets_encrypt /run/secrets "$esp_image"

# phase 2: swtpm control channel only (no --server)
tpm_start

exec qemu-system-x86_64 -nographic -accel kvm -no-reboot \
    -m "${MEM_SIZE:-1g}" \
    -cpu "${CPU_MODEL:-max}" \
    -smp "${NCPU:-2}" \
    -kernel /vm/disk1/boot/vmlinuz \
    -initrd /vm/disk1/boot/initrd.img \
    -append "$cmdline" \
    -chardev socket,id=chrtpm,path="$tpm_ctrl" \
    -tpmdev emulator,id=tpm0,chardev=chrtpm \
    -device tpm-tis,tpmdev=tpm0 \
    -drive file="$esp_image",format=raw,if=none,id=d_esp \
    -device virtio-blk-pci,drive=d_esp,serial=DSK0 \
    -drive file="$root_image",format=raw,if=none,id=d_root \
    -device virtio-blk-pci,drive=d_root,serial=DSK1 \
    -drive file="$disk2_image",format=raw,if=none,id=d_disk2 \
    -device virtio-blk-pci,drive=d_disk2,serial=DSK2 \
    -nic user,model=virtio-net-pci,mac="$vm_mac",net=10.0.22.0/24,hostfwd=tcp::2222-:22
