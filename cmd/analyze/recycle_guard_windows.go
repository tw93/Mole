//go:build windows

package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/windows"
)

// The review reads folder listings only, about 4 s per 100,000 entries on an SSD.
// These bounds stop a runaway walk; a large game folder must fit in them.
// They are variables so tests can lower them.
var (
	recycleReviewTimeout    = 5 * time.Minute
	recycleReviewMaxEntries = 5000000
)

type recycleIdentity struct {
	volume     uint32
	high       uint32
	low        uint32
	attributes uint32
}

func readRecycleIdentity(path string) (recycleIdentity, error) {
	p, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return recycleIdentity{}, err
	}
	h, err := windows.CreateFile(p, 0, windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE,
		nil, windows.OPEN_EXISTING, windows.FILE_FLAG_BACKUP_SEMANTICS|windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return recycleIdentity{}, err
	}
	defer func() {
		// This handle only reads metadata: there are no writes to flush, and a
		// close error does not invalidate the identity already read from it.
		_ = windows.CloseHandle(h)
	}()
	var info windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(h, &info); err != nil {
		return recycleIdentity{}, err
	}
	return recycleIdentity{info.VolumeSerialNumber, info.FileIndexHigh, info.FileIndexLow, info.FileAttributes}, nil
}

// Bind every ancestor and the selected item without following a reparse point.
// The selected leaf may be a link; recycling it does not traverse its target.
func recycleIdentityChain(path string) (map[string]recycleIdentity, error) {
	chain := make(map[string]recycleIdentity)
	for current := filepath.Clean(path); ; current = filepath.Dir(current) {
		id, err := readRecycleIdentity(current)
		if err != nil {
			return nil, fmt.Errorf("cannot inspect %s: %w", current, err)
		}
		if current != filepath.Clean(path) && id.attributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
			return nil, fmt.Errorf("cannot recycle through a linked ancestor: %s", current)
		}
		chain[current] = id
		if parent := filepath.Dir(current); parent == current {
			break
		}
	}
	return chain, nil
}

// checkRecycleTree refuses path when anything below it is protected, is a reparse
// directory, or cannot be listed. Files are judged from their folder's listing;
// opening each one made large folders run out of time. Folders are still opened
// right before they are listed, so one replaced by a link is not followed.
func checkRecycleTree(path string) error {
	ctx, cancel := context.WithTimeout(context.Background(), recycleReviewTimeout)
	defer cancel()
	count := 0
	check := func(current string) error {
		if err := ctx.Err(); err != nil {
			return fmt.Errorf("recycle review incomplete: %w", err)
		}
		count++
		if count > recycleReviewMaxEntries {
			return fmt.Errorf("recycle review incomplete: too many entries")
		}
		if isProtectedPath(current) {
			return fmt.Errorf("protected path cannot be deleted: %s", current)
		}
		return nil
	}

	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if err := check(path); err != nil {
		return err
	}
	if !info.IsDir() {
		return nil
	}

	pending := []string{path}
	for len(pending) > 0 {
		dir := pending[len(pending)-1]
		pending = pending[:len(pending)-1]
		// A junction or directory symlink is not a folder to IsDir and is never
		// entered. This stops at every other reparse directory too, including
		// non-name-surrogate providers we cannot classify.
		id, err := readRecycleIdentity(dir)
		if err != nil {
			return err
		}
		if id.attributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
			return fmt.Errorf("cannot inspect reparse directory: %s", dir)
		}
		entries, err := readScanEntries(dir)
		if err != nil {
			return err
		}
		for _, entry := range entries {
			current := filepath.Join(dir, entry.Name())
			if err := check(current); err != nil {
				return err
			}
			if !entry.IsDir() {
				continue
			}
			if entry.record != nil && entry.record.Attributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
				return fmt.Errorf("cannot inspect reparse directory: %s", current)
			}
			pending = append(pending, current)
		}
	}
	return nil
}

func prepareRecycleTarget(path string) (func() error, error) {
	chain, err := recycleIdentityChain(path)
	if err != nil {
		return nil, err
	}
	if err := checkRecycleTree(path); err != nil {
		return nil, err
	}
	return func() error {
		if err := checkRecycleTree(path); err != nil {
			return err
		}
		current, err := recycleIdentityChain(path)
		if err != nil {
			return err
		}
		if len(current) != len(chain) {
			return fmt.Errorf("recycle target changed: %s", path)
		}
		for name, id := range chain {
			if current[name] != id {
				return fmt.Errorf("recycle target changed: %s", name)
			}
		}
		return nil
	}, nil
}
