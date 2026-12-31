//go:build windows

package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/windows"
)

func diskFreeBytes(path string) (int64, error) {
	if path == "" {
		path = `C:\`
	}
	vol := filepath.VolumeName(path)
	if vol != "" {
		path = vol + `\`
	}
	ptr, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return 0, err
	}
	var freeBytesAvailable, totalBytes, totalFreeBytes uint64
	if err := windows.GetDiskFreeSpaceEx(ptr, &freeBytesAvailable, &totalBytes, &totalFreeBytes); err != nil {
		return 0, err
	}
	return int64(freeBytesAvailable), nil
}

func openAppendNoFollow(path string, perm os.FileMode) (*os.File, error) {
	if info, err := os.Lstat(path); err == nil && info.Mode()&os.ModeSymlink != 0 {
		return nil, errors.New("refusing to follow symlink")
	}
	return os.OpenFile(path, os.O_WRONLY|os.O_APPEND|os.O_CREATE, perm)
}

func isRootOwned(info os.FileInfo) bool {
	if info == nil {
		return false
	}
	name := strings.ToLower(info.Name())
	return name == "windows" || name == "system32"
}
