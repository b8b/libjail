# bhyve

Bhyve VMs as container images. A VM is started the way a container is.

```shell
podman run --rm -it \
    --annotation org.freebsd.jail.allow.vmm=true \
    --mount type=image,src=freebsd-miniboot,dst=/vm/disk1 \
    --secret authorized_keys:authorized_keys:freebsd \
    bhyve /run-freebsd.sh
```

## Expected layout

None of these images contains disks; disks are made from a tree at start:

- `/vm/disk1/boot/efi` — contents of the EFI system partition
- `/vm/disk1/boot/vmlinuz` - kernel started by `run-linux.sh`
- `/vm/disk1/boot/initrd.img` - initrd image attached by `run-linux.sh`
- `/vm/disk1` — guest root filesystem
- `/vm/disk1/etc/mtree.root.mtree` — mtree manifest (only `run-freebsd.sh`)
- `/vm/cd0.iso` - ISO image used by `run-iso.sh`

## Build

```sh
cd bhyve
podman build -f bhyve.dockerfile -t bhyve .
podman build -f freebsd-miniboot.dockerfile -t freebsd-miniboot .
```

## SSH keys on the TPM

Guests get a TPM (`-l tpm,swtpm,...`, TPM 2.0) by running `swtpm` in the
hypervisor container. The TPM state is kept in `/work/tpm` and initialized 
if empty.

The `tpm2_secrets` machinery pushes container secrets into an encrypted 
archive on the ESP. However, the encryption strategy is currently only a 
proof of concept and while fully functional for the purpose, it doesn't 
claim any security guarantees.

## Environment

- `MEM_SIZE` — guest memory, default `1g`
- `NCPU` — guest vCPUs, default `2`
- `ROOT_SIZE` — root disk size, default `10g`
- `EGRESS_IFACE`, `EGRESS_GATEWAY` — network interface to pass to the guest
- `VM_NAME` — bhyve VM name, default the container's hostname
- `VM_IFACE` — Linux guest interface name, default `fwcfg0`

## Requirements on the host

- `vmm.ko` loaded, and `/dev/vmm`, `/dev/vmm.io` and `/dev/vmmctl` visible in
  the container, with `allow.vmm` on the jail and on the container — see
  `patchwork/ocijail/examples/nested-podman/README.md`
- `netgraph` with `ng_ether` to attach to the `EGRESS_IFACE`. 
