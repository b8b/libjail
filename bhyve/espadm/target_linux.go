//go:build linux

package main

import (
	"os"
	"syscall"
	"unsafe"
)

const (
	blkGetSize64 = 0x80081272
	blkSSZGet    = 0x1268
)

func deviceGeometry(f *os.File) (int64, int, error) {
	info, err := f.Stat()
	if err != nil {
		return 0, 0, err
	}
	if info.Mode().IsRegular() {
		return info.Size(), sectorSize, nil
	}
	var (
		size   uint64
		sector int32
		errno  syscall.Errno
	)
	raw, err := f.SyscallConn()
	if err != nil {
		return 0, 0, err
	}
	if err := raw.Control(func(fd uintptr) {
		if _, _, errno = syscall.Syscall(syscall.SYS_IOCTL, fd, blkGetSize64, uintptr(unsafe.Pointer(&size))); errno != 0 {
			return
		}
		_, _, errno = syscall.Syscall(syscall.SYS_IOCTL, fd, blkSSZGet, uintptr(unsafe.Pointer(&sector)))
	}); err != nil {
		return 0, 0, err
	}
	if errno != 0 {
		return 0, 0, errno
	}
	if sector != 512 && sector != 4096 {
		sector = 512
	}
	return int64(size), int(sector), nil
}
