package main

import (
	"bytes"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/diskfs/go-diskfs/backend/file"
	"github.com/diskfs/go-diskfs/filesystem/fat32"
	"github.com/diskfs/go-diskfs/partition/gpt"
)

const (
	testSectorSize = 512
	testESPOffset  = 2048 * testSectorSize
	testESPSize    = 64 << 20
)

func makeImage(t *testing.T, name string) string {
	t.Helper()
	diskSize := int64(testESPSize) + 2*testESPOffset/2
	path := filepath.Join(t.TempDir(), name)
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(diskSize); err != nil {
		t.Fatal(err)
	}
	st := file.New(f, false)
	defer st.Close()
	w, err := st.Writable()
	if err != nil {
		t.Fatal(err)
	}
	table := &gpt.Table{
		LogicalSectorSize:  testSectorSize,
		PhysicalSectorSize: testSectorSize,
		Partitions: []*gpt.Partition{{
			Index: 1,
			Start: testESPOffset / testSectorSize,
			Size:  testESPSize,
			Type:  gpt.EFISystemPartition,
			Name:  "efiboot0",
		}},
	}
	if err := table.Write(w, diskSize); err != nil {
		t.Fatal(err)
	}
	return path
}

func writeTree(t *testing.T, root string, files map[string]string) {
	t.Helper()
	for name, content := range files {
		path := filepath.Join(root, name)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func runTool(t *testing.T, args ...string) string {
	t.Helper()
	var stdout, stderr bytes.Buffer
	if err := run(args, &stdout, &stderr); err != nil {
		t.Fatalf("espadm %s: %v (stderr %q)", strings.Join(args, " "), err, stderr.String())
	}
	return stdout.String()
}

func TestSourcePopulatesAndLists(t *testing.T) {
	image := makeImage(t, "disk0.img")
	source := t.TempDir()
	writeTree(t, source, map[string]string{
		"EFI/BOOT/BOOTX64.EFI":                           strings.Repeat("e", 5000),
		"EFI/empty.txt":                                  "empty\n",
		"boot/loader.conf.d/rootdev.conf":                "vfs.root.mountfrom=\"zfs:zroot/ROOT/default\"\n",
		"deep/a/b/c/leaf-file-with-a-very-long-name.txt": "leaf\n",
	})

	runTool(t, "--image", image, "--source", source, "--force")

	want := `d            0 /EFI
d            0 /EFI/BOOT
f         5000 /EFI/BOOT/BOOTX64.EFI
f            6 /EFI/empty.txt
d            0 /boot
d            0 /boot/loader.conf.d
f           44 /boot/loader.conf.d/rootdev.conf
d            0 /deep
d            0 /deep/a
d            0 /deep/a/b
d            0 /deep/a/b/c
f            5 /deep/a/b/c/leaf-file-with-a-very-long-name.txt
`
	if got := runTool(t, "--image", image, "--list"); got != want {
		t.Fatalf("list mismatch\n got:\n%s\nwant:\n%s", got, want)
	}
}

func TestAddMergesAndChangesType(t *testing.T) {
	image := makeImage(t, "disk0.img")
	source := t.TempDir()
	writeTree(t, source, map[string]string{
		"EFI/BOOT/BOOTX64.EFI":           "old\n",
		"EFI/empty.txt":                  "empty\n",
		"deep/a/b/c/leaf.txt":            "leaf\n",
		"fresh/tree/with/many/fresh.txt": "fresh\n",
	})

	runTool(t, "--image", image, "--source", source, "--force")

	extra := t.TempDir()
	writeTree(t, extra, map[string]string{
		"EFI/BOOT/BOOTX64.EFI":          "new\n",
		"EFI/empty.txt/inner.txt":       "inner\n",
		"deep/a/b/c":                    "now a file\n",
		"fresh/tree/with/many/more.txt": "more\n",
	})
	if err := os.MkdirAll(filepath.Join(extra, "EFI/empty.txt"), 0o755); err != nil {
		t.Fatal(err)
	}

	runTool(t, "--image", image, "--add", extra, "--force")

	want := `d            0 /EFI
d            0 /EFI/BOOT
f            4 /EFI/BOOT/BOOTX64.EFI
d            0 /EFI/empty.txt
f            6 /EFI/empty.txt/inner.txt
d            0 /deep
d            0 /deep/a
d            0 /deep/a/b
f           11 /deep/a/b/c
d            0 /fresh
d            0 /fresh/tree
d            0 /fresh/tree/with
d            0 /fresh/tree/with/many
f            6 /fresh/tree/with/many/fresh.txt
f            5 /fresh/tree/with/many/more.txt
`
	if got := runTool(t, "--image", image, "--list"); got != want {
		t.Fatalf("list mismatch\n got:\n%s\nwant:\n%s", got, want)
	}
}

func TestAddReplacesDirectoryWithFile(t *testing.T) {
	image := makeImage(t, "disk0.img")
	source := t.TempDir()
	writeTree(t, source, map[string]string{
		"EFI/BOOT/manyfiles/a-long-file-name-1.efi": "1\n",
		"EFI/BOOT/manyfiles/a-long-file-name-2.efi": "2\n",
		"EFI/BOOT/manyfiles/a-long-file-name-3.efi": "3\n",
	})
	runTool(t, "--image", image, "--source", source, "--force")

	extra := t.TempDir()
	writeTree(t, extra, map[string]string{"EFI/BOOT/manyfiles": "replaced\n"})
	runTool(t, "--image", image, "--add", extra, "--force")

	want := `d            0 /EFI
d            0 /EFI/BOOT
f            9 /EFI/BOOT/manyfiles
`
	if got := runTool(t, "--image", image, "--list"); got != want {
		t.Fatalf("list mismatch\n got:\n%s\nwant:\n%s", got, want)
	}
}

func TestLabel(t *testing.T) {
	image := makeImage(t, "disk0.img")
	source := t.TempDir()
	writeTree(t, source, map[string]string{"EFI/BOOT/BOOTX64.EFI": "x\n"})
	runTool(t, "--image", image, "--source", source, "--label", "myesp", "--force")

	f, err := os.Open(image)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	boot := make([]byte, testSectorSize)
	if _, err := f.ReadAt(boot, testESPOffset); err != nil {
		t.Fatal(err)
	}
	if got := string(boot[0x47:0x52]); got != "MYESP      " {
		t.Fatalf("volume label %q", got)
	}
}

func TestArguments(t *testing.T) {
	image := makeImage(t, "disk0.img")
	missing := filepath.Join(t.TempDir(), "missing.img")
	for _, args := range [][]string{
		{"--image", image},
		{"--list"},
		{"--image", image, "--source", "/tmp"},
		{"--image", image, "--source", "/tmp", "--list"},
		{"--image", image, "--list", "--partition", "2"},
		{"--image", image, "--get", "/EFI/BOOT/BOOTX64.EFI", "--list"},
		{"--image", image, "--get", "/"},
		{"--image", missing, "--list"},
		{"--image", missing, "--list", "--esp-size", "32M"},
		{"--image", missing, "--add", "/tmp", "--partition", "2"},
		{"--image", missing, "--source", "/tmp", "--partition", "2"},
		{"--image", missing, "--source", "/tmp", "--esp-size", "1000"},
		{"--image", missing, "--source", "/tmp", "--esp-size", "lots"},
	} {
		if err := run(args, io.Discard, io.Discard); err == nil {
			t.Errorf("espadm %s: expected an error", strings.Join(args, " "))
		}
	}
	if _, err := os.Stat(missing); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("%s was created by a failed run: %v", missing, err)
	}
}

func TestCreatesMissingImageWithAdd(t *testing.T) {
	image := filepath.Join(t.TempDir(), "disk1.img")
	first := t.TempDir()
	writeTree(t, first, map[string]string{"EFI/BOOT/BOOTX64.EFI": "first\n", "first.txt": "1\n"})
	second := t.TempDir()
	writeTree(t, second, map[string]string{"EFI/BOOT/BOOTX64.EFI": "second\n"})

	want := `d            0 /EFI
d            0 /EFI/BOOT
f            6 /EFI/BOOT/BOOTX64.EFI
f            2 /first.txt
`
	got := runTool(t, "--image", image, "--add", first, "--esp-size", "32M", "--list")
	if got != want {
		t.Fatalf("list mismatch\n got:\n%s\nwant:\n%s", got, want)
	}
	info, err := os.Stat(image)
	if err != nil {
		t.Fatal(err)
	}
	if gotSize, wantSize := info.Size(), int64((espOffsetSectors+tailSectors)*sectorSize+32<<20); gotSize != wantSize {
		t.Errorf("image size = %d, want %d", gotSize, wantSize)
	}

	if got := runTool(t, "--image", image, "--add", second, "--list", "--force"); !strings.Contains(got, "/first.txt") ||
		!strings.Contains(got, "f            7 /EFI/BOOT/BOOTX64.EFI") {
		t.Fatalf("--add did not merge into the existing filesystem:\n%s", got)
	}
}

func TestAddRefusesOverwrite(t *testing.T) {
	image := filepath.Join(t.TempDir(), "disk0.img")
	source := t.TempDir()
	writeTree(t, source, map[string]string{
		"EFI/BOOT/BOOTX64.EFI": "source\n",
		"boot/kernel/kernel":   "kernel\n",
	})
	runTool(t, "--image", image, "--source", source)
	want := runTool(t, "--image", image, "--list")

	collide := func(t *testing.T, tree map[string]string, dirs ...string) string {
		t.Helper()
		root := t.TempDir()
		writeTree(t, root, tree)
		for _, dir := range dirs {
			if err := os.MkdirAll(filepath.Join(root, dir), 0o755); err != nil {
				t.Fatal(err)
			}
		}
		if err := run([]string{"--image", image, "--add", root}, io.Discard, io.Discard); err == nil {
			t.Fatalf("--add %v: expected an error", tree)
		}
		if got := runTool(t, "--image", image, "--list"); got != want {
			t.Fatalf("--add %v modified the image:\n%s", tree, got)
		}
		return root
	}

	collide(t, map[string]string{"EFI/BOOT/BOOTX64.EFI": "override\n"})
	collide(t, map[string]string{"EFI": "now a file\n"})
	collide(t, map[string]string{"boot/kernel/kernel/inner.txt": "inner\n"}, "boot/kernel/kernel")

	plain := t.TempDir()
	writeTree(t, plain, map[string]string{"EFI/BOOT/grub.cfg": "menu\n", "extra/file.txt": "new\n"})
	if got := runTool(t, "--image", image, "--add", plain, "--list"); !strings.Contains(got, "/EFI/BOOT/grub.cfg") ||
		!strings.Contains(got, "/extra/file.txt") {
		t.Fatalf("--add of new files did not work:\n%s", got)
	}

	override := t.TempDir()
	writeTree(t, override, map[string]string{"EFI/BOOT/BOOTX64.EFI": "override\n"})
	if got := runTool(t, "--image", image, "--add", override, "--list", "--force"); !strings.Contains(got, "f            9 /EFI/BOOT/BOOTX64.EFI") {
		t.Fatalf("--add --force did not replace the file:\n%s", got)
	}
}

func TestSequence(t *testing.T) {
	image := filepath.Join(t.TempDir(), "disk0.img")
	source := t.TempDir()
	writeTree(t, source, map[string]string{
		"EFI/BOOT/BOOTX64.EFI": "source\n",
		"boot/kernel/kernel":   "kernel\n",
	})
	first := t.TempDir()
	writeTree(t, first, map[string]string{
		"EFI/BOOT/BOOTX64.EFI": "first\n",
		"first/only.txt":       "1\n",
	})
	second := t.TempDir()
	writeTree(t, second, map[string]string{
		"EFI/BOOT/BOOTX64.EFI": "second\n",
		"second/only.txt":      "2\n",
	})

	got := runTool(t, "--image", image,
		"--source", source, "--add", first, "--add", second, "--list", "--force")

	want := `d            0 /EFI
d            0 /EFI/BOOT
f            7 /EFI/BOOT/BOOTX64.EFI
d            0 /boot
d            0 /boot/kernel
f            7 /boot/kernel/kernel
d            0 /first
f            2 /first/only.txt
d            0 /second
f            2 /second/only.txt
`
	if got != want {
		t.Fatalf("list mismatch\n got:\n%s\nwant:\n%s", got, want)
	}
}

func TestForceReformats(t *testing.T) {
	image := makeImage(t, "disk0.img")
	old := t.TempDir()
	writeTree(t, old, map[string]string{"EFI/BOOT/BOOTX64.EFI": "old\n", "old.txt": "old\n"})
	new := t.TempDir()
	writeTree(t, new, map[string]string{"EFI/BOOT/BOOTX64.EFI": "new\n"})

	runTool(t, "--image", image, "--source", old, "--force")
	if err := run([]string{"--image", image, "--source", new}, io.Discard, io.Discard); err == nil {
		t.Fatal("rewriting an existing image without --force: expected an error")
	}
	if got := runTool(t, "--image", image, "--list"); !strings.Contains(got, "/old.txt") {
		t.Fatalf("failed run modified the image:\n%s", got)
	}

	want := `d            0 /EFI
d            0 /EFI/BOOT
f            4 /EFI/BOOT/BOOTX64.EFI
`
	if got := runTool(t, "--image", image, "--source", new, "-f", "--list"); got != want {
		t.Fatalf("list mismatch\n got:\n%s\nwant:\n%s", got, want)
	}
}

func TestParseSize(t *testing.T) {
	for size, want := range map[string]int64{
		"64M":        64 << 20,
		"64mib":      64 << 20,
		"64MiB":      64 << 20,
		"32 MB":      32 << 20,
		"65536K":     64 << 20,
		"1G":         1 << 30,
		"1073741824": 1 << 30,
		" 2M ":       2 << 20,
	} {
		got, err := parseSize(size)
		if err != nil {
			t.Errorf("parseSize(%q): %v", size, err)
			continue
		}
		if got != want {
			t.Errorf("parseSize(%q) = %d, want %d", size, got, want)
		}
	}
	for _, size := range []string{"", "M", "0", "-1M", "100", "1K", "2.5M"} {
		if _, err := parseSize(size); err == nil {
			t.Errorf("parseSize(%q): expected an error", size)
		}
	}
}

func TestCreatesMissingImage(t *testing.T) {
	image := filepath.Join(t.TempDir(), "disk0.img")
	source := t.TempDir()
	writeTree(t, source, map[string]string{
		"EFI/BOOT/BOOTX64.EFI": strings.Repeat("e", 4096),
		"boot/kernel/kernel":   strings.Repeat("k", 200000),
	})

	want := `d            0 /EFI
d            0 /EFI/BOOT
f         4096 /EFI/BOOT/BOOTX64.EFI
d            0 /boot
d            0 /boot/kernel
f       200000 /boot/kernel/kernel
`
	runTool(t, "--image", image, "--source", source)
	if got := runTool(t, "--image", image, "--list"); got != want {
		t.Fatalf("list mismatch\n got:\n%s\nwant:\n%s", got, want)
	}

	info, err := os.Stat(image)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := info.Size(), int64((espOffsetSectors+tailSectors)*sectorSize+testESPSize); got != want {
		t.Errorf("image size = %d, want %d", got, want)
	}

	st, err := file.OpenFromPath(image, true)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	table, err := gpt.Read(st, sectorSize, sectorSize)
	if err != nil {
		t.Fatal(err)
	}
	if len(table.Partitions) != 1 {
		t.Fatalf("got %d partitions, want 1", len(table.Partitions))
	}
	part := table.Partitions[0]
	if part.GetStart() != espOffsetSectors*sectorSize || part.GetSize() != testESPSize {
		t.Errorf("partition at %d for %d bytes, want %d for %d",
			part.GetStart(), part.GetSize(), espOffsetSectors*sectorSize, testESPSize)
	}
	if part.Type != gpt.EFISystemPartition {
		t.Errorf("partition type %s", part.Type)
	}
}

func TestCreatesMissingImageWithSize(t *testing.T) {
	image := filepath.Join(t.TempDir(), "disk1.img")
	source := t.TempDir()
	writeTree(t, source, map[string]string{"EFI/BOOT/BOOTX64.EFI": "x\n"})
	runTool(t, "--image", image, "--source", source, "--esp-size", "32MiB")

	info, err := os.Stat(image)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := info.Size(), int64((espOffsetSectors+tailSectors)*sectorSize+32<<20); got != want {
		t.Errorf("image size = %d, want %d", got, want)
	}
	if len(extractESP(t, image, 32<<20)) != 32<<20 {
		t.Error("extracted ESP size mismatch")
	}
}

func extractESP(t *testing.T, image string, size int) []byte {
	t.Helper()
	f, err := os.Open(image)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	partition := make([]byte, size)
	if _, err := f.ReadAt(partition, testESPOffset); err != nil {
		t.Fatal(err)
	}
	return partition
}

func TestFsck(t *testing.T) {
	fsck, err := exec.LookPath("fsck.fat")
	if err != nil {
		t.Skip("fsck.fat not installed")
	}
	image := filepath.Join(t.TempDir(), "disk0.img")
	source := t.TempDir()
	writeTree(t, source, map[string]string{
		"EFI/BOOT/BOOTX64.EFI":                 strings.Repeat("e", 5000),
		"EFI/BOOT/manyfiles/a-long-name-1.efi": "1\n",
		"boot/loader.conf.d/rootdev.conf":      "rootdev\n",
		"deep/a/b/c/leaf.txt":                  "leaf\n",
	})
	runTool(t, "--image", image, "--source", source)

	extracted := filepath.Join(t.TempDir(), "esp.img")
	if err := os.WriteFile(extracted, extractESP(t, image, testESPSize), 0o644); err != nil {
		t.Fatal(err)
	}

	out, err := exec.Command(fsck, "-n", extracted).CombinedOutput()
	if err != nil {
		t.Fatalf("fsck.fat: %v\n%s", err, out)
	}
	for _, line := range strings.Split(string(out), "\n") {
		if strings.TrimSpace(line) == "" || strings.HasSuffix(line, "files, 0/0 clusters") {
			continue
		}
		if strings.HasPrefix(line, "fsck.fat 4.") || strings.Contains(line, "Free cluster summary uninitialized") ||
			strings.Contains(line, "Leaving filesystem unchanged") || strings.Contains(line, " files, ") {
			continue
		}
		t.Errorf("fsck.fat: %s", line)
	}
}

func TestGet(t *testing.T) {
	image := makeImage(t, "disk0.img")
	source := t.TempDir()
	content := strings.Repeat("binary\x00data", 1000)
	writeTree(t, source, map[string]string{
		"EFI/BOOT/BOOTX64.EFI": "boot\n",
		"boot/kernel/kernel":   content,
		"deep/a/b/leaf.txt":    "leaf\n",
	})
	runTool(t, "--image", image, "--source", source, "--force")

	for _, name := range []string{"/boot/kernel/kernel", "boot/kernel/kernel"} {
		var stdout, stderr bytes.Buffer
		if err := run([]string{"--image", image, "--get", name}, &stdout, &stderr); err != nil {
			t.Fatalf("--get %s: %v", name, err)
		}
		if stdout.String() != content {
			t.Errorf("--get %s: got %d bytes, want %d", name, stdout.Len(), len(content))
		}
		if stderr.Len() != 0 {
			t.Errorf("--get %s: unexpected stderr %q", name, stderr.String())
		}
	}

	var stdout, stderr bytes.Buffer
	err := run([]string{"--image", image, "--get", "/boot/nope.txt"}, &stdout, &stderr)
	if !errors.Is(err, errPathNotFound) {
		t.Fatalf("--get of a missing path: %v, want errPathNotFound", err)
	}
	if stdout.Len() != 0 || stderr.Len() != 0 {
		t.Errorf("--get of a missing path wrote %q / %q", stdout.String(), stderr.String())
	}

	stdout.Reset()
	stderr.Reset()
	err = run([]string{"--image", image, "--get", "/deep"}, &stdout, &stderr)
	if !errors.Is(err, errPathIsDir) {
		t.Fatalf("--get of a directory: %v, want errPathIsDir", err)
	}
	if stdout.Len() != 0 || stderr.Len() != 0 {
		t.Errorf("--get of a directory wrote %q / %q", stdout.String(), stderr.String())
	}

	for _, tc := range []struct {
		path string
		want error
		msg  string
	}{
		{"/boot/nope.txt", errPathNotFound, "/boot/nope.txt: not found"},
		{"/deep", errPathIsDir, "/deep: is a directory"},
	} {
		stdout.Reset()
		stderr.Reset()
		err := run([]string{"--image", image, "--get", tc.path, "--verbose"}, &stdout, &stderr)
		if !errors.Is(err, tc.want) {
			t.Errorf("--get --verbose %s: %v, want %v", tc.path, err, tc.want)
		}
		if stdout.Len() != 0 {
			t.Errorf("--get --verbose %s wrote %q", tc.path, stdout.String())
		}
		if got := stderr.String(); !strings.Contains(got, tc.msg) {
			t.Errorf("--get --verbose %s: stderr %q, want %q", tc.path, got, tc.msg)
		}
	}

	extra := t.TempDir()
	writeTree(t, extra, map[string]string{"fresh.txt": "fresh\n"})
	var added bytes.Buffer
	if err := run([]string{"--image", image, "--add", extra, "--get", "/fresh.txt"}, &added, io.Discard); err != nil {
		t.Fatalf("--get after --add: %v", err)
	}
	if added.String() != "fresh\n" {
		t.Errorf("--get after --add = %q", added.String())
	}
}

func writeBareFAT(t *testing.T, path string, size int64) {
	t.Helper()
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := f.Truncate(size); err != nil {
		t.Fatal(err)
	}
	st := file.New(f, false)
	defer st.Close()
	fsys, err := fat32.Create(st, size, 0, testSectorSize, "EFISYS", false)
	if err != nil {
		t.Fatal(err)
	}
	if err := fsys.Mkdir("EFI"); err != nil {
		t.Fatal(err)
	}
	out, err := fsys.OpenFile("EFI/BOOTX64.EFI", os.O_CREATE|os.O_RDWR)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := out.Write([]byte("bare\n")); err != nil {
		t.Fatal(err)
	}
	out.Close()
	if err := fsys.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestBareFilesystem(t *testing.T) {
	image := filepath.Join(t.TempDir(), "esp.img")
	writeBareFAT(t, image, 16<<20)

	want := `d            0 /EFI
f            5 /EFI/BOOTX64.EFI
`
	if got := runTool(t, "--image", image, "--list"); got != want {
		t.Fatalf("list mismatch\n got:\n%s\nwant:\n%s", got, want)
	}

	var stdout bytes.Buffer
	if err := run([]string{"--image", image, "--get", "/EFI/BOOTX64.EFI"}, &stdout, io.Discard); err != nil {
		t.Fatalf("--get: %v", err)
	}
	if stdout.String() != "bare\n" {
		t.Fatalf("--get = %q", stdout.String())
	}

	if err := run([]string{"--image", image, "--list", "--partition", "2"}, io.Discard, io.Discard); err == nil {
		t.Fatal("--partition 2 on a bare filesystem: expected an error")
	}
	for _, args := range [][]string{
		{"--image", image, "--source", "/tmp"},
		{"--image", image, "--add", "/tmp"},
	} {
		if err := run(append(args, "--force"), io.Discard, io.Discard); err == nil {
			t.Errorf("espadm %v: writing to a bare filesystem without a partition table must fail", args)
		}
	}
}

func TestDeviceRefusesWrites(t *testing.T) {
	info, err := os.Stat("/dev/null")
	if err != nil || info.Mode().IsRegular() {
		t.Skip("/dev/null is not a character device here")
	}
	for _, args := range [][]string{
		{"--image", "/dev/null", "--source", "/tmp"},
		{"--image", "/dev/null", "--add", "/tmp"},
	} {
		err := run(append(args, "--force"), io.Discard, io.Discard)
		if err == nil || !strings.Contains(err.Error(), "only --list and --get work on a device") {
			t.Errorf("espadm %v: err = %v, want the device refusal", args, err)
		}
	}
}

func TestDeviceFlag(t *testing.T) {
	bare := filepath.Join(t.TempDir(), "esp.img")
	writeBareFAT(t, bare, 16<<20)

	var stdout bytes.Buffer
	if err := run([]string{"--device", bare, "--get", "/EFI/BOOTX64.EFI"}, &stdout, io.Discard); err != nil {
		t.Fatalf("--device --get: %v", err)
	}
	if stdout.String() != "bare\n" {
		t.Fatalf("--device --get = %q", stdout.String())
	}

	want := `d            0 /EFI
f            5 /EFI/BOOTX64.EFI
`
	if got := runTool(t, "--device", bare, "--list"); got != want {
		t.Fatalf("--device --list mismatch\n got:\n%s\nwant:\n%s", got, want)
	}

	for _, args := range [][]string{
		{"--device", bare, "--source", "/tmp"},
		{"--device", bare, "--add", "/tmp"},
		{"--device", filepath.Join(t.TempDir(), "nope"), "--list"},
		{"--image", bare, "--device", bare, "--list"},
	} {
		if err := run(append(args, "--force"), io.Discard, io.Discard); err == nil {
			t.Errorf("espadm %v: expected an error", args)
		}
	}
}
