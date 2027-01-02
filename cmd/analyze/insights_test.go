//go:build darwin

package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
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
	t.Setenv("MOLE_HAS_FDA", "1")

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

func TestOldDownloadsCountsCrossDirectoryHardlinksOnce(t *testing.T) {
	dir := t.TempDir()
	dirA := filepath.Join(dir, "dir-a")
	dirB := filepath.Join(dir, "dir-b")
	for _, sub := range []string{dirA, dirB} {
		if err := os.MkdirAll(sub, 0o755); err != nil {
			t.Fatal(err)
		}
	}

	const unit = 1 << 20
	first := filepath.Join(dirA, "shared.bin")
	second := filepath.Join(dirB, "shared-link.bin")
	if err := os.WriteFile(first, bytes.Repeat([]byte{0x5A}, unit), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(first, second); err != nil {
		t.Fatal(err)
	}
	oldTime := time.Now().AddDate(0, 0, -100)
	for _, p := range []string{first, second, dirA, dirB} {
		if err := os.Chtimes(p, oldTime, oldTime); err != nil {
			t.Fatal(err)
		}
	}

	size, err := measureOldDownloads(context.Background(), dir, 90)
	if err != nil {
		t.Fatalf("measureOldDownloads: %v", err)
	}
	// Each aged directory has a hardlink to the same 1 MiB inode; du -c across
	// both operands counts the inode once rather than once per directory.
	if size < unit || size >= int64(2*unit) {
		t.Fatalf("old downloads size = %d, want ~%d (cross-directory hardlink counted once)", size, unit)
	}
}

func TestOldDownloadsCountsLooseAPFSClonesOnce(t *testing.T) {
	dir := t.TempDir()
	const unit = 1 << 20
	orig := filepath.Join(dir, "orig.bin")
	clone := filepath.Join(dir, "clone.bin")

	data := make([]byte, unit)
	if _, err := rand.Read(data); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(orig, data, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := unix.Clonefile(orig, clone, 0); err != nil {
		if errors.Is(err, unix.ENOTSUP) || errors.Is(err, unix.EXDEV) {
			t.Skipf("volume does not support APFS clones: %v", err)
		}
		t.Fatalf("clonefile: %v", err)
	}
	oldTime := time.Now().AddDate(0, 0, -100)
	for _, p := range []string{orig, clone} {
		if err := os.Chtimes(p, oldTime, oldTime); err != nil {
			t.Fatal(err)
		}
	}

	size, err := measureOldDownloads(context.Background(), dir, 90)
	if err != nil {
		t.Fatalf("measureOldDownloads: %v", err)
	}
	if size != unit {
		t.Fatalf("old downloads size = %d, want %d (shared APFS clone counted once)", size, unit)
	}
}

func TestOldDownloadsBatchesDirectoryDuIntoSingleInvocation(t *testing.T) {
	dir := t.TempDir()
	oldTime := time.Now().AddDate(0, 0, -100)
	for i := range 20 {
		sub := filepath.Join(dir, fmt.Sprintf("folder-%02d", i))
		if err := os.MkdirAll(sub, 0o755); err != nil {
			t.Fatal(err)
		}
		f := filepath.Join(sub, "payload.bin")
		if err := os.WriteFile(f, make([]byte, 4096), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(f, oldTime, oldTime); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(sub, oldTime, oldTime); err != nil {
			t.Fatal(err)
		}
	}

	countFile := filepath.Join(t.TempDir(), "du-calls")
	stub := filepath.Join(t.TempDir(), "du")
	script := fmt.Sprintf("#!/bin/sh\necho x >> %q\nexec /usr/bin/du \"$@\"\n", countFile)
	if err := os.WriteFile(stub, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	useDuStub(t, stub)

	size, err := measureOldDownloads(context.Background(), dir, 90)
	if err != nil {
		t.Fatalf("measureOldDownloads: %v", err)
	}
	if size < 20*4096 {
		t.Fatalf("old downloads size = %d, want at least %d", size, 20*4096)
	}
	raw, err := os.ReadFile(countFile)
	if err != nil {
		t.Fatal(err)
	}
	calls := len(strings.Fields(string(raw)))
	if calls != 1 {
		t.Fatalf("du invocation count = %d, want 1 batched invocation for 20 aged folders", calls)
	}
}

func TestOldDownloadsPreservesTransientErrorOverPermissionError(t *testing.T) {
	dir := t.TempDir()
	oldTime := time.Now().AddDate(0, 0, -100)

	denied := filepath.Join(dir, "00-denied")
	if err := os.MkdirAll(denied, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(denied, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(denied, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(denied, 0o755) })
	if _, err := os.ReadDir(denied); !errors.Is(err, os.ErrPermission) {
		t.Skip("filesystem or user permits reading mode-000 directory")
	}

	slow := filepath.Join(dir, "01-slow")
	if err := os.MkdirAll(slow, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(slow, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}

	stub := filepath.Join(t.TempDir(), "du")
	script := "#!/bin/sh\necho 'du: 00-denied: Permission denied' >&2\nsleep 2\n"
	if err := os.WriteFile(stub, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	useDuStub(t, stub)

	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()

	_, err := measureOldDownloads(ctx, dir, 90)
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("measureOldDownloads error = %v, want context.DeadlineExceeded (not masked by permission error)", err)
	}
}

func BenchmarkMeasureOldDownloadsManyDirectories(b *testing.B) {
	dir := b.TempDir()
	oldTime := time.Now().AddDate(0, 0, -100)
	payload := make([]byte, 4096)
	for i := range 50 {
		sub := filepath.Join(dir, fmt.Sprintf("folder-%02d", i))
		if err := os.MkdirAll(sub, 0o755); err != nil {
			b.Fatal(err)
		}
		for j := range 5 {
			f := filepath.Join(sub, fmt.Sprintf("file-%d.bin", j))
			if err := os.WriteFile(f, payload, 0o644); err != nil {
				b.Fatal(err)
			}
			if err := os.Chtimes(f, oldTime, oldTime); err != nil {
				b.Fatal(err)
			}
		}
		if err := os.Chtimes(sub, oldTime, oldTime); err != nil {
			b.Fatal(err)
		}
	}

	b.ResetTimer()
	for b.Loop() {
		size, err := measureOldDownloads(context.Background(), dir, 90)
		if err != nil || size == 0 {
			b.Fatalf("measureOldDownloads = (%d, %v)", size, err)
		}
	}
}
