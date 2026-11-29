//go:build linux

package main

import (
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

type fixture struct {
	root     string
	sysBlock string
	udevData string
	devices  string
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	root := t.TempDir()
	f := &fixture{
		root:     root,
		sysBlock: filepath.Join(root, "sys", "class", "block"),
		udevData: filepath.Join(root, "run", "udev", "data"),
		devices:  filepath.Join(root, "dev"),
	}
	for _, dir := range []string{f.sysBlock, f.udevData, f.devices} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return f
}

func (f *fixture) disk(t *testing.T, name string, sectors int64) {
	t.Helper()
	dir := filepath.Join(f.sysBlock, name)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "size"), []byte(itoa(sectors)+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

func (f *fixture) partition(t *testing.T, disk, name string, number int) {
	t.Helper()
	dir := filepath.Join(f.sysBlock, name)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "partition"), []byte(strconv.Itoa(number)+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "dev"), []byte("8:"+strconv.Itoa(number)+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../"+name, filepath.Join(f.sysBlock, disk, name)); err != nil {
		t.Fatal(err)
	}
}

func (f *fixture) udev(t *testing.T, number int, props string) {
	t.Helper()
	path := filepath.Join(f.udevData, "b8:"+strconv.Itoa(number))
	if err := os.WriteFile(path, []byte(props), 0o644); err != nil {
		t.Fatal(err)
	}
}

func itoa(i int64) string {
	return strconv.FormatInt(i, 10)
}

func TestFindESPFromUdevType(t *testing.T) {
	f := newFixture(t)
	f.disk(t, "sda", 100000)
	f.partition(t, "sda", "sda1", 1)
	f.partition(t, "sda", "sda2", 2)
	f.udev(t, 1, "E:ID_FS_TYPE=vfat\nE:ID_PART_ENTRY_TYPE=c12a7328-f81f-11d2-ba4b-00a0c93ec93b\n")
	f.udev(t, 2, "E:ID_FS_TYPE=ext4\n")

	got, err := findESP(f.sysBlock, f.udevData, f.devices)
	if err != nil {
		t.Fatal(err)
	}
	if got != "sda1" {
		t.Fatalf("findESP = %q, want sda1", got)
	}
}

func TestFindESPIgnoresVFAT(t *testing.T) {
	f := newFixture(t)
	f.disk(t, "nvme0n1", 100000)
	f.partition(t, "nvme0n1", "nvme0n1p1", 1)
	f.udev(t, 1, "E:ID_FS_TYPE=vfat\nE:ID_FS_LABEL=EFISYS\n")

	if name, err := findESP(f.sysBlock, f.udevData, f.devices); !errors.Is(err, errNoESPDevice) {
		t.Fatalf("findESP = %q, %v, want errNoESPDevice: a vfat label is not an ESP", name, err)
	}
}

func TestFindESPIgnoresMBR(t *testing.T) {
	f := newFixture(t)
	f.disk(t, "sda", 100000)
	f.partition(t, "sda", "sda1", 1)
	f.udev(t, 1, "E:ID_FS_TYPE=vfat\nE:ID_PART_ENTRY_SCHEME=dos\nE:ID_PART_ENTRY_TYPE=0xef\n")

	if name, err := findESP(f.sysBlock, f.udevData, f.devices); !errors.Is(err, errNoESPDevice) {
		t.Fatalf("findESP = %q, %v, want errNoESPDevice: an MBR partition is not an ESP", name, err)
	}
}

func TestFindESPPrefersGUID(t *testing.T) {
	f := newFixture(t)
	f.disk(t, "sda", 100000)
	f.partition(t, "sda", "sda1", 1)
	f.partition(t, "sda", "sda2", 2)
	f.udev(t, 1, "E:ID_FS_TYPE=vfat\nE:ID_FS_LABEL=EFISYS\n")
	f.udev(t, 2, "E:ID_FS_TYPE=vfat\nE:ID_PART_ENTRY_TYPE=c12a7328-f81f-11d2-ba4b-00a0c93ec93b\n")

	got, err := findESP(f.sysBlock, f.udevData, f.devices)
	if err != nil {
		t.Fatal(err)
	}
	if got != "sda2" {
		t.Fatalf("findESP = %q, want the partition with the ESP GUID, sda2", got)
	}
}

func TestFindESPWithoutUdev(t *testing.T) {
	f := newFixture(t)
	f.disk(t, "sda", 100000)
	f.partition(t, "sda", "sda1", 1)
	f.partition(t, "sda", "sda2", 2)
	if err := createImage(filepath.Join(f.devices, "sda"), 64<<20); err != nil {
		t.Fatal(err)
	}

	got, err := findESP(f.sysBlock, f.udevData, f.devices)
	if err != nil {
		t.Fatal(err)
	}
	if got != "sda1" {
		t.Fatalf("findESP = %q, want sda1", got)
	}
}

func TestFindESPWithoutUdevNoGPT(t *testing.T) {
	f := newFixture(t)
	f.disk(t, "sda", 100000)
	f.partition(t, "sda", "sda1", 1)
	f.disk(t, "sr0", 0)
	if err := os.WriteFile(filepath.Join(f.devices, "sda"), make([]byte, 1<<20), 0o644); err != nil {
		t.Fatal(err)
	}
	if name, err := findESP(f.sysBlock, f.udevData, f.devices); !errors.Is(err, errNoESPDevice) {
		t.Fatalf("findESP = %q, %v, want errNoESPDevice", name, err)
	}
}

func TestReadUdevProps(t *testing.T) {
	path := filepath.Join(t.TempDir(), "b8:1")
	content := "S:disk/by-partuuid/abc\nI:12345\nE:ID_FS_TYPE=vfat\nE:ID_PART_ENTRY_TYPE=c12a7328-f81f-11d2-ba4b-00a0c93ec93b\nG:systemd\n"
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	props, err := readUdevProps(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(props) != 2 {
		t.Fatalf("props = %v", props)
	}
	if props["ID_FS_TYPE"] != "vfat" || props["ID_PART_ENTRY_TYPE"] != espPartTypeGUID {
		t.Fatalf("props = %v", props)
	}
}

func TestESPDevicePathSmoke(t *testing.T) {
	path, err := espDevicePath()
	if errors.Is(err, errNoESPDevice) {
		t.Skip("no EFI system partition on this host")
	}
	if err != nil {
		t.Fatalf("espDevicePath: %v", err)
	}
	if !strings.HasPrefix(path, devDir+"/") {
		t.Fatalf("espDevicePath = %q", path)
	}
}
