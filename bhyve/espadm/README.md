# espadm

Manage the FAT32 EFI system partition inside a GPT disk image, in place: the
primary GPT header, the partition array and the backup header are never
touched, so it can run directly against an image `mkimg` produced. No
`efi.img`, no `dd`, no `mdconfig`/`mount`, no mtools.

## Usage

At least one action is required, and the actions run in a fixed order:
`--source`, then every `--add` in the order given, then `--list` or `--get`.

```
espadm --image disk0.img --source /boot/efi     # create/reformat FAT32 + populate
espadm --image disk0.img --add /some/tree       # merge, adding files
espadm --image disk0.img --list                 # print the contents
espadm --image disk0.img --get /EFI/BOOT/grub.cfg   # dump one file
```

They combine in one invocation, which is the point: build an ESP from a base
tree plus overrides and show the result.

```
espadm --image disk0.img --source /disk0 --add /overrides --list --force
```

Options:

- `--image PATH` — GPT disk image; created when it does not exist. Required for
  writing
- `--device PATH` — device to read from, read-only; mutually exclusive with
  `--image`
- neither `--image` nor `--device` — find the EFI system partition (Linux
  only), read-only
- `--source DIR` — create or reformat the partition and copy `DIR` in
- `--add DIR` — merge `DIR` into the filesystem, repeatable
- `--list` — print the contents, last
- `--get PATH` — write the file at `PATH` to stdout, last; exits 1 without a
  message when it does not exist, and cannot be combined with `--list`
- `--verbose`, `-v` — say why `--get` found nothing
- `--force`, `-f` — replace existing files with `--add`, reformat with
  `--source`
- `--esp-size SIZE` — size of the ESP partition in an image that gets created
  (default `64M`); ignored for an image that already exists
- `--partition N` — partition index (default `1`)
- `--label NAME` — FAT volume label for `--source`, upper-cased and space
  padded to 11 bytes (default `EFISYS`)

`--source` formats the partition and then copies the directory tree into the
fresh root. `--add` keeps the existing filesystem and merges the tree into it:
missing directories are created, but nothing that is already there is replaced
unless `--force` is given — that covers overwriting a file and changing a
path's type in either direction (file ↔ directory). Merging into a directory
that exists is not a replacement and needs no `--force`. Repeating `--add`
layers the trees in the order given, so a later tree wins over an earlier one,
again only with `--force`. `--list` prints one line per entry:
```
d            0 /EFI
d            0 /EFI/BOOT
f           25 /EFI/BOOT/BOOTX64.EFI
```

`--get` is the same walk for a single path: the file is copied to stdout
byte for byte, a leading `/` is optional, and a missing path exits 1 without
printing anything, which makes it usable as `if espadm --get … > file; then`.
A directory counts as not found and is equally quiet; only a genuinely broken
path (an unreadable file, a bad image) prints a message. `--verbose` distinguishes
the two quiet cases on stderr while keeping the exit code and stdout untouched:

```
$ espadm --image disk0.img --get /EFI/BOOT; echo $?
1
$ espadm --image disk0.img --get /EFI/BOOT --verbose
espadm: /EFI/BOOT: is a directory
```

When `--image` does not exist yet, `--source` or `--add` creates it: a GPT with
a protective MBR and a single EFI system partition starting at 1 MiB, followed
by 1 MiB for the backup header, formatted FAT32 before anything is copied in.
That replaces the `mkimg -s gpt` step; the file is sparse, so `--esp-size 512M`
costs no space up front. `--list` alone cannot create anything, it needs an
image to read.

An existing image is only reformatted by `--source` with `--force`, and
`--add` never reformats, it merges. Without `--force` espadm therefore never
destroys existing content: the `--add` trees are checked for collisions before
anything is written, so a refused run leaves the image untouched.

## Reading a device

Without `--image`, espadm can work on the ESP of the running system: `--device`
names a device explicitly, and on Linux it is also found automatically when
neither flag is given. Only `--list` and `--get` work in that mode; `--source`
and `--add` are refused, and the target is opened `O_RDONLY`, so a mistake
cannot write to the disk at all.

```
espadm --device /dev/gpt/efiboot0 --get /EFI/BOOT/grub.cfg
espadm --device /dev/nvme0n1 --list                 # whole disk, GPT partition 1
espadm --list                                       # Linux: the ESP of this machine
```

If the target carries a GPT, partition `--partition` is used exactly as for an
image file; if it does not, the whole target *is* the filesystem, which is what
makes an ESP partition device work — the firmware's own view of the ESP, with
no GPT parsing in between.

Linux gets size and sector size from the open descriptor (`BLKGETSIZE64`,
`BLKSSZGET`), because `stat` reports a size of zero for a block device. On
FreeBSD a device is refused: `msdosfs` is in the kernel, so reading a live ESP
is a mount, not a raw read, and espadm there deals in image files only.

Finding it automatically (Linux):

- `/sys/class/block`, looking for a partition whose udev record says
  `ID_PART_ENTRY_TYPE=c12a7328-f81f-11d2-ba4b-00a0c93ec93b` — no disk scanning
  and no privileges, because udev's `blkid` probe already stored the GPT type
  GUID in `/run/udev/data`.
- Without udev data (containers): read the GPT of each whole disk in
  `/sys/class/block`, match the partition type GUID, and map the GPT index to
  the kernel's device name through sysfs. This one needs read access to the
  disk device, and disks it cannot open are skipped.

The GPT partition type GUID is the only criterion: a vfat filesystem or the
`EFISYS` label is not enough, and an MBR partition with type `0xef` is not an
ESP either. Anything else is `no EFI system partition found, use --device`.

## Build

```
go build
```

The binary is self-contained; copy it into the bhyve image like the other
host-side tools (`bin/podman`, `bin/ocijail`, ...). Dependencies are vendored,
so the build needs no network access.

```
go test ./...          # round trip against a GPT image, plus fsck.fat
```

## Implementation

- `gpt.Read` from `go-diskfs` reads the partition table and yields the
  partition's byte offset and size; a warning is printed when the partition
  type is not `C12A7328-F81F-11D2-BA4B-00A0C93EC93B`. A missing image is built
  with the same package, `gpt.Table.Write` with `ProtectiveMBR` set.
- `backend.Sub` clamps the image to that byte range, and `fat32` from
  `go-diskfs` formats FAT32 or walks/writes the existing filesystem (long file
  names included) through it. Everything is path based, so `--source`/`--add`
  are one recursive walk over the two trees.

Dependencies: `go-diskfs` (pinned to a master snapshot, see below) and its two
transitive imports `google/uuid` and `asciiset`.

The pin matters: `go-diskfs` v1.9.4 lays out the FAT two entries too short for
some volume sizes, including exactly 64 MiB, and `fsck.fat` rejects the result.
[diskfs/go-diskfs#418](https://github.com/diskfs/go-diskfs/issues/418) is fixed
on master ([diskfs/go-diskfs#427](https://github.com/diskfs/go-diskfs/pull/427)),
which also drops the fsck complaints about the `..` entries of directories
directly under the root and no longer leaks clusters on overwrite. Move the pin
to the next release once that is tagged.

`fsck.fat -n` on a formatted partition reports one warning, that the free
cluster count in the FSInfo sector is uninitialized; go-diskfs leaves it in
that state and neither UEFI nor the kernel's msdosfs uses the field.

What FreeBSD's in-kernel `msdosfs` makes of these images is the interop check
that matters — it mounts them as they are, which is also why the tool needs no
device access on FreeBSD at all.

Note on the FAT type: `go-diskfs` always writes a FAT32 boot sector, but a
volume below roughly 32 MiB has fewer clusters than the FAT32 spec minimum.
UEFI and mtools accept that, `fsck.fat` only warns; keep the ESP at 32 MiB or
more to stay within the spec (the bhyve image uses 64 MiB).
