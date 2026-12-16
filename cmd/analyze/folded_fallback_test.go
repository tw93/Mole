package main

import (
	"context"
	"os"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"testing"
)

func TestFoldedDirectoryFallbackCountsOnlyScannedContent(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	root := filepath.Join(home, "projects")
	folded := filepath.Join(root, "node_modules")
	file := filepath.Join(folded, "pkg", "cache", "data")
	writeFileWithSize(t, file, 8192)
	// A logical-size fallback would count the hole once even with hardlink deduplication.
	if err := os.Truncate(file, 1<<20); err != nil {
		t.Fatal(err)
	}
	writeFileWithSize(t, filepath.Join(folded, ".snapshots", "nested", "excluded"), 65536)
	if err := os.Link(file, filepath.Join(folded, "hardlink")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("missing", filepath.Join(folded, "broken-link")); err != nil {
		t.Fatal(err)
	}
	var stat syscall.Stat_t
	if err := syscall.Stat(file, &stat); err != nil {
		t.Fatal(err)
	}
	want := min(stat.Size, stat.Blocks*512)
	if want <= 0 {
		t.Fatal("fixture needs a file with allocated blocks")
	}

	for _, probe := range []struct {
		name      string
		payload   string
		wantBytes int64
		state     scanState
	}{
		{"fallback", "exit 1", want, scanComplete},
		{"subtotal", "printf '64\\tpartial\\n'; exit 1", 65536, scanPartial},
		{"success", "printf '96\\tcomplete\\n'", 98304, scanComplete},
	} {
		t.Run(probe.name, func(t *testing.T) {
			du := filepath.Join(t.TempDir(), "du")
			if err := os.WriteFile(du, []byte("#!/bin/sh\n"+probe.payload+"\n"), 0700); err != nil {
				t.Fatal(err)
			}
			useDuStub(t, du)
			for _, live := range []bool{false, true} {
				m := newModel(root, false)
				var result scanResult
				var err error
				if live {
					msg := runScanResultCmd(t, m.scanBypassingCacheCmd(root))
					result, err = msg.result, msg.err
				} else {
					result, err = scanPathConcurrentWithOptions(context.Background(), root, m.filesScanned, m.dirsScanned, m.bytesScanned, m.currentPath, 0)
				}
				if err != nil || result.State != probe.state || result.TotalFiles != 2 || result.TotalSize != probe.wantBytes {
					t.Fatalf("live=%t: got state=%s files=%d bytes=%d err=%v; want %s, 2 files, %d bytes", live, result.State, result.TotalFiles, result.TotalSize, err, probe.state, probe.wantBytes)
				}
				files := atomic.LoadInt64(m.filesScanned)
				dirs := atomic.LoadInt64(m.dirsScanned)
				bytes := atomic.LoadInt64(m.bytesScanned)
				if files != 2 || dirs != 3 || bytes != probe.wantBytes {
					t.Fatalf("live=%t: progress got %d files, %d dirs, %d bytes; want 2 files, 3 dirs, %d bytes", live, files, dirs, bytes, probe.wantBytes)
				}
			}
		})
	}
}
