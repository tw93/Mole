//go:build darwin

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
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

func TestJSONLargeFilesKeepWalkResultsWhenSpotlightFindsSparseFiles(t *testing.T) {
	root := t.TempDir()
	if isInFoldedDir(root) {
		t.Skipf("Spotlight ignores folded directory %s", root)
	}
	large := filepath.Join(root, "movie.mkv")
	writeFileWithSize(t, large, 2<<20)

	// Spotlight matches logical length. Two mostly empty images would
	// outnumber the walk's one large file and replace it in the JSON.
	var matches []string
	for _, name := range []string{"first.img", "second.img"} {
		path := filepath.Join(root, name)
		writeFileWithSize(t, path, 4096)
		if err := os.Truncate(path, spotlightMinFileSize+1); err != nil {
			t.Fatal(err)
		}
		var st syscall.Stat_t
		if err := syscall.Stat(path, &st); err != nil {
			t.Fatal(err)
		}
		if st.Blocks*512 >= largeFileWarmupMinSize {
			t.Skip("filesystem does not preserve sparse files")
		}
		matches = append(matches, path)
	}
	originalRunner := spotlightQueryRunner
	t.Cleanup(func() { spotlightQueryRunner = originalRunner })
	queried := false
	spotlightQueryRunner = func(context.Context, string, string) ([]byte, error) {
		queried = true
		return []byte(strings.Join(matches, "\x00") + "\x00"), nil
	}

	got, err := performScanForJSONE(root, false)
	if err != nil {
		t.Fatal(err)
	}
	if !queried {
		t.Fatal("expected a Spotlight query for the incomplete list")
	}
	if len(got.LargeFiles) != 1 || got.LargeFiles[0].Path != large {
		t.Fatalf("large_files = %+v, want only %s", got.LargeFiles, large)
	}
}

func TestPerformScanForJSONCountsFilesInsideFoldedDirectories(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	scanJSON := func(path string) jsonOutput { return performScanForJSON(path, false) }

	t.Run("folded directory alongside regular file and nested folded directory", func(t *testing.T) {
		root := t.TempDir()
		if err := os.WriteFile(filepath.Join(root, "README.md"), []byte("hello"), 0o644); err != nil {
			t.Fatal(err)
		}
		nm := filepath.Join(root, "node_modules", "pkg")
		if err := os.MkdirAll(nm, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(nm, "a.bin"), make([]byte, 8192), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(nm, "b.bin"), make([]byte, 8192), 0o644); err != nil {
			t.Fatal(err)
		}
		nested := filepath.Join(root, "packages", "app", "node_modules")
		if err := os.MkdirAll(nested, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(nested, "c.bin"), make([]byte, 8192), 0o644); err != nil {
			t.Fatal(err)
		}

		result := scanJSON(root)
		if result.ScanStatus != scanComplete {
			t.Fatalf("scan_status = %q, want %q", result.ScanStatus, scanComplete)
		}
		if result.TotalSize <= 0 {
			t.Fatalf("total_size = %d, want > 0", result.TotalSize)
		}
		if result.TotalFiles != 4 {
			t.Fatalf("total_files = %d, want 4 (README.md + 3 files under node_modules)", result.TotalFiles)
		}
		// Persist and reload from disk cache to verify cached TotalFiles matches.
		var filesScanned, dirsScanned, bytesScanned int64
		var currentPath atomic.Value
		currentPath.Store("")
		scanned, err := scanPathConcurrentAllEntries(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, &currentPath)
		if err != nil {
			t.Fatal(err)
		}
		if err := saveCacheToDisk(root, scanned); err != nil {
			t.Fatal(err)
		}
		cached, err := loadCacheFromDisk(root)
		if err != nil {
			t.Fatalf("loadCacheFromDisk() error = %v", err)
		}
		if cached.TotalFiles != 4 {
			t.Fatalf("cached TotalFiles = %d, want 4", cached.TotalFiles)
		}
		if cacheSchemaVersion <= 16 {
			t.Fatalf("cacheSchemaVersion = %d, want > 16 to invalidate pre-fix caches", cacheSchemaVersion)
		}
	})

	t.Run("folded and direct scans count a symlink the same way", func(t *testing.T) {
		root := t.TempDir()
		nm := filepath.Join(root, "node_modules")
		if err := os.MkdirAll(nm, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(nm, "a.bin"), make([]byte, 4096), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink("a.bin", filepath.Join(nm, "link")); err != nil {
			t.Fatal(err)
		}

		folded := scanJSON(root)
		direct := scanJSON(nm)
		if folded.TotalFiles != direct.TotalFiles || folded.TotalFiles != 1 {
			t.Fatalf("total_files through parent = %d, direct = %d, want 1 for both", folded.TotalFiles, direct.TotalFiles)
		}
	})

	t.Run("folded directory only still emits non-zero total_files in JSON", func(t *testing.T) {
		root := t.TempDir()
		nm := filepath.Join(root, "node_modules")
		if err := os.MkdirAll(nm, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(nm, "a.bin"), make([]byte, 4096), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(nm, "b.bin"), make([]byte, 4096), 0o644); err != nil {
			t.Fatal(err)
		}

		raw, err := json.Marshal(scanJSON(root))
		if err != nil {
			t.Fatal(err)
		}
		var decoded map[string]any
		if err := json.Unmarshal(raw, &decoded); err != nil {
			t.Fatal(err)
		}
		gotFiles, ok := decoded["total_files"].(float64)
		if !ok || int64(gotFiles) != 2 {
			t.Fatalf("JSON total_files = %v (present=%v), want 2; raw=%s", decoded["total_files"], ok, string(raw))
		}
	})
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

func TestJSONLastAccessUTCAndOmission(t *testing.T) {
	// Crossing midnight makes a local wall time mislabeled as UTC observable.
	access := time.Date(2026, 1, 1, 0, 15, 30, 0, time.FixedZone("UTC+0530", 5*3600+30*60))
	entries := jsonEntriesFromDirEntries([]dirEntry{
		{Name: "known", LastAccess: access},
		{Name: "unknown"},
	}, false, nil)

	raw, err := json.Marshal(entries)
	if err != nil {
		t.Fatal(err)
	}
	var rows []map[string]json.RawMessage
	if err := json.Unmarshal(raw, &rows); err != nil {
		t.Fatal(err)
	}
	if len(rows) != 2 {
		t.Fatalf("expected two entries, got %s", raw)
	}
	if got := string(rows[0]["last_access"]); got != `"2025-12-31T18:45:30Z"` {
		t.Errorf("last_access = %s, want previous day in UTC (2025-12-31T18:45:30Z)", got)
	}
	if got, present := rows[1]["last_access"]; present {
		t.Errorf("unknown last_access must be omitted, got %s", got)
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

// A multi-path JSONL run used to stop at the first path that failed, so
// `--json A missing B` printed one line and never scanned B. Every target now
// gets one line, a failed one carries its path and error, and the run still
// reports failure at the end.
func TestWriteJSONResultsMultiPathKeepsScanningAfterAFailedTarget(t *testing.T) {
	first := t.TempDir()
	third := t.TempDir()
	missing := filepath.Join(t.TempDir(), "missing")
	if err := os.WriteFile(filepath.Join(first, "a.txt"), []byte("alpha"), 0o644); err != nil {
		t.Fatalf("write a.txt: %v", err)
	}
	if err := os.WriteFile(filepath.Join(third, "c.txt"), []byte("gamma"), 0o644); err != nil {
		t.Fatalf("write c.txt: %v", err)
	}

	var buf bytes.Buffer
	err := writeJSONResults(&buf, []string{first, missing, third}, false)
	if err == nil {
		t.Fatal("writeJSONResults returned nil, want an error so the run exits nonzero")
	}

	lines := strings.Split(strings.TrimSpace(buf.String()), "\n")
	if len(lines) != 3 {
		t.Fatalf("expected 3 JSONL lines, got %d:\n%s", len(lines), buf.String())
	}

	wantPaths := map[int]string{0: first, 2: third}
	for i, want := range wantPaths {
		var rec map[string]any
		if err := json.Unmarshal([]byte(lines[i]), &rec); err != nil {
			t.Fatalf("line %d invalid JSON: %v\nline=%s", i, err, lines[i])
		}
		if _, hasErr := rec["error"]; hasErr {
			t.Errorf("line %d is a successful scan but carries an error: %s", i, lines[i])
		}
		if rec["scan_status"] != "complete" {
			t.Errorf("line %d scan_status = %v, want complete", i, rec["scan_status"])
		}
		if rec["path"] != want {
			t.Errorf("line %d path = %v, want %s", i, rec["path"], want)
		}
	}

	var failed map[string]any
	if err := json.Unmarshal([]byte(lines[1]), &failed); err != nil {
		t.Fatalf("error line invalid JSON: %v\nline=%s", err, lines[1])
	}
	if len(failed) != 2 {
		t.Errorf("error record = %s, want exactly path and error", lines[1])
	}
	if failed["path"] != missing {
		t.Errorf("error record path = %v, want %s", failed["path"], missing)
	}
	if msg, _ := failed["error"].(string); msg == "" {
		t.Errorf("error record has no error string: %s", lines[1])
	}
}

// A single target keeps today's contract: nothing on stdout, the error goes
// back to runJSONMode for stderr and exit 1.
func TestWriteJSONResultsSinglePathFailureWritesNothing(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "missing")

	var buf bytes.Buffer
	err := writeJSONResults(&buf, []string{missing}, false)
	if err == nil {
		t.Fatal("writeJSONResults returned nil for a missing single path")
	}
	if !strings.HasPrefix(err.Error(), "failed to scan directory: ") {
		t.Errorf("error = %q, want the failed to scan directory prefix", err)
	}
	if buf.Len() != 0 {
		t.Errorf("stdout = %q, want empty for a failed single target", buf.String())
	}
}

type closedJSONSink struct{}

func (closedJSONSink) Write([]byte) (int, error) {
	return 0, io.ErrClosedPipe
}

func TestWriteJSONResultsPreservesOutputErrors(t *testing.T) {
	root := t.TempDir()
	// A failed scan in a multi-target stream produces an error record.
	// Failure to write that record must not become a generic scan error.
	for _, targets := range [][]string{{root}, {filepath.Join(root, "missing"), root}} {
		if err := writeJSONResults(closedJSONSink{}, targets, false); !errors.Is(err, io.ErrClosedPipe) {
			t.Errorf("targets %v: got %v, want a wrapped write error", targets, err)
		}
	}
}
