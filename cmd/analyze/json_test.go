//go:build darwin

package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestPerformScanForJSONIncludesAllEntriesAndLargeFiles(t *testing.T) {
	root := t.TempDir()

	totalFiles := maxEntries + 6
	for i := 0; i < totalFiles-1; i++ {
		path := filepath.Join(root, fmt.Sprintf("small-%02d.txt", i))
		if err := os.WriteFile(path, []byte("x"), 0o644); err != nil {
			t.Fatalf("write small file %d: %v", i, err)
		}
	}

	hugeFile := filepath.Join(root, "huge.bin")
	if err := os.WriteFile(hugeFile, make([]byte, 2<<20), 0o644); err != nil {
		t.Fatalf("write huge file: %v", err)
	}

	result := performScanForJSON(root, false)

	if result.Overview {
		t.Fatalf("expected non-overview JSON result")
	}
	if got := len(result.Entries); got != totalFiles {
		t.Fatalf("expected %d entries, got %d", totalFiles, got)
	}
	if result.TotalFiles != int64(totalFiles) {
		t.Fatalf("expected %d total files, got %d", totalFiles, result.TotalFiles)
	}
	if len(result.LargeFiles) == 0 {
		t.Fatalf("expected large_files to include the large file")
	}

	foundHuge := false
	for _, file := range result.LargeFiles {
		if file.Name == "huge.bin" && file.Path == hugeFile {
			foundHuge = true
			break
		}
	}
	if !foundHuge {
		t.Fatalf("expected huge.bin in large_files, got %#v", result.LargeFiles)
	}
}

func TestJSONEntriesFromDirEntriesIncludesMetadata(t *testing.T) {
	oldAccess := time.Now().AddDate(0, 0, -120)

	entries := jsonEntriesFromDirEntries([]dirEntry{
		{
			Name:       "old.bin",
			Path:       "/tmp/old.bin",
			Size:       42,
			IsDir:      false,
			LastAccess: oldAccess,
		},
		{
			Name:  "node_modules",
			Path:  "/tmp/project/node_modules",
			Size:  128,
			IsDir: true,
		},
	}, false, nil)

	if entries[0].LastAccess == "" {
		t.Fatalf("expected last_access to be populated")
	}
	if entries[1].Cleanable != true {
		t.Fatalf("expected node_modules entry to be marked cleanable")
	}
}

func TestJSONEntriesFromDirEntriesMarksOverviewInsights(t *testing.T) {
	entry := dirEntry{
		Name:  "Old Downloads (90d+)",
		Path:  "/tmp/test-home/Downloads",
		Size:  256,
		IsDir: true,
	}

	entries := jsonEntriesFromDirEntries([]dirEntry{entry}, true, map[string]bool{
		entry.Path: true,
	})

	if len(entries) != 1 {
		t.Fatalf("expected one entry, got %d", len(entries))
	}
	if !entries[0].Insight {
		t.Fatalf("expected entry to be marked as insight")
	}
}

func TestPerformOverviewScanForJSONSchemaWithInjectedEntries(t *testing.T) {
	root := t.TempDir()
	payload := filepath.Join(root, "payload")
	if err := os.WriteFile(payload, []byte("overview"), 0o644); err != nil {
		t.Fatalf("write overview payload: %v", err)
	}

	result := performOverviewScanForJSONWithEntries("/", nil, []dirEntry{{
		Name:  "Fixture",
		Path:  root,
		IsDir: true,
		Size:  -1,
	}})

	if result.Path != "/" || !result.Overview {
		t.Fatalf("unexpected overview identity: path=%q overview=%v", result.Path, result.Overview)
	}
	if result.Entries == nil {
		t.Fatal("overview entries must be a JSON list, not nil")
	}
	if result.TotalSize <= 0 {
		t.Fatalf("expected measured overview size, got %d", result.TotalSize)
	}
}

func TestOverviewJSONTotalCountsCoveredRowsOnce(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	library := filepath.Join(home, "Library")
	docker := filepath.Join(library, "Containers", "com.docker.docker", "Data")
	sibling := filepath.Join(home, "Library-Archive")
	rows := []dirEntry{
		{Name: "Home", Path: home, IsDir: true},
		{Name: "User Library", Path: library, IsDir: true},
		{Name: "Docker Data", Path: docker, IsDir: true},
		{Name: "Library Archive", Path: sibling, IsDir: true},
	}
	// Seed the same measurements that an overview scan would reuse.
	for index, size := range []int64{300, 200, 50, 20} {
		if err := storeOverviewSize(rows[index].Path, size); err != nil {
			t.Fatal(err)
		}
	}

	result := performOverviewScanForJSONWithEntries("/", rows[2:3], rows)
	if len(result.Entries) != len(rows) || result.TotalSize != 500 {
		t.Fatalf("expected all four rows and total_size 500, got %+v", result)
	}
	withoutLibrary := performOverviewScanForJSONWithEntries("/", rows[2:3], []dirEntry{rows[0], rows[2]})
	if len(withoutLibrary.Entries) != 2 || withoutLibrary.TotalSize != 350 {
		t.Fatalf("expected Docker to count when Library is absent, got %+v", withoutLibrary)
	}
}

func TestWriteJSONResultsSinglePathPrettyAndMultiPathJSONL(t *testing.T) {
	first := t.TempDir()
	second := t.TempDir()
	if err := os.WriteFile(filepath.Join(first, "a.txt"), []byte("alpha"), 0o644); err != nil {
		t.Fatalf("write a.txt: %v", err)
	}
	if err := os.WriteFile(filepath.Join(second, "b.txt"), []byte("beta-data"), 0o644); err != nil {
		t.Fatalf("write b.txt: %v", err)
	}

	var singleBuf bytes.Buffer
	if err := writeJSONResults(&singleBuf, []string{first}, false); err != nil {
		t.Fatalf("writeJSONResults single: %v", err)
	}
	if !strings.Contains(singleBuf.String(), "\n  \"path\":") {
		t.Fatalf("single-path output should stay pretty-printed, got:\n%s", singleBuf.String())
	}
	var singleRaw map[string]any
	if err := json.Unmarshal(singleBuf.Bytes(), &singleRaw); err != nil {
		t.Fatalf("unmarshal single JSON: %v", err)
	}
	if _, ok := singleRaw["duration_ms"]; !ok {
		t.Fatalf("single JSON missing duration_ms: %#v", singleRaw)
	}

	var multiBuf bytes.Buffer
	if err := writeJSONResults(&multiBuf, []string{first, second}, false); err != nil {
		t.Fatalf("writeJSONResults multi: %v", err)
	}
	lines := strings.Split(strings.TrimSpace(multiBuf.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("expected 2 JSONL lines, got %d:\n%s", len(lines), multiBuf.String())
	}
	wantPaths := []string{first, second}
	for i, line := range lines {
		var rec struct {
			ScanStatus string `json:"scan_status"`
			Path       string `json:"path"`
			Overview   bool   `json:"overview"`
			DurationMs int64  `json:"duration_ms"`
		}
		if err := json.Unmarshal([]byte(line), &rec); err != nil {
			t.Fatalf("line %d invalid JSON: %v\nline=%s", i, err, line)
		}
		if rec.ScanStatus != "complete" {
			t.Errorf("line %d scan_status = %q, want complete", i, rec.ScanStatus)
		}
		if rec.Path != wantPaths[i] {
			t.Errorf("line %d path = %q, want %q", i, rec.Path, wantPaths[i])
		}
		if rec.Overview {
			t.Errorf("line %d overview = true, want false", i)
		}
		if rec.DurationMs < 0 {
			t.Errorf("line %d duration_ms = %d, want >= 0", i, rec.DurationMs)
		}
	}
}
