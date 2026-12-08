//go:build darwin

package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func TestCreateInsightEntries(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	if entries := createInsightEntries(); len(entries) != 0 {
		t.Fatalf("empty home returned %d insight entries", len(entries))
	}
	downloads := filepath.Join(home, "Downloads")
	if err := os.Mkdir(downloads, 0755); err != nil {
		t.Fatal(err)
	}
	entries := createInsightEntries()
	if len(entries) != 1 || entries[0].Name != "Old Downloads (90d+)" || entries[0].Path != downloads {
		t.Fatalf("expected only the fixture Downloads insight, got %+v", entries)
	}

	// Verify all entries have required fields.
	for _, e := range entries {
		if e.Name == "" {
			t.Error("insight entry has empty Name")
		}
		if e.Path == "" {
			t.Error("insight entry has empty Path")
		}
		if e.Size != -1 {
			t.Errorf("insight entry %q should have Size=-1 (pending), got %d", e.Name, e.Size)
		}
		if !e.IsDir {
			t.Errorf("insight entry %q should be a directory", e.Name)
		}
	}
}

func TestCreateInsightEntriesIncludesOrbStackData(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	orbstackData := filepath.Join(home, "Library", "Group Containers", "HUAQ24HBR6.dev.orbstack", "data")
	if err := os.MkdirAll(orbstackData, 0755); err != nil {
		t.Fatal(err)
	}

	entries := createInsightEntries()
	for _, entry := range entries {
		if entry.Name == "OrbStack Data" {
			if entry.Path != orbstackData {
				t.Fatalf("OrbStack path = %q, want %q", entry.Path, orbstackData)
			}
			return
		}
	}
	t.Fatal("OrbStack Data insight not found")
}

func TestCreateInsightEntriesIncludesUvCache(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	uvCache := filepath.Join(home, ".cache", "uv")
	if err := os.MkdirAll(uvCache, 0755); err != nil {
		t.Fatal(err)
	}

	entries := createInsightEntries()
	for _, entry := range entries {
		if entry.Name == "uv Cache" {
			if entry.Path != uvCache {
				t.Fatalf("uv Cache path = %q, want %q", entry.Path, uvCache)
			}
			return
		}
	}
	t.Fatal("uv Cache insight not found")
}

func TestMeasureOldDownloads(t *testing.T) {
	// Create a temp directory with old and new files.
	dir := t.TempDir()

	// Create an old file (set mtime to 100 days ago).
	oldFile := filepath.Join(dir, "old.txt")
	if err := os.WriteFile(oldFile, []byte("old content here"), 0644); err != nil {
		t.Fatal(err)
	}
	oldTime := time.Now().AddDate(0, 0, -100)
	os.Chtimes(oldFile, oldTime, oldTime)

	// Create a new file.
	newFile := filepath.Join(dir, "new.txt")
	if err := os.WriteFile(newFile, []byte("new content"), 0644); err != nil {
		t.Fatal(err)
	}

	size, err := measureOldDownloads(context.Background(), dir, 90)
	if err != nil {
		t.Fatalf("measureOldDownloads: %v", err)
	}

	if size == 0 {
		t.Error("expected non-zero size for old files")
	}

	// Size should be approximately the size of old.txt (16 bytes) but not new.txt.
	if size > 1024 {
		t.Errorf("size %d seems too large for a 16-byte file", size)
	}
}

func TestMeasureOldDownloadsCountsAllocatedBytesOfSparseFiles(t *testing.T) {
	dir := t.TempDir()
	sparse := filepath.Join(dir, "partial.iso")
	f, err := os.Create(sparse)
	if err != nil {
		t.Fatal(err)
	}
	// Real data at the start, then a hole up to 1 GiB, so the expected size is
	// neither zero nor the logical length.
	if _, err := f.Write(bytes.Repeat([]byte{0xA5}, 64<<10)); err != nil {
		t.Fatal(err)
	}
	const logical = int64(1) << 30
	if err := f.Truncate(logical); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	oldTime := time.Now().AddDate(0, 0, -100)
	if err := os.Chtimes(sparse, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}
	var st syscall.Stat_t
	if err := syscall.Stat(sparse, &st); err != nil {
		t.Fatal(err)
	}
	allocated := st.Blocks * 512
	if allocated <= 0 || allocated >= logical {
		t.Skipf("file system did not keep the file sparse: %d of %d bytes allocated", allocated, logical)
	}

	size, err := measureOldDownloads(context.Background(), dir, 30)
	if err != nil {
		t.Fatalf("measureOldDownloads: %v", err)
	}
	// Directories are measured with du, which counts allocated blocks, and the
	// scanner uses allocated bytes when below the logical length, so a sparse
	// file must not count at its logical length.
	if size != allocated {
		t.Fatalf("old downloads size = %d, want the %d allocated bytes, not the %d-byte logical length", size, allocated, logical)
	}
}

func TestMeasureInsightSizeFallsBackToOverview(t *testing.T) {
	// For a non-Downloads path, measureInsightSize should use measureOverviewSize.
	dir := t.TempDir()
	testFile := filepath.Join(dir, "test.dat")
	if err := os.WriteFile(testFile, make([]byte, 4096), 0644); err != nil {
		t.Fatal(err)
	}

	size, err := measureInsightSize(context.Background(), dir)
	if err != nil {
		t.Fatalf("measureInsightSize: %v", err)
	}
	if size == 0 {
		t.Error("expected non-zero size")
	}
}
