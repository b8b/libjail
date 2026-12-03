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

img_dir=/work
mkdir -p "$img_dir"

esp_image="$img_dir"/disk0.img
root_image="$img_dir"/disk1.img
disk2_image="$img_dir"/disk2.img

if ! [ -e "$root_image" ]; then
    truncate -s "${ROOT_SIZE:-10g}" "$root_image"
fi

if ! [ -e "$disk2_image" ]; then
    truncate -s "${DISK2_SIZE:-10g}" "$disk2_image"
fi

. /tpm2-secrets-encrypt.sh

# phase 1: host-controlled TPM, seal a fresh age identity, build the ESP bundle
tpm_secrets_encrypt /var/run/secrets "$esp_image"

# phase 2: swtpm with data + control channels for bhyve's TPM backend
tpm_start_bhyve

# EFI boot from the install ISO; the ISO is exposed as an AHCI CD.
exec /usr/sbin/bhyve -ADHu \
  -m "${MEM_SIZE:-1g}" \
  -c "${NCPU:-2}" \
  -l com1,stdio \
  -l bootrom,/usr/local/share/uefi-firmware/BHYVE_UEFI.fd \
  -s 0,hostbridge \
  -s 1:0,virtio-blk,"$esp_image" \
  -s 2:0,virtio-blk,"$root_image" \
  -s 3:0,virtio-blk,"$disk2_image" \
  -s 4:0,virtio-net,netgraph,path="$egress":,peerhook=lower,mac="$vm_mac" \
  -s 5,virtio-rnd \
  -s 6:0,ahci-cd,/vm/cd0.iso \
  -s 31,lpc \
  -l "tpm,swtpm,$tpm_data,ctrl_path=$tpm_ctrl" \
  "vm-$vm_name" 2>/var/log/bhyve.log
