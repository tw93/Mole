package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

func TestHomeBrowseUsesFullScanDespiteOverviewSnapshot(t *testing.T) {
	for _, spelling := range []string{"plain", "trailing slash"} {
		t.Run(spelling, func(t *testing.T) {
			home := t.TempDir()
			homeEnv := home
			if spelling != "plain" {
				homeEnv += string(os.PathSeparator)
			}
			t.Setenv("HOME", homeEnv)
			resetOverviewSnapshotForTest()
			t.Cleanup(resetOverviewSnapshotForTest)
			special := filepath.Join(home, "Library")
			if err := os.Mkdir(special, 0700); err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(filepath.Join(home, "Documents"), 0700); err != nil {
				t.Fatal(err)
			}
			large := filepath.Join(special, "large.bin")
			if err := os.WriteFile(large, bytes.Repeat([]byte{'x'}, 8<<20), 0600); err != nil {
				t.Fatal(err)
			}
			shared := filepath.Join(special, "shared.bin")
			if err := os.WriteFile(shared, bytes.Repeat([]byte{'y'}, 8192), 0600); err != nil {
				t.Fatal(err)
			}
			if err := os.Link(shared, filepath.Join(home, "Documents", "linked.bin")); err != nil {
				t.Fatal(err)
			}

			if _, err := measureOverviewSize(context.Background(), special); err != nil {
				t.Fatal(err)
			}
			resetOverviewSnapshotForTest()
			if size, err := loadStoredOverviewSize(special); err != nil || size <= 0 {
				t.Fatalf("overview snapshot = %d, %v", size, err)
			}

			model := newModel(home, false)
			cold := runScanResultCmd(t, model.scanBypassingCacheCmd(home))
			if cold.err != nil || cold.result.TotalFiles < 3 || cold.result.State != scanComplete || !slices.ContainsFunc(cold.result.LargeFiles, func(file fileEntry) bool { return file.Path == large }) {
				t.Fatalf("full scan control failed: %+v", cold)
			}
			model = newModel(home, false)
			live := runScanResultCmd(t, model.scanFreshCmd(home))
			if live.err != nil {
				t.Fatal(live.err)
			}
			if live.result.TotalSize != cold.result.TotalSize || live.result.TotalFiles != cold.result.TotalFiles || live.result.State != scanComplete || !slices.ContainsFunc(live.result.LargeFiles, func(file fileEntry) bool { return file.Path == large }) {
				t.Errorf("warm live scan got %d bytes, %d files, state %s, large files %v; want full scan of %d bytes and %d files including %s", live.result.TotalSize, live.result.TotalFiles, live.result.State, live.result.LargeFiles, cold.result.TotalSize, cold.result.TotalFiles, large)
			}
			json := performDirectoryScanForJSON(home)
			if json.TotalSize != cold.result.TotalSize || json.TotalFiles != cold.result.TotalFiles || json.ScanStatus != scanComplete || !slices.ContainsFunc(json.LargeFiles, func(file jsonFileEntry) bool { return file.Path == large }) {
				t.Errorf("directory JSON got %d bytes, %d files, state %s, large files %v; want full scan of %d bytes and %d files including %s", json.TotalSize, json.TotalFiles, json.ScanStatus, json.LargeFiles, cold.result.TotalSize, cold.result.TotalFiles, large)
			}
		})
	}
}
