package main

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestOldDownloadsCountsHardlinksOnce(t *testing.T) {
	for _, mode := range []string{"independent", "hardlinks", "hiddenfirst", "recent"} {
		t.Run(mode, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			t.Setenv("XDG_CACHE_HOME", filepath.Join(home, ".cache"))
			resetOverviewSnapshotForTest()
			t.Cleanup(resetOverviewSnapshotForTest)
			dir := filepath.Join(home, "Downloads")
			must := func(err error) {
				t.Helper()
				if err != nil {
					t.Fatal(err)
				}
			}
			must(os.Mkdir(dir, 0700))
			first := filepath.Join(dir, "first")
			second := filepath.Join(dir, "second")
			const unit = 1048576
			old := time.Now().AddDate(0, 0, -100)
			must(os.WriteFile(first, make([]byte, unit), 0600))
			must(os.Chtimes(first, old, old))
			expected := int64(unit)
			switch mode {
			case "independent", "recent":
				must(os.WriteFile(second, make([]byte, unit), 0600))
				if mode == "independent" {
					must(os.Chtimes(second, old, old))
					expected += unit
				}
			case "hardlinks":
				must(os.Link(first, second))
			case "hiddenfirst":
				must(os.Link(first, filepath.Join(dir, ".alias")))
			}
			var rows []dirEntry
			for _, e := range createInsightEntries() {
				if e.Path == dir {
					rows = append(rows, e)
				}
			}
			if len(rows) != 1 {
				t.Fatal("missing insight row")
			}
			j := performOverviewScanForJSONWithEntries("/", rows, rows)
			if len(j.Entries) != 1 || j.ScanStatus != scanComplete {
				t.Fatal(j)
			}
			m := scanOverviewPathCmd(dir, 0, newScanPublication(context.Background(), nil))().(overviewSizeMsg)
			must(m.Err)
			all := performDirectoryScanForJSON(dir)
			t.Logf("expected=%d JSON=%d TUI=%d folder=%d files=%d", expected, j.Entries[0].Size, m.Size, all.TotalSize, all.TotalFiles)
			if j.Entries[0].Size != expected || m.Size != expected {
				t.Errorf("wrong Old Downloads total")
			}
			if mode == "hardlinks" && (all.TotalSize != unit || all.TotalFiles != 2) {
				t.Error("unexpected folder reference")
			}
		})
	}
}

func TestOldDownloadsCountsHardlinksSharedByFoldersOnce(t *testing.T) {
	dir := t.TempDir()
	old := time.Now().AddDate(0, 0, -100)
	// A newline in a folder name must not add a line to the parsed du output.
	folders := []string{filepath.Join(dir, "a"), filepath.Join(dir, "b\n4096")}
	for _, folder := range folders {
		if err := os.Mkdir(folder, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	first := filepath.Join(folders[0], "data")
	if err := os.WriteFile(first, make([]byte, 4<<20), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(first, filepath.Join(folders[1], "data")); err != nil {
		t.Fatal(err)
	}
	for _, folder := range folders {
		if err := os.Chtimes(folder, old, old); err != nil {
			t.Fatal(err)
		}
	}

	size, err := measureOldDownloads(context.Background(), dir, 90)
	if err != nil {
		t.Fatalf("measureOldDownloads: %v", err)
	}
	if size < 4<<20 || size >= 5<<20 {
		t.Fatalf("size %d, want the shared 4 MiB file once", size)
	}
}

func TestOldDownloadsCountsLooseAndNestedHardlinkOnce(t *testing.T) {
	dir := t.TempDir()
	loose := filepath.Join(dir, "archive\t1\n2")
	folder := filepath.Join(dir, "kit")
	writeFileWithSize(t, loose, 4<<20+7)
	writeFileWithSize(t, filepath.Join(folder, "other"), 1<<20)
	if err := os.Link(loose, filepath.Join(folder, "copy")); err != nil {
		t.Fatal(err)
	}
	old := time.Now().AddDate(0, 0, -100)
	for _, path := range []string{loose, folder} {
		if err := os.Chtimes(path, old, old); err != nil {
			t.Fatal(err)
		}
	}

	size, err := measureOldDownloads(context.Background(), dir, 90)
	if err != nil {
		t.Fatal(err)
	}
	// Allow for folder blocks, but keep the loose file's last seven bytes.
	if size < 5<<20 || size >= 6<<20 || size%1024 != 7 {
		t.Fatalf("size %d, want the loose file once plus the independent 1 MiB file and folder blocks", size)
	}
}
