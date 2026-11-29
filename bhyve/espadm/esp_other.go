//go:build !linux

package main

import "errors"

func espDevicePath() (string, error) {
	return "", errors.New("the EFI system partition can only be found automatically on Linux; use --image, or mount it")
}
