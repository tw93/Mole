//go:build darwin

package main

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

func TestReadScanDirBulkFallback(t *testing.T) {
	root := t.TempDir()
	for _, name := range []string{"z", "a", "m"} {
		if err := os.WriteFile(filepath.Join(root, name), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, tc := range []struct {
		name     string
		failures []unix.Errno
		stdlib   bool
	}{
		{"plain attributes", []unix.Errno{unix.EINVAL}, false},
		{"plain rejected", []unix.Errno{unix.EINVAL, unix.EINVAL}, true},
		{"unsupported", []unix.Errno{unix.ENOTSUP}, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			entries, err := readScanDirWithBulk(root, true, func(fd int, list attrList, buf []byte, opts uintptr) (uintptr, unix.Errno) {
				calls++
				if calls == 1 {
					if opts != unix.FSOPT_ATTR_CMN_EXTENDED || list.forkAttr != attrCmnextCloneID|attrCmnextExtFlags {
						t.Fatal("missing extended attributes")
					}
				} else if opts != 0 || list.forkAttr != 0 {
					t.Fatal("retry retained extended attributes")
				}
				if calls <= len(tc.failures) {
					return 0, tc.failures[calls-1]
				}
				if tc.stdlib {
					t.Fatal("unexpected bulk retry")
				}
				return getScanDirBulk(fd, list, buf, opts)
			})
			if err != nil {
				t.Fatal(err)
			}
			if calls < len(tc.failures) || (calls == len(tc.failures) && !tc.stdlib) || len(entries) != 3 {
				t.Fatalf("calls=%d entries=%d", calls, len(entries))
			}
			for i, name := range []string{"a", "m", "z"} {
				if entries[i].Name() != name || (entries[i].dirEntry != nil) != tc.stdlib {
					t.Fatalf("entry %d: %q, stdlib=%v", i, entries[i].Name(), entries[i].dirEntry != nil)
				}
			}
		})
	}
}

func TestReadScanDirBulkFailureAfterProgress(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "first"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	progressed := false
	entries, err := readScanDirWithBulk(root, true, func(fd int, list attrList, buf []byte, opts uintptr) (uintptr, unix.Errno) {
		if progressed {
			return 0, unix.ENOTSUP
		}
		n, errno := getScanDirBulk(fd, list, buf, opts)
		progressed = n > 0 && errno == 0
		return n, errno
	})
	if !progressed || !errors.Is(err, unix.ENOTSUP) || entries != nil {
		t.Fatalf("after partial read: entries=%d err=%v", len(entries), err)
	}
}
