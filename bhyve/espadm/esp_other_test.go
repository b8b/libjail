//go:build !linux

package main

import (
	"io"
	"strings"
	"testing"
)

func TestAutoDetectUnsupported(t *testing.T) {
	err := run([]string{"--list"}, io.Discard, io.Discard)
	if err == nil || !strings.Contains(err.Error(), "only be found automatically on Linux") {
		t.Fatalf("auto-detected ESP without --image/--device: err = %v", err)
	}
}
