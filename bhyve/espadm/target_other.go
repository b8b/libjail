//go:build !linux

package main

import (
	"errors"
	"os"
)

func deviceGeometry(f *os.File) (int64, int, error) {
	info, err := f.Stat()
	if err != nil {
		return 0, 0, err
	}
	if info.Mode().IsRegular() {
		return info.Size(), sectorSize, nil
	}
	return 0, 0, errors.New("reading a device is only implemented on Linux")
}
