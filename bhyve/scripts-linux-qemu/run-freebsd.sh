#!/bin/sh
set -eu

# a locally administered mac (qemu's 52:54:00 oui) in front of the nic
vm_mac="${VM_MAC:-}"
if [ -z "$vm_mac" ]; then
    vm_mac_rnd="$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
    vm_mac="52:54:00:$(printf '%s' "$vm_mac_rnd" | sed -e 's/../&:/g' -e 's/:$//')"
fi

img_dir=/work
mkdir -p "$img_dir"

if ! [ -e "$img_dir"/vm.vars ]; then
    cp /usr/share/OVMF/OVMF_VARS_4M.fd "$img_dir"/vm.vars
fi

esp_image="$img_dir"/disk0.img
root_image="$img_dir"/disk1.img
disk2_image="$img_dir"/disk2.img

if ! [ -e "$root_image" ]; then
    makefs -t ffs -N /vm/disk1/etc \
        -F /vm/disk1/etc/mtree/root.mtree "$root_image" /vm/disk1
    truncate -s +"${ROOT_SIZE:-10g}" "$root_image"
    printf '%s\n%s\n' \
        "rootdev=disk1:" \
        "vfs.root.mountfrom=ufs:/dev/diskid/DISK-DSK1" > \
        "$root_image".env
fi

if ! [ -e "$disk2_image" ]; then
    truncate -s "${DISK2_SIZE:-10g}" "$disk2_image"
fi

if ! [ -e "$esp_image" ]; then
    espadm --image "$esp_image" --source /vm/disk1/boot/efi
fi

rm -Rf /tmp/esp
mkdir -p /tmp/esp/EFI/freebsd
cat > /tmp/esp/EFI/freebsd/loader.env <<EOF
fwcfg.hostname=$(hostname)
fwcfg.netif.hwaddr=$vm_mac
fwcfg.netif.dhcp=YES
$(if [ -r "$root_image".env ]; then cat "$root_image".env; fi)
$(if [ -n "${TZ:-}" ]; then printf 'tz=%s\n' "$TZ"; fi)
EOF
espadm --image "$esp_image" --add /tmp/esp --force

. /tpm2-secrets-encrypt.sh

# phase 1: host-controlled TPM, seal a fresh age identity, build the ESP bundle
tpm_secrets_encrypt /run/secrets "$esp_image"

# phase 2: swtpm control channel only (no --server)
tpm_start

exec qemu-system-x86_64 -nographic -accel kvm -no-reboot \
    -m "${MEM_SIZE:-1g}" \
    -cpu "${CPU_MODEL:-max}" \
    -smp "${NCPU:-2}" \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file="$img_dir"/vm.vars \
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
