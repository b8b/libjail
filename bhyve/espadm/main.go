package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/diskfs/go-diskfs/backend"
	"github.com/diskfs/go-diskfs/backend/file"
	"github.com/diskfs/go-diskfs/filesystem"
	"github.com/diskfs/go-diskfs/filesystem/fat32"
	"github.com/diskfs/go-diskfs/partition/gpt"
)

const (
	defaultPartition = 1
	defaultLabel     = "EFISYS"
	defaultESPSize   = "64M"
	sectorSize       = 512
	rootDir          = "."
	espOffsetSectors = 2048
	tailSectors      = 2048
)

var (
	errPathNotFound = errors.New("not found")
	errPathIsDir    = errors.New("is a directory")
)

func isQuiet(err error) bool {
	return errors.Is(err, errPathNotFound) || errors.Is(err, errPathIsDir)
}

func main() {
	if err := run(os.Args[1:], os.Stdout, os.Stderr); err != nil {
		if !isQuiet(err) {
			fmt.Fprintf(os.Stderr, "espadm: %v\n", err)
		}
		os.Exit(1)
	}
}

func run(args []string, stdout, stderr io.Writer) error {
	fl := flag.NewFlagSet("espadm", flag.ContinueOnError)
	fl.SetOutput(stderr)
	imagePath := fl.String("image", "", "GPT disk image")
	devicePath := fl.String("device", "", "device to read the filesystem from, read-only")
	partition := fl.Int("partition", defaultPartition, "partition index")
	source := fl.String("source", "", "create or reformat the partition and populate it from a directory")
	var add dirList
	fl.Var(&add, "add", "merge a directory into the filesystem, repeatable")
	list := fl.Bool("list", false, "print the filesystem contents")
	get := fl.String("get", "", "write the file at this path to stdout")
	verbose := fl.Bool("verbose", false, "report why --get found nothing")
	fl.BoolVar(verbose, "v", false, "shorthand for --verbose")
	force := fl.Bool("force", false, "replace existing files and reformat existing images")
	fl.BoolVar(force, "f", false, "shorthand for --force")
	label := fl.String("label", defaultLabel, "FAT volume label")
	espSize := fl.String("esp-size", defaultESPSize, "size of the ESP when the image is created")
	if err := fl.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return nil
		}
		return err
	}
	if *imagePath != "" && *devicePath != "" {
		return errors.New("--image and --device are mutually exclusive")
	}
	if *list && *get != "" {
		return errors.New("--get and --list are mutually exclusive")
	}
	if *source == "" && len(add) == 0 && !*list && *get == "" {
		return errors.New("nothing to do, pass --source, --add, --get or --list")
	}

	path := *imagePath
	fromDevice := false
	switch {
	case *devicePath != "":
		path, fromDevice = *devicePath, true
	case path == "":
		found, err := espDevicePath()
		if err != nil {
			return fmt.Errorf("finding the EFI system partition: %w", err)
		}
		path, fromDevice = found, true
	}
	if fromDevice && (*source != "" || len(add) > 0) {
		return fmt.Errorf("%s is a device, only --list and --get read from it", path)
	}

	writable := !fromDevice && (*source != "" || len(add) > 0)
	exists := true
	info, err := os.Stat(path)
	if err != nil {
		if !errors.Is(err, os.ErrNotExist) {
			return err
		}
		exists = false
	}
	if !exists && fromDevice {
		return fmt.Errorf("%s does not exist", path)
	}
	if exists && writable && !info.Mode().IsRegular() {
		return fmt.Errorf("%s is not a regular file, only --list and --get work on a device", path)
	}
	if !exists {
		if *source == "" && len(add) == 0 {
			return fmt.Errorf("%s does not exist, and only --source or --add creates it", path)
		}
		if *partition != defaultPartition {
			return fmt.Errorf("%s does not exist, and a new image has only partition %d", path, defaultPartition)
		}
		size, err := parseSize(*espSize)
		if err != nil {
			return err
		}
		if err := createImage(path, size); err != nil {
			return fmt.Errorf("creating %s: %w", path, err)
		}
	} else if *source != "" && !*force {
		return fmt.Errorf("%s exists, use --force to reformat it", path)
	}

	st, err := file.OpenFromPathWithExclusive(path, !writable, false)
	if err != nil {
		return err
	}
	defer st.Close()

	sys, err := st.Sys()
	if err != nil {
		return err
	}
	targetSize, blockSize, err := deviceGeometry(sys)
	if err != nil {
		return fmt.Errorf("sizing %s: %w", path, err)
	}

	start, size := int64(0), targetSize
	table, tableErr := gpt.Read(st, blockSize, blockSize)
	switch {
	case tableErr == nil:
		var part *gpt.Partition
		for _, p := range table.Partitions {
			if p.GetIndex() == *partition {
				part = p
			}
		}
		if part == nil {
			return fmt.Errorf("partition %d is out of range", *partition)
		}
		if part.Type != gpt.EFISystemPartition {
			fmt.Fprintf(stderr, "warning: partition %d is not an EFI system partition\n", *partition)
		}
		start, size = part.GetStart(), part.GetSize()
	case writable, *partition != defaultPartition:
		return fmt.Errorf("reading partition table of %s: %w", path, tableErr)
	}
	sub := backend.Sub(st, start, size)

	var f *fat32.FileSystem
	if format := *source != "" || !exists; format {
		f, err = fat32.Create(sub, size, 0, int64(blockSize), volumeLabel(*label), false)
		if err != nil {
			return fmt.Errorf("formatting partition %d: %w", *partition, err)
		}
		if *source != "" {
			if err := replaceInto(f, rootDir, *source); err != nil {
				return fmt.Errorf("populating from %s: %w", *source, err)
			}
		}
	} else {
		f, err = fat32.Read(sub, size, 0, int64(blockSize))
		if err != nil {
			if tableErr != nil {
				return fmt.Errorf("%s has no partition table (%v) and no FAT filesystem: %w", path, tableErr, err)
			}
			return fmt.Errorf("opening filesystem on partition %d: %w", *partition, err)
		}
	}

	for _, dir := range add {
		if !*force {
			if err := checkMerge(f, rootDir, dir); err != nil {
				return fmt.Errorf("adding from %s: %w", dir, err)
			}
		}
		if err := replaceInto(f, rootDir, dir); err != nil {
			return fmt.Errorf("adding from %s: %w", dir, err)
		}
	}

	var result error
	switch {
	case *list:
		result = listTree(f, rootDir, stdout)
	case *get != "":
		result = getFile(f, *get, stdout)
	}
	if *verbose && isQuiet(result) {
		fmt.Fprintf(stderr, "espadm: %v\n", result)
	}
	if err := f.Close(); result == nil {
		result = err
	}
	return result
}

type dirList []string

func (d *dirList) String() string {
	return strings.Join(*d, ", ")
}

func (d *dirList) Set(value string) error {
	*d = append(*d, value)
	return nil
}

func volumeLabel(label string) string {
	label = strings.ToUpper(label)
	if len(label) > 11 {
		label = label[:11]
	}
	return label
}

func parseSize(size string) (int64, error) {
	n := strings.ToUpper(strings.ReplaceAll(strings.TrimSpace(size), " ", ""))
	n = strings.TrimSuffix(n, "IB")
	n = strings.TrimSuffix(n, "B")
	n = strings.TrimSuffix(n, "I")
	multiplier := int64(1)
	if last := len(n) - 1; last >= 0 {
		switch n[last] {
		case 'K':
			multiplier, n = 1<<10, n[:last]
		case 'M':
			multiplier, n = 1<<20, n[:last]
		case 'G':
			multiplier, n = 1<<30, n[:last]
		}
	}
	value, err := strconv.ParseInt(n, 10, 64)
	if err != nil || value <= 0 {
		return 0, fmt.Errorf("invalid size %q", size)
	}
	total := value * multiplier
	if total < 1<<20 || total%sectorSize != 0 {
		return 0, fmt.Errorf("invalid size %q: must be at least 1M and a multiple of %d bytes", size, sectorSize)
	}
	return total, nil
}

func createImage(path string, espSize int64) error {
	diskSize := int64(espOffsetSectors+tailSectors)*sectorSize + espSize
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return err
	}
	if err := f.Truncate(diskSize); err != nil {
		f.Close()
		return err
	}
	st := file.New(f, false)
	defer st.Close()
	w, err := st.Writable()
	if err != nil {
		return err
	}
	table := &gpt.Table{
		LogicalSectorSize:  sectorSize,
		PhysicalSectorSize: sectorSize,
		ProtectiveMBR:      true,
		Partitions: []*gpt.Partition{{
			Index: defaultPartition,
			Start: espOffsetSectors,
			Size:  uint64(espSize),
			Type:  gpt.EFISystemPartition,
			Name:  "efiboot0",
		}},
	}
	return table.Write(w, diskSize)
}

func sortedDir(f filesystem.FileSystem, dir string) ([]fs.DirEntry, error) {
	entries, err := f.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	return entries, nil
}

func removeTree(f filesystem.FileSystem, name string) error {
	entries, err := f.ReadDir(name)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		child := path.Join(name, entry.Name())
		if !entry.IsDir() {
			if err := f.Remove(child); err != nil {
				return err
			}
			continue
		}
		if err := removeTree(f, child); err != nil {
			return err
		}
	}
	return f.Remove(name)
}

func displayPath(name string) string {
	return "/" + strings.TrimPrefix(name, rootDir+"/")
}

func getFile(f filesystem.FileSystem, name string, out io.Writer) error {
	target := path.Clean(strings.TrimPrefix(name, "/"))
	if target == rootDir {
		return fmt.Errorf("--get needs a file path, not %q", name)
	}
	info, err := f.Stat(target)
	if err != nil {
		return fmt.Errorf("%s: %w", displayPath(target), errPathNotFound)
	}
	if info.IsDir() {
		return fmt.Errorf("%s: %w", displayPath(target), errPathIsDir)
	}
	file, err := f.Open(target)
	if err != nil {
		return fmt.Errorf("%s: %w", displayPath(target), err)
	}
	defer file.Close()
	_, err = io.Copy(out, file)
	return err
}

func checkMerge(f filesystem.FileSystem, dir, source string) error {
	entries, err := os.ReadDir(source)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		target := path.Join(dir, name)
		existing, err := f.Stat(target)
		if err == nil && (!existing.IsDir() || !entry.IsDir()) {
			return fmt.Errorf("%s exists, use --force to replace it", displayPath(target))
		}
		if !entry.IsDir() {
			continue
		}
		if err := checkMerge(f, target, filepath.Join(source, name)); err != nil {
			return err
		}
	}
	return nil
}

func replaceInto(f filesystem.FileSystem, dir, source string) error {
	entries, err := os.ReadDir(source)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		target := path.Join(dir, name)
		existing, err := f.Stat(target)
		exists := err == nil
		if entry.IsDir() {
			if exists && !existing.IsDir() {
				if err := f.Remove(target); err != nil {
					return err
				}
			}
			if err := f.Mkdir(target); err != nil && !errors.Is(err, fs.ErrExist) {
				return err
			}
			if err := replaceInto(f, target, filepath.Join(source, name)); err != nil {
				return err
			}
			continue
		}
		if exists && existing.IsDir() {
			if err := removeTree(f, target); err != nil {
				return err
			}
		}
		if err := copyFile(f, target, filepath.Join(source, name)); err != nil {
			return err
		}
	}
	return nil
}

func copyFile(f filesystem.FileSystem, target, source string) error {
	out, err := f.OpenFile(target, os.O_CREATE|os.O_RDWR|os.O_TRUNC)
	if err != nil {
		return err
	}
	in, err := os.Open(source)
	if err != nil {
		out.Close()
		return err
	}
	_, err = io.Copy(out, in)
	in.Close()
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	return err
}

func listTree(f filesystem.FileSystem, dir string, out io.Writer) error {
	entries, err := sortedDir(f, dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := path.Join(dir, entry.Name())
		shown := displayPath(name)
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if entry.IsDir() {
			if _, err := fmt.Fprintf(out, "d %12d %s\n", 0, shown); err != nil {
				return err
			}
			if err := listTree(f, name, out); err != nil {
				return err
			}
			continue
		}
		if _, err := fmt.Fprintf(out, "f %12d %s\n", info.Size(), shown); err != nil {
			return err
		}
	}
	return nil
}
