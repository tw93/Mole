package main

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestOldDownloadsCountsHardlinksOnce(t *testing.T) {
	for _, mode := range []string{"independent", "hardlinks", "mixed", "hiddenfirst", "recent"} {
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
			case "mixed":
				must(os.Mkdir(second, 0700))
				must(os.Link(first, filepath.Join(second, "alias")))
				// The folder still contributes its independent file.
				const extra = 64 << 10
				must(os.WriteFile(filepath.Join(second, "extra"), make([]byte, extra), 0600))
				must(os.Chtimes(second, old, old))
				expected += extra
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
