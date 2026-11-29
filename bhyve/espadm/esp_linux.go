//go:build linux

package main

import (
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/diskfs/go-diskfs/backend/file"
	"github.com/diskfs/go-diskfs/partition/gpt"
)

const (
	espPartTypeGUID = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
	sysBlockDir     = "/sys/class/block"
	udevDataDir     = "/run/udev/data"
	devDir          = "/dev"
)

var errNoESPDevice = errors.New("no EFI system partition found, use --device")

func espDevicePath() (string, error) {
	name, err := findESP(sysBlockDir, udevDataDir, devDir)
	if err != nil {
		return "", err
	}
	return filepath.Join(devDir, name), nil
}

func findESP(sysBlock, udevData, devices string) (string, error) {
	if name, err := findESPFromUdev(sysBlock, udevData); err == nil {
		return name, nil
	}
	return findESPFromGPT(sysBlock, devices)
}

func findESPFromUdev(sysBlock, udevData string) (string, error) {
	entries, err := os.ReadDir(sysBlock)
	if err != nil {
		return "", err
	}
	for _, entry := range entries {
		name := entry.Name()
		dir := filepath.Join(sysBlock, name)
		if _, err := os.Stat(filepath.Join(dir, "partition")); err != nil {
			continue
		}
		devno, err := os.ReadFile(filepath.Join(dir, "dev"))
		if err != nil {
			continue
		}
		props, err := readUdevProps(filepath.Join(udevData, "b"+strings.TrimSpace(string(devno))))
		if err != nil {
			continue
		}
		if strings.EqualFold(props["ID_PART_ENTRY_TYPE"], espPartTypeGUID) {
			return name, nil
		}
	}
	return "", errNoESPDevice
}

func readUdevProps(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	props := make(map[string]string)
	for _, line := range strings.Split(string(data), "\n") {
		key, value, ok := strings.Cut(strings.TrimPrefix(line, "E:"), "=")
		if !ok || !strings.HasPrefix(line, "E:") {
			continue
		}
		props[key] = value
	}
	return props, nil
}

func findESPFromGPT(sysBlock, devices string) (string, error) {
	entries, err := os.ReadDir(sysBlock)
	if err != nil {
		return "", err
	}
	for _, entry := range entries {
		disk := entry.Name()
		dir := filepath.Join(sysBlock, disk)
		if _, err := os.Stat(filepath.Join(dir, "partition")); err == nil {
			continue
		}
		size, err := os.ReadFile(filepath.Join(dir, "size"))
		if err != nil || strings.TrimSpace(string(size)) == "0" {
			continue
		}
		name, err := espOnDisk(filepath.Join(devices, disk), dir)
		if err != nil {
			continue
		}
		return name, nil
	}
	return "", errNoESPDevice
}

func espOnDisk(device, diskDir string) (string, error) {
	f, err := os.Open(device)
	if err != nil {
		return "", err
	}
	defer f.Close()
	table, err := gpt.Read(file.New(f, true), sectorSize, sectorSize)
	if err != nil {
		return "", err
	}
	for _, part := range table.Partitions {
		if part.Type != gpt.EFISystemPartition {
			continue
		}
		return partitionDeviceName(diskDir, part.GetIndex())
	}
	return "", errNoESPDevice
}

func partitionDeviceName(diskDir string, index int) (string, error) {
	children, err := os.ReadDir(diskDir)
	if err != nil {
		return "", err
	}
	for _, child := range children {
		number, err := os.ReadFile(filepath.Join(diskDir, child.Name(), "partition"))
		if err != nil {
			continue
		}
		if strings.TrimSpace(string(number)) == strconv.Itoa(index) {
			return child.Name(), nil
		}
	}
	return "", errNoESPDevice
}
