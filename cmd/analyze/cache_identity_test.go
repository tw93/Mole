package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestDirectoryCacheRejectsReplacement(t *testing.T) {
	for _, delta := range []time.Duration{0, -time.Hour} {
		t.Run(delta.String(), func(t *testing.T) {
			home := scanHome(t)
			t.Setenv("HOME", home)
			t.Setenv("XDG_CACHE_HOME", filepath.Join(home, "cache"))
			root := filepath.Join(home, "root")
			child := filepath.Join(root, "child")
			if err := os.MkdirAll(child, 0700); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(child, "before"), make([]byte, 4096), 0600); err != nil {
				t.Fatal(err)
			}
			m := newModel(root, false)
			old := runScanResultCmd(t, m.scanFreshCmd(child))
			if old.err != nil || old.result.TotalFiles != 1 {
				t.Fatalf("warm scan = %+v", old)
			}
			if err := saveCacheToDisk(child, old.result); err != nil {
				t.Fatal(err)
			}
			if got, err := loadCacheFromDisk(child); err != nil || got.TotalFiles != 1 {
				t.Fatalf("unchanged directory cache = %v, %v", got, err)
			}
			fromDisk := runScanResultCmd(t, m.scanCmd(child))
			if fromDisk.err != nil || fromDisk.result.TotalFiles != 1 || fromDisk.stale {
				t.Fatalf("unchanged directory scan did not use the current listing: %+v", fromDisk)
			}
			before, err := os.Stat(child)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.Rename(child, filepath.Join(home, "moved")); err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(child, 0700); err != nil {
				t.Fatal(err)
			}
			stamp := before.ModTime().Add(delta)
			if err := os.Chtimes(child, stamp, stamp); err != nil {
				t.Fatal(err)
			}
			after, err := os.Stat(child)
			if err != nil {
				t.Fatal(err)
			}
			if os.SameFile(before, after) || !after.ModTime().Equal(stamp) {
				t.Fatal("fixture did not replace the directory at the requested timestamp")
			}
			for name, load := range map[string]func(string) (*cacheEntry, error){"current": loadCacheFromDisk, "stale": loadStaleCacheFromDisk} {
				if _, err := load(child); err == nil {
					t.Errorf("%s cache accepted the replaced directory", name)
				}
			}
			if n, err := peekCacheTotalFiles(child); err == nil {
				t.Errorf("estimated %d files from the replaced directory", n)
			}
			m.entries = []dirEntry{{Name: "child", Path: child, IsDir: true}}
			m.entriesAll = m.entries
			m.cache[child] = historyEntryFromScanResult(child, fromDisk.result, historyEntry{}, false)
			next, cmd := m.enterSelectedDir()
			entered := next.(model)
			if cmd == nil || !entered.scanning || len(entered.entries) != 0 {
				t.Error("entering the replaced directory reused the in-memory listing")
			}
			entered.cancelLiveScan()

			m.path = filepath.Join(child, "another")
			m.history = []historyEntry{historyEntryFromScanResult(child, fromDisk.result, historyEntry{}, false)}
			next, cmd = m.goBack()
			returned := next.(model)
			if cmd == nil || !returned.scanning || len(returned.entries) != 0 {
				t.Error("returning to the replaced directory restored the old listing")
			}
			returned.cancelLiveScan()

			if err := saveCacheToDisk(child, old.result); err == nil {
				t.Error("an in-flight result was published against the new directory")
			}
			fresh := runScanResultCmd(t, m.scanFreshCmd(root))
			if fresh.err != nil || fresh.result.TotalFiles != 0 || fresh.result.TotalSize != 0 {
				t.Errorf("re-scan reused the old directory: %+v", fresh)
			}
		})
	}
}

func TestGoBackKeepsRowsWhenOnlySameDirectoryMtimeChanged(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)
	t.Setenv("XDG_CACHE_HOME", filepath.Join(home, "cache"))
	root := filepath.Join(home, "root")
	if err := os.MkdirAll(filepath.Join(root, "child"), 0700); err != nil {
		t.Fatal(err)
	}
	version, err := readDirectoryVersion(root)
	if err != nil {
		t.Fatal(err)
	}
	rows := []dirEntry{
		{Name: "a", Path: filepath.Join(root, "a"), Size: 3},
		{Name: "b", Path: filepath.Join(root, "b"), Size: 2},
		{Name: "child", Path: filepath.Join(root, "child"), IsDir: true, Size: 1},
	}
	m := newModel(root, false)
	m.path = filepath.Join(root, "child")
	m.history = []historyEntry{{directory: version, Path: root, Entries: rows, TotalSize: 6, TotalFiles: 2, Selected: 2, State: scanComplete}}

	stamp := version.ModTime.Add(time.Minute)
	if err := os.Chtimes(root, stamp, stamp); err != nil {
		t.Fatal(err)
	}
	next, cmd := m.goBack()
	returned := next.(model)
	defer returned.cancelLiveScan()
	if len(returned.entries) != len(rows) || returned.selected != 2 {
		t.Fatalf("mtime-only change dropped the listing: rows=%d selected=%d", len(returned.entries), returned.selected)
	}
	if cmd == nil || !returned.scanning {
		t.Fatal("mtime-only change did not schedule a fresh scan")
	}
}

func TestReadDirectoryVersionNamesAFileAsNotADirectory(t *testing.T) {
	file := filepath.Join(t.TempDir(), "notes.txt")
	if err := os.WriteFile(file, []byte("x"), 0600); err != nil {
		t.Fatal(err)
	}
	_, err := readDirectoryVersion(file)
	if !errors.Is(err, syscall.ENOTDIR) || !strings.Contains(err.Error(), file) {
		t.Fatalf("file path error = %v, want not a directory naming %s", err, file)
	}
}
