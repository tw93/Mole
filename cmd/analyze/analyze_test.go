//go:build darwin

package main

import (
	"container/heap"
	"context"
	"encoding/gob"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// Navigation starts a replacement scan immediately, so abandoned scan work
// must release its subprocesses and workers before it can compete for I/O.
const liveScanCancellationBudget = 250 * time.Millisecond

func resetOverviewSnapshotForTest() {
	overviewSnapshotMu.Lock()
	overviewSnapshotCache = nil
	overviewSnapshotFile = nil
	overviewSnapshotMu.Unlock()
}

func runScanResultCmd(t *testing.T, cmd tea.Cmd) scanResultMsg {
	t.Helper()

	msg := cmd()
	if scanMsg, ok := scanResultMsgFromMsg(t, msg); ok {
		return scanMsg
	}
	t.Fatalf("expected scanResultMsg or live scan result, got %T", msg)
	return scanResultMsg{}
}

func scanResultMsgFromMsg(t *testing.T, msg tea.Msg) (scanResultMsg, bool) {
	t.Helper()

	switch typed := msg.(type) {
	case scanResultMsg:
		return typed, true
	case liveScanStartMsg:
		return drainLiveScanToResultMsg(t, typed), true
	case tea.BatchMsg:
		for _, batchCmd := range typed {
			if batchCmd == nil {
				continue
			}
			if scanMsg, ok := scanResultMsgFromMsg(t, batchCmd()); ok {
				return scanMsg, true
			}
		}
		return scanResultMsg{}, false
	default:
		return scanResultMsg{}, false
	}
}

func drainLiveScanToResultMsg(t *testing.T, start liveScanStartMsg) scanResultMsg {
	t.Helper()
	if start.err != nil {
		return scanResultMsg{id: start.id, path: start.path, err: start.err}
	}
	deadline := time.After(5 * time.Second)
	for {
		select {
		case event, ok := <-start.events:
			if !ok {
				t.Fatalf("live scan event channel closed without completion")
			}
			switch event.kind {
			case liveScanComplete:
				return scanResultMsg{id: start.id, path: start.path, result: event.result}
			case liveScanFailed:
				return scanResultMsg{id: start.id, path: start.path, err: event.err}
			}
		case <-deadline:
			if start.cancel != nil {
				start.cancel()
			}
			t.Fatalf("timed out waiting for live scan completion")
		}
	}
}

func cancelAndDrainLiveScan(start liveScanStartMsg) {
	if start.cancel != nil {
		start.cancel()
	}
	for range start.events {
	}
}

func installBlockingFoldedDirProbe(t *testing.T) string {
	t.Helper()

	started := filepath.Join(t.TempDir(), "folded-started")
	previous := foldedDirSizeFn
	foldedDirSizeFn = func(ctx context.Context, root string, limiter *scanLimiter, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value) (foldedDirResult, error) {
		_ = os.WriteFile(started, []byte("started"), 0o644)
		<-ctx.Done()
		return foldedDirResult{}, ctx.Err()
	}
	t.Cleanup(func() { foldedDirSizeFn = previous })
	return started
}

func waitForTestPath(t *testing.T, path string) {
	t.Helper()

	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := os.Stat(path); err == nil {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", path)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func waitForTestCondition(t *testing.T, description string, condition func() bool) {
	t.Helper()

	deadline := time.Now().Add(5 * time.Second)
	for !condition() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", description)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func rowContaining(view, needle string) string {
	for line := range strings.SplitSeq(view, "\n") {
		if strings.Contains(line, needle) {
			return line
		}
	}
	return ""
}

func progressFillCount(row string) int {
	return strings.Count(row, "█") + strings.Count(row, "▓") + strings.Count(row, "▒")
}

func TestScanPathConcurrentBasic(t *testing.T) {
	root := t.TempDir()

	rootFile := filepath.Join(root, "root.txt")
	if err := os.WriteFile(rootFile, []byte("root-data"), 0o644); err != nil {
		t.Fatalf("write root file: %v", err)
	}

	nested := filepath.Join(root, "nested")
	if err := os.MkdirAll(nested, 0o755); err != nil {
		t.Fatalf("create nested dir: %v", err)
	}

	fileOne := filepath.Join(nested, "a.bin")
	if err := os.WriteFile(fileOne, []byte("alpha"), 0o644); err != nil {
		t.Fatalf("write file one: %v", err)
	}
	fileTwo := filepath.Join(nested, "b.bin")
	if err := os.WriteFile(fileTwo, []byte(strings.Repeat("b", 32)), 0o644); err != nil {
		t.Fatalf("write file two: %v", err)
	}

	linkPath := filepath.Join(root, "link-to-a")
	if err := os.Symlink(fileOne, linkPath); err != nil {
		t.Fatalf("create symlink: %v", err)
	}

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")

	result, err := scanPathConcurrent(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current)
	if err != nil {
		t.Fatalf("scanPathConcurrent returned error: %v", err)
	}

	linkInfo, err := os.Lstat(linkPath)
	if err != nil {
		t.Fatalf("stat symlink: %v", err)
	}

	expectedDirSize := int64(len("alpha") + len(strings.Repeat("b", 32)))
	expectedRootFileSize := int64(len("root-data"))
	expectedLinkSize := getActualFileSize(linkPath, linkInfo)
	expectedTotal := expectedDirSize + expectedRootFileSize + expectedLinkSize

	if result.TotalSize != expectedTotal {
		t.Fatalf("expected total size %d, got %d", expectedTotal, result.TotalSize)
	}

	if got := atomic.LoadInt64(&filesScanned); got != 3 {
		t.Fatalf("expected 3 files scanned, got %d", got)
	}
	if dirs := atomic.LoadInt64(&dirsScanned); dirs == 0 {
		t.Fatalf("expected directory scan count to increase")
	}
	if bytes := atomic.LoadInt64(&bytesScanned); bytes == 0 {
		t.Fatalf("expected byte counter to increase")
	}
	foundSymlink := false
	for _, entry := range result.Entries {
		if strings.HasSuffix(entry.Name, " →") {
			foundSymlink = true
			if entry.IsDir {
				t.Fatalf("symlink entry should not be marked as directory")
			}
		}
	}
	if !foundSymlink {
		t.Fatalf("expected symlink entry to be present in scan result")
	}
}

// TestScanPathConcurrentDedupsHardlinks guards #906: a file with multiple
// hardlinks (e.g. Final Cut Pro managed media) must be counted once, the way
// `du` does, instead of once per link.
func TestScanPathConcurrentDedupsHardlinks(t *testing.T) {
	root := t.TempDir()

	nested := filepath.Join(root, "nested")
	other := filepath.Join(root, "other")
	for _, d := range []string{nested, other} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", d, err)
		}
	}

	original := filepath.Join(nested, "media.bin")
	if err := os.WriteFile(original, []byte(strings.Repeat("x", 4096)), 0o644); err != nil {
		t.Fatalf("write original: %v", err)
	}
	// Two more hardlinks to the same inode, one in this dir and one in a
	// sibling dir, so the shared scan-wide dedup set is exercised.
	for _, link := range []string{
		filepath.Join(nested, "media-copy.bin"),
		filepath.Join(other, "media-link.bin"),
	} {
		if err := os.Link(original, link); err != nil {
			t.Fatalf("hardlink %s: %v", link, err)
		}
	}
	// An unrelated plain file that must still be counted in full.
	plain := filepath.Join(other, "plain.bin")
	if err := os.WriteFile(plain, []byte("plaindata"), 0o644); err != nil {
		t.Fatalf("write plain: %v", err)
	}

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")

	result, err := scanPathConcurrent(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current)
	if err != nil {
		t.Fatalf("scanPathConcurrent returned error: %v", err)
	}

	mediaInfo, err := os.Lstat(original)
	if err != nil {
		t.Fatalf("stat original: %v", err)
	}
	plainInfo, err := os.Lstat(plain)
	if err != nil {
		t.Fatalf("stat plain: %v", err)
	}
	want := getActualFileSize(original, mediaInfo) + getActualFileSize(plain, plainInfo)
	if result.TotalSize != want {
		t.Fatalf("expected hardlinked media counted once (total %d), got %d", want, result.TotalSize)
	}
	if !result.hasSharedFiles {
		t.Fatalf("expected hasSharedFiles flag to be set when a hardlink is deduped")
	}
}

func TestDirectoryJSONDeduplicatesHardlinksAcrossRepeatedScans(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	root := t.TempDir()
	left := filepath.Join(root, "left", "nested")
	right := filepath.Join(root, "right")
	plain := filepath.Join(root, "independent")
	for _, dir := range []string{left, right, plain} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	source := filepath.Join(left, "media.bin")
	control := filepath.Join(plain, "ordinary.bin")
	payload := make([]byte, subdirCacheMinSize+4096)
	for _, path := range []string{source, control} {
		if err := os.WriteFile(path, payload, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Link(source, filepath.Join(right, "media-link.bin")); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(source)
	if err != nil {
		t.Fatal(err)
	}
	size := getActualFileSize(source, info)
	if size < subdirCacheMinSize {
		t.Fatalf("fixture allocated %d bytes, below cache threshold", size)
	}
	for attempt := 1; attempt <= 3; attempt++ {
		result := performDirectoryScanForJSON(root)
		if result.ScanStatus != scanComplete || result.TotalSize != 2*size || result.TotalFiles != 3 || len(result.LargeFiles) != 2 {
			t.Fatalf("scan %d: status=%s size=%d files=%d large=%d; want complete, %d bytes, 3 paths, 2 large files",
				attempt, result.ScanStatus, result.TotalSize, result.TotalFiles, len(result.LargeFiles), 2*size)
		}
	}
	if _, err := loadCacheFromDisk(plain); err != nil {
		t.Fatalf("independent subtree should still be cached: %v", err)
	}
}

func TestPerformScanForJSONCountsTopLevelFiles(t *testing.T) {
	root := t.TempDir()

	rootFile := filepath.Join(root, "root.txt")
	if err := os.WriteFile(rootFile, []byte("root-data"), 0o644); err != nil {
		t.Fatalf("write root file: %v", err)
	}

	nested := filepath.Join(root, "nested")
	if err := os.MkdirAll(nested, 0o755); err != nil {
		t.Fatalf("create nested dir: %v", err)
	}

	nestedFile := filepath.Join(nested, "nested.txt")
	if err := os.WriteFile(nestedFile, []byte("nested-data"), 0o644); err != nil {
		t.Fatalf("write nested file: %v", err)
	}

	result := performScanForJSON(root, false)

	if result.TotalFiles != 2 {
		t.Fatalf("expected 2 files in JSON output, got %d", result.TotalFiles)
	}
}

func TestDeletePathWithProgress(t *testing.T) {
	skipIfFinderUnavailable(t)

	parent := t.TempDir()
	target := filepath.Join(parent, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}

	files := []string{
		filepath.Join(target, "one.txt"),
		filepath.Join(target, "two.txt"),
	}
	for _, f := range files {
		if err := os.WriteFile(f, []byte("content"), 0o644); err != nil {
			t.Fatalf("write %s: %v", f, err)
		}
	}

	var counter int64
	count, err := trashPathWithProgress(target, &counter)
	if err != nil {
		t.Fatalf("trashPathWithProgress returned error: %v", err)
	}
	if count != 1 {
		t.Fatalf("expected one path-level Trash operation, got %d", count)
	}
	if _, err := os.Stat(target); !os.IsNotExist(err) {
		t.Fatalf("expected target to be moved to Trash, stat err=%v", err)
	}
}

func TestOverviewStoreAndLoad(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	path := filepath.Join(home, "project")
	want := int64(123456)

	if err := storeOverviewSize(path, want); err != nil {
		t.Fatalf("storeOverviewSize: %v", err)
	}

	got, err := loadStoredOverviewSize(path)
	if err != nil {
		t.Fatalf("loadStoredOverviewSize: %v", err)
	}
	if got != want {
		t.Fatalf("snapshot mismatch: want %d, got %d", want, got)
	}

	// Reload from disk and ensure value persists.
	resetOverviewSnapshotForTest()
	got, err = loadStoredOverviewSize(path)
	if err != nil {
		t.Fatalf("loadStoredOverviewSize after reset: %v", err)
	}
	if got != want {
		t.Fatalf("snapshot mismatch after reset: want %d, got %d", want, got)
	}
}

func TestUpdateKeyEscGoesBackFromDirectoryView(t *testing.T) {
	m := model{
		path: "/tmp/child",
		history: []historyEntry{
			{
				Path:        "/tmp",
				Entries:     []dirEntry{{Name: "child", Path: "/tmp/child", Size: 1, IsDir: true}},
				TotalSize:   1,
				Selected:    0,
				EntryOffset: 0,
			},
		},
		entries: []dirEntry{{Name: "file.txt", Path: "/tmp/child/file.txt", Size: 1}},
	}

	updated, cmd := m.updateKey(tea.KeyPressMsg{Code: tea.KeyEsc})
	if cmd != nil {
		t.Fatalf("expected no command when returning from cached history, got %v", cmd)
	}

	got, ok := updated.(model)
	if !ok {
		t.Fatalf("expected model, got %T", updated)
	}
	if got.path != "/tmp" {
		t.Fatalf("expected path /tmp after Esc, got %s", got.path)
	}
	if got.status == "" {
		t.Fatalf("expected status to be updated after Esc navigation")
	}
}

func TestUpdateKeyCtrlCQuits(t *testing.T) {
	m := model{}

	_, cmd := m.updateKey(tea.KeyPressMsg{Code: 'c', Mod: tea.ModCtrl})
	if cmd == nil {
		t.Fatalf("expected quit command for Ctrl+C")
	}
	if _, ok := cmd().(tea.QuitMsg); !ok {
		t.Fatalf("expected tea.QuitMsg from quit command")
	}
}

func TestUpdateKeyPagesThroughAnalyzeLists(t *testing.T) {
	t.Run("directory viewport", func(t *testing.T) {
		m := model{height: 16, entries: make([]dirEntry, 20), selected: 8}
		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyPgDown})
		m = updated.(model)
		if m.selected != 13 || m.offset != 6 {
			t.Fatalf("after Page Down got selected=%d offset=%d, want 13 and 6", m.selected, m.offset)
		}
		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyPgUp})
		m = updated.(model)
		if m.selected != 8 || m.offset != 6 {
			t.Fatalf("after Page Up got selected=%d offset=%d, want 8 and 6", m.selected, m.offset)
		}
	})

	t.Run("large files clamps at both ends", func(t *testing.T) {
		m := model{height: 15, showLargeFiles: true, largeFiles: make([]fileEntry, 4)}
		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyPgDown})
		m = updated.(model)
		if m.largeSelected != 3 || m.largeOffset != 0 {
			t.Fatalf("after Page Down got selected=%d offset=%d, want 3 and 0", m.largeSelected, m.largeOffset)
		}
		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyPgUp})
		m = updated.(model)
		if m.largeSelected != 0 || m.largeOffset != 0 {
			t.Fatalf("after Page Up got selected=%d offset=%d, want 0 and 0", m.largeSelected, m.largeOffset)
		}
	})
}

func TestScrollMarginKeepsLookaheadAndReachesBothEnds(t *testing.T) {
	// height=16 -> viewport=10, margin=10/4=2, maxOffset=10 for 20 entries.
	m := model{height: 16, entries: make([]dirEntry, 20)}
	for step := 1; step < 20; step++ {
		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
		m = updated.(model)
		if m.selected != step {
			t.Fatalf("step %d: selected=%d", step, m.selected)
		}
		switch {
		case step <= 7:
			if m.offset != 0 {
				t.Fatalf("step %d: scrolled too early, offset=%d", step, m.offset)
			}
		case step <= 17:
			if want := step - 10 + 1 + 2; m.offset != want {
				t.Fatalf("step %d: offset=%d, want %d for 2-row bottom lookahead", step, m.offset, want)
			}
		default:
			if m.offset != 10 {
				t.Fatalf("step %d: offset=%d, want clamped maxOffset 10", step, m.offset)
			}
		}
	}

	for step := 18; step >= 0; step-- {
		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyUp})
		m = updated.(model)
		if m.selected != step {
			t.Fatalf("up step %d: selected=%d", step, m.selected)
		}
		switch {
		case step >= 12:
			if m.offset != 10 {
				t.Fatalf("up step %d: scrolled too early, offset=%d", step, m.offset)
			}
		case step >= 2:
			if want := step - 2; m.offset != want {
				t.Fatalf("up step %d: offset=%d, want %d for 2-row top lookahead", step, m.offset, want)
			}
		default:
			if m.offset != 0 {
				t.Fatalf("up step %d: offset=%d, want clamped 0", step, m.offset)
			}
		}
	}

	// Tiny viewports shrink the margin so selection never escapes [offset, offset+viewport).
	for _, height := range []int{7, 8, 9, 10} {
		tiny := model{height: height, entries: make([]dirEntry, 10)}
		viewport := calculateViewport(height, false)
		for range 10 {
			updated, _ := tiny.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
			tiny = updated.(model)
			if tiny.selected < tiny.offset || tiny.selected >= tiny.offset+viewport {
				t.Fatalf("height %d: selected %d escaped [%d, %d)", height, tiny.selected, tiny.offset, tiny.offset+viewport)
			}
		}
	}
}

func TestAnalyzeViewFits80ColumnTerminal(t *testing.T) {
	old := time.Now().Add(-400 * 24 * time.Hour)
	longDir := "/Users/example/Library/Application Support/SomeVeryLongVendorName/NestedCacheFolder"

	assertMaxWidth := func(t *testing.T, label, rendered string, limit int) {
		t.Helper()
		for i, line := range strings.Split(ansi.Strip(rendered), "\n") {
			if w := displayWidth(line); w > limit {
				t.Fatalf("%s line %d is %d columns (> %d): %q", label, i+1, w, limit, line)
			}
		}
	}

	dirModel := model{
		path:      longDir,
		width:     80,
		height:    24,
		scanState: scanComplete,
		totalSize: 6_100_000_000,
		history:   []historyEntry{{Path: "/Users/example/Library"}},
		entries: []dirEntry{
			{Name: "Containers", Path: longDir + "/Containers", Size: 3_500_000_000, IsDir: true, State: scanComplete, LastAccess: old},
			{Name: "Application Support", Path: longDir + "/Application Support", Size: 1_300_000_000, IsDir: true, State: scanComplete},
			{Name: "Caches", Path: longDir + "/Caches", Size: 1_300_000_000, IsDir: true, State: scanComplete},
		},
		largeFiles: []fileEntry{
			{Name: "archive-bundle-2026-backup.tar.zst", Path: longDir + "/archive-bundle-2026-backup.tar.zst", Size: 3_500_000_000},
		},
	}

	dirView := dirModel.View().Content
	assertMaxWidth(t, "80-col directory view", dirView, 80)
	strippedDir := ansi.Strip(dirView)
	if !strings.Contains(rowContaining(strippedDir, "Containers"), "3.5 GB") {
		t.Fatalf("expected uncropped 3.5 GB unit in 80-col directory row:\n%s", strippedDir)
	}

	largeModel := dirModel
	largeModel.showLargeFiles = true
	largeView := largeModel.View().Content
	assertMaxWidth(t, "80-col large-files view", largeView, 80)
	if !strings.Contains(rowContaining(ansi.Strip(largeView), ".tar.zst"), "3.5 GB") {
		t.Fatalf("expected uncropped 3.5 GB unit in 80-col large-files row:\n%s", ansi.Strip(largeView))
	}

	overviewModel := model{
		path:       "/",
		isOverview: true,
		width:      80,
		height:     24,
		scanState:  scanComplete,
		totalSize:  3_500_000_000,
		diskFree:   42_000_000_000,
		history:    []historyEntry{{Path: "/Users/example"}},
		entries: []dirEntry{
			{Name: "User Library", Path: "/Users/example/Library", Size: 3_500_000_000, IsDir: true, State: scanComplete, LastAccess: old},
		},
	}
	assertMaxWidth(t, "80-col overview", overviewModel.View().Content, 80)

	// Widening reveals the full 24-cell bar, secondary hints, and age markers.
	dirModel.width = 130
	wideStripped := ansi.Strip(dirModel.View().Content)
	if !strings.Contains(wideStripped, ">1yr") || !strings.Contains(wideStripped, "P Preview") || !strings.Contains(wideStripped, "F File") {
		t.Fatalf("expected wide terminal to reveal age hint and secondary controls:\n%s", wideStripped)
	}
}

func TestIsAppBundleEntry(t *testing.T) {
	tests := []struct {
		name  string
		entry dirEntry
		want  bool
	}{
		{name: "lowercase bundle", entry: dirEntry{Name: "Safari.app", IsDir: true}, want: true},
		{name: "uppercase extension", entry: dirEntry{Name: "Safari.APP", IsDir: true}, want: true},
		{name: "file", entry: dirEntry{Name: "report.app", IsDir: false}, want: false},
		{name: "longer extension", entry: dirEntry{Name: "Notes.application", IsDir: true}, want: false},
		{name: "no extension", entry: dirEntry{Name: "Safari", IsDir: true}, want: false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := isAppBundleEntry(tt.entry); got != tt.want {
				t.Errorf("isAppBundleEntry(%+v) = %v, want %v", tt.entry, got, tt.want)
			}
		})
	}
}

func TestUninstallCommandForApp(t *testing.T) {
	tests := []struct {
		name  string
		input string
		want  string
	}{
		{name: "simple", input: "Safari.app", want: "mo uninstall Safari"},
		{name: "space", input: "Google Chrome.app", want: "mo uninstall 'Google Chrome'"},
		{name: "dollar", input: "My$App.app", want: "mo uninstall 'My$App'"},
		{name: "command substitution", input: "Unsafe$(printf HACKED).app", want: "mo uninstall 'Unsafe$(printf HACKED)'"},
		{name: "semicolon", input: "Foo;Bar.app", want: "mo uninstall 'Foo;Bar'"},
		{name: "backtick", input: "My`App.app", want: "mo uninstall 'My`App'"},
		{name: "single quote", input: "Bob's App.app", want: `mo uninstall 'Bob'\''s App'`},
		{name: "leading dash", input: "-Example.app", want: "mo uninstall <App>"},
		{name: "tab", input: "Tabbed\tApp.app", want: "mo uninstall <App>"},
		{name: "newline", input: "Split\nApp.app", want: "mo uninstall <App>"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := uninstallCommandForApp(tt.input); got != tt.want {
				t.Errorf("uninstallCommandForApp(%q) = %q, want %q", tt.input, got, tt.want)
			}
		})
	}
}

func TestViewDeleteConfirmShowsUninstallHintForAppBundle(t *testing.T) {
	entry := dirEntry{Name: "Safari.app", Path: "/Applications/Safari.app", Size: 1, IsDir: true}
	m := model{
		path:          "/Applications",
		entries:       []dirEntry{entry},
		width:         120,
		height:        24,
		deleteConfirm: true,
		deleteTarget:  &entry,
	}

	view := m.View().Content
	if !strings.Contains(view, "mo uninstall Safari") {
		t.Fatalf("expected app-specific uninstall command, got:\n%s", view)
	}
	if !strings.Contains(view, "only the bundle moves to Trash") {
		t.Fatalf("expected bundle-only warning, got:\n%s", view)
	}
}

func TestViewDeleteConfirmNoHintForRegularDirectory(t *testing.T) {
	entry := dirEntry{Name: "cache", Path: "/tmp/cache", Size: 1, IsDir: true}
	m := model{
		path:          "/tmp",
		entries:       []dirEntry{entry},
		width:         120,
		height:        24,
		deleteConfirm: true,
		deleteTarget:  &entry,
	}

	view := m.View().Content
	if strings.Contains(view, "mo uninstall") {
		t.Fatalf("did not expect uninstall hint for a regular directory, got:\n%s", view)
	}
}

func TestViewDeleteConfirmMultiSelectShowsGenericHint(t *testing.T) {
	app := dirEntry{Name: "Safari.app", Path: "/Applications/Safari.app", Size: 1, IsDir: true}
	cache := dirEntry{Name: "cache", Path: "/Applications/cache", Size: 1, IsDir: true}
	m := model{
		path:          "/Applications",
		entries:       []dirEntry{app, cache},
		multiSelected: map[string]bool{app.Path: true, cache.Path: true},
		width:         120,
		height:        24,
		deleteConfirm: true,
		deleteTarget:  &cache,
	}

	view := m.View().Content
	if !strings.Contains(view, "mo uninstall <App>") {
		t.Fatalf("expected generic uninstall hint for multi-select containing an app bundle, got:\n%s", view)
	}
}

func TestViewDeleteConfirmFitsInShortTerminal(t *testing.T) {
	entries := make([]dirEntry, 15)
	for i := range entries {
		name := fmt.Sprintf("folder-%02d", i)
		entries[i] = dirEntry{
			Name:  name,
			Path:  filepath.Join("/tmp/work", name),
			Size:  int64((15 - i) * 1024),
			IsDir: true,
		}
	}

	assertFits := func(t *testing.T, view string, height int, wantSubstrings ...string) {
		t.Helper()
		rendered := strings.TrimSuffix(view, "\n")
		lines := strings.Split(rendered, "\n")
		if len(lines) > height {
			t.Fatalf("rendered %d lines, exceeds terminal height %d:\n%s", len(lines), height, rendered)
		}
		visible := strings.Join(lines[:min(len(lines), height)], "\n")
		for _, want := range wantSubstrings {
			if !strings.Contains(visible, want) {
				t.Fatalf("missing %q within %d-row viewport:\n%s", want, height, visible)
			}
		}
	}

	t.Run("directory 15 entries at 21 rows keeps confirm and bottom selection visible", func(t *testing.T) {
		m := model{
			path:          "/tmp/work",
			width:         100,
			height:        21,
			entries:       entries,
			entriesAll:    entries,
			totalSize:     1 << 20,
			selected:      14,
			multiSelected: make(map[string]bool),
		}

		updated, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
		m = updated.(model)
		if !m.deleteConfirm || m.deleteTarget == nil {
			t.Fatalf("expected deleteConfirm active, got confirm=%v target=%v", m.deleteConfirm, m.deleteTarget)
		}
		assertFits(t, m.View().Content, 21, "Move to Trash:", "Press Enter to confirm", "folder-14")

		updated, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
		m = updated.(model)
		if m.deleteConfirm || m.offset != 0 {
			t.Fatalf("expected esc to clear confirm and restore offset 0, got confirm=%v offset=%d", m.deleteConfirm, m.offset)
		}
	})

	t.Run("app bundle hint fits at 21 rows", func(t *testing.T) {
		apps := make([]dirEntry, 15)
		copy(apps, entries)
		apps[0] = dirEntry{Name: "Safari.app", Path: "/Applications/Safari.app", Size: 2048, IsDir: true}
		m := model{
			path:          "/Applications",
			width:         100,
			height:        21,
			entries:       apps,
			entriesAll:    apps,
			totalSize:     1 << 20,
			selected:      0,
			multiSelected: make(map[string]bool),
		}

		updated, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
		m = updated.(model)
		assertFits(t, m.View().Content, 21, "Press Enter to confirm", "mo uninstall Safari")
	})

	t.Run("filtered directory and large files view fit at 21 rows", func(t *testing.T) {
		m := model{
			path:          "/tmp/work",
			width:         100,
			height:        21,
			entries:       entries,
			entriesAll:    entries,
			entryFilter:   "folder",
			totalSize:     1 << 20,
			selected:      14,
			multiSelected: make(map[string]bool),
		}
		updated, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
		m = updated.(model)
		assertFits(t, m.View().Content, 21, "Filter:", "Press Enter to confirm", "folder-14")

		largeFiles := make([]fileEntry, 16)
		for i := range largeFiles {
			name := fmt.Sprintf("large-%02d.bin", i)
			largeFiles[i] = fileEntry{
				Name: name,
				Path: filepath.Join("/tmp/work", name),
				Size: int64((16 - i) << 20),
			}
		}
		lm := model{
			path:               "/tmp/work",
			width:              100,
			height:             21,
			showLargeFiles:     true,
			largeFiles:         largeFiles,
			largeFilesAll:      largeFiles,
			largeSelected:      15,
			largeMultiSelected: make(map[string]bool),
		}
		updated, _ = lm.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
		lm = updated.(model)
		assertFits(t, lm.View().Content, 21, "Press Enter to confirm", "large-15.bin")
	})
}

func TestDeleteConfirmationAfterResize(t *testing.T) {
	for _, top := range []bool{false, true} {
		t.Run(fmt.Sprintf("top=%v", top), func(t *testing.T) {
			entry := dirEntry{Name: "folder-00", Path: "/tmp/work/folder-00", Size: 10}
			m := model{
				path:           "/tmp/work",
				width:          80,
				height:         21,
				showLargeFiles: top,
				entries:        []dirEntry{entry},
				entryFilter:    "folder",
				largeFiles:     []fileEntry{{Name: entry.Name, Path: entry.Path, Size: entry.Size}},
				largeFilter:    "folder",
			}
			next, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
			next, _ = next.Update(tea.WindowSizeMsg{Width: 80, Height: 9})
			view := next.View().Content
			if strings.Count(view, "\n")+1 > 9 || !strings.Contains(view, entry.Name) || !strings.Contains(view, "Press Enter to confirm") {
				t.Fatalf("filtered list displaced the confirmation:\n%s", view)
			}
			cancelled, cmd := next.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
			if cmd != nil || cancelled.(model).deleteConfirm || !strings.Contains(cancelled.View().Content, "Filter:") {
				t.Fatal("Esc did not return to the filtered listing")
			}
		})
	}
}

func TestDeletePromptKeepsNameAtRightEdge(t *testing.T) {
	const width = 50
	// The space after "project" fills the row. The next hyphen needs its own cell.
	name := "A quite long archive for a project - 2026.zip"
	entry := dirEntry{Name: name, Path: filepath.Join("/tmp/work", name), Size: 10}
	m := model{path: "/tmp/work", width: width, height: 6, entries: []dirEntry{entry}}
	next, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
	var visible strings.Builder
	for line := range strings.SplitSeq(next.View().Content, "\n") {
		visible.WriteString(ansi.Truncate(ansi.Strip(line), width, ""))
	}
	compact := strings.Join(strings.Fields(visible.String()), "")
	if !strings.Contains(compact, "project-2026.zip") || !strings.Contains(compact, "ESCcancel") {
		t.Fatalf("clipped confirmation: %q", visible.String())
	}
}

func TestDeleteWaitsForVisibleAppPrompt(t *testing.T) {
	entry := dirEntry{Name: "Safari.app", Path: "/Applications/Safari.app", Size: 1, IsDir: true}
	m := model{path: "/Applications", width: 80, height: 21, entries: []dirEntry{entry}}
	next, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
	for _, size := range []tea.WindowSizeMsg{{Width: 20, Height: 1}, {Width: 80}, {Height: 21}} {
		next, _ = next.Update(size)
		if size.Width > 0 && size.Height > 0 {
			hint := ansi.Truncate(next.View().Content, size.Width, "")
			if !strings.Contains(hint, "Esc") || !strings.Contains(hint, "Resize") {
				t.Errorf("clipped hint: %q", hint)
			}
		}
		after, cmd := next.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
		if cmd != nil || !after.(model).deleteConfirm || after.(model).deleting {
			t.Fatalf("Enter accepted a hidden confirmation at %dx%d", size.Width, size.Height)
		}
		next = after
	}
	next, _ = next.Update(tea.WindowSizeMsg{Width: 80, Height: 6})
	view := next.View().Content
	if strings.Count(view, "\n")+1 > 6 || !strings.Contains(view, "Press Enter to confirm") || !strings.Contains(view, "mo uninstall Safari") {
		t.Fatalf("missing confirmation or bundle warning:\n%s", view)
	}
	// Inspect the returned command without running it.
	after, cmd := next.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd == nil || !after.(model).deleting {
		t.Fatal("Enter did not accept the visible confirmation")
	}
}

func TestViewShowsEscBackAndCtrlCQuitHints(t *testing.T) {
	m := model{
		path:       "/tmp/project",
		history:    []historyEntry{{Path: "/tmp"}},
		entries:    []dirEntry{{Name: "cache", Path: "/tmp/project/cache", Size: 1, IsDir: true}},
		largeFiles: []fileEntry{{Name: "large.bin", Path: "/tmp/project/large.bin", Size: 1024}},
		totalSize:  1024,
	}

	view := m.View().Content
	if !strings.Contains(view, "Esc Back") {
		t.Fatalf("expected Esc Back hint in view, got:\n%s", view)
	}
	if !strings.Contains(view, "Ctrl+C Quit") {
		t.Fatalf("expected Ctrl+C Quit hint in view, got:\n%s", view)
	}
}

func TestOverviewPendingSizeUsesScanningSpinner(t *testing.T) {
	// A pending overview row reuses the list view's animated scanning idiom
	// instead of a static text placeholder: "pending.." broke the numeric
	// column rhythm, and a static "--" read as stuck. The spinner string is
	// exactly 10 display columns, flush with the right-aligned sizes.
	m := model{
		isOverview: true,
		path:       "/",
		entries: []dirEntry{
			{Name: "Applications", Path: "/Applications", Size: 16 << 30, IsDir: true},
			{Name: "iOS Backups", Path: "/tmp/backups", Size: -1, IsDir: true},
		},
		totalSize: 16 << 30,
	}

	view := m.View().Content
	if strings.Contains(view, "pending") {
		t.Fatalf("pending rows must not render a text placeholder, got:\n%s", view)
	}
	if !strings.Contains(view, fmt.Sprintf("%s scanning", spinnerFrames[0])) {
		t.Fatalf("expected animated scanning placeholder for pending row, got:\n%s", view)
	}
}

func TestViewKeepsCachedEntriesWhileRefreshing(t *testing.T) {
	m := model{
		path:             "/tmp/project/child",
		history:          []historyEntry{{Path: "/tmp/project"}},
		entries:          []dirEntry{{Name: "warmed-child", Path: "/tmp/project/child/warmed-child", Size: 100, IsDir: true}},
		totalSize:        100,
		scanning:         true,
		viewNeedsRefresh: true,
	}

	view := m.View().Content
	if !strings.Contains(view, "warmed-child") {
		t.Fatalf("expected cached entry to render during refresh, got:\n%s", view)
	}
	if !strings.Contains(view, "Showing cached results while refreshing") {
		t.Fatalf("expected refreshing hint during cached refresh, got:\n%s", view)
	}
}

func TestViewBlanksToScanOnlyWithoutWarmCache(t *testing.T) {
	// Right after entering an uncached child, m.entries still holds the parent's
	// stale entries while viewNeedsRefresh is false. The view must not paint
	// those stale rows under the new path; it stays scan-only until results land.
	m := model{
		path:             "/tmp/project/child",
		history:          []historyEntry{{Path: "/tmp/project"}},
		entries:          []dirEntry{{Name: "stale-parent-row", Path: "/tmp/project/stale-parent-row", Size: 100, IsDir: true}},
		totalSize:        100,
		scanning:         true,
		viewNeedsRefresh: false,
	}

	view := m.View().Content
	if strings.Contains(view, "stale-parent-row") {
		t.Fatalf("expected scan-only view to hide stale entries, got:\n%s", view)
	}
	if strings.Contains(view, "Showing cached results while refreshing") {
		t.Fatalf("did not expect cached-refresh hint without a warm cache, got:\n%s", view)
	}
	if !strings.Contains(view, "Scanning") {
		t.Fatalf("expected scan-only view to show scanning progress, got:\n%s", view)
	}
}

func TestOverviewViewShowsFreeSpaceLabel(t *testing.T) {
	m := model{
		path:       "/",
		isOverview: true,
		diskFree:   123_400_000,
		entries:    []dirEntry{{Name: "Home", Path: "/tmp/home", Size: 1, IsDir: true}},
	}

	view := m.View().Content
	want := fmt.Sprintf("(%s free)", humanizeBytes(m.diskFree))
	if !strings.Contains(view, want) {
		t.Fatalf("expected free-space label %q in overview view, got:\n%s", want, view)
	}
}

func TestOverviewViewOmitsFreeSpaceLabelWhenUnknown(t *testing.T) {
	m := model{
		path:       "/",
		isOverview: true,
		diskFree:   0,
		entries:    []dirEntry{{Name: "Home", Path: "/tmp/home", Size: 1, IsDir: true}},
	}

	view := m.View().Content
	if strings.Contains(view, "free)") {
		t.Fatalf("expected overview view to omit free-space label when unavailable, got:\n%s", view)
	}
}

func TestOverviewViewUsesTextOnlyLabels(t *testing.T) {
	m := model{
		path:       "/",
		isOverview: true,
		entries: []dirEntry{
			{Name: "Home", Path: "/tmp/home", Size: 80, IsDir: true},
			{Name: "iOS Backups", Path: "/tmp/backups", Size: 20, IsDir: true},
		},
		totalSize: 100,
	}

	view := m.View().Content
	for _, label := range []string{"Home", "iOS Backups"} {
		if !strings.Contains(view, label) {
			t.Fatalf("expected overview label %q, got:\n%s", label, view)
		}
	}
	for _, icon := range []string{"📁", "👀"} {
		if strings.Contains(view, icon) {
			t.Fatalf("overview should not render emoji icon %q, got:\n%s", icon, view)
		}
	}
}

func TestDirectoryViewKeepsLowPercentRowsAligned(t *testing.T) {
	m := model{
		path:      "/tmp/project",
		width:     120,
		height:    20,
		selected:  -1,
		totalSize: 100_000,
		entries: []dirEntry{
			{Name: "large", Path: "/tmp/project/large", Size: 47_000, IsDir: true},
			{Name: "tiny", Path: "/tmp/project/tiny", Size: 46, IsDir: true},
		},
	}

	stripColors := strings.NewReplacer(
		colorPurple, "",
		colorPurpleBold, "",
		colorGray, "",
		colorRed, "",
		colorYellow, "",
		colorGreen, "",
		colorBlue, "",
		colorCyan, "",
		colorReset, "",
		colorBold, "",
	)
	largeRow := stripColors.Replace(rowContaining(m.View().Content, "large"))
	tinyRow := stripColors.Replace(rowContaining(m.View().Content, "tiny"))
	if !strings.Contains(tinyRow, "< 0.1%") {
		t.Fatalf("expected tiny row to show < 0.1%%, got:\n%s", tinyRow)
	}
	if strings.Contains(m.View().Content, "░") {
		t.Fatalf("directory view should not render gray progress tracks:\n%s", m.View().Content)
	}

	largePrefix, _, largeHasDivider := strings.Cut(largeRow, "  |  ")
	tinyPrefix, _, tinyHasDivider := strings.Cut(tinyRow, "  |  ")
	if !largeHasDivider || !tinyHasDivider {
		t.Fatalf("missing percent divider\nlarge: %q\ntiny:  %q", largeRow, tinyRow)
	}
	largeDividerColumn := displayWidth(largePrefix)
	tinyDividerColumn := displayWidth(tinyPrefix)
	if largeDividerColumn != tinyDividerColumn {
		t.Fatalf("percent divider columns differ: large=%d tiny=%d\nlarge: %q\ntiny:  %q",
			largeDividerColumn, tinyDividerColumn, largeRow, tinyRow)
	}
	if largeWidth, tinyWidth := displayWidth(largeRow), displayWidth(tinyRow); largeWidth != tinyWidth {
		t.Fatalf("row widths differ: large=%d tiny=%d\nlarge: %q\ntiny:  %q",
			largeWidth, tinyWidth, largeRow, tinyRow)
	}
}

func TestCacheSaveLoadRoundTrip(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	target := filepath.Join(home, "cache-target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target dir: %v", err)
	}

	result := scanResult{
		Entries: []dirEntry{
			{Name: "alpha", Path: filepath.Join(target, "alpha"), Size: 10, IsDir: true},
		},
		LargeFiles: []fileEntry{
			{Name: "big.bin", Path: filepath.Join(target, "big.bin"), Size: 2048},
		},
		TotalSize: 42,
	}

	if err := saveCacheToDisk(target, result); err != nil {
		t.Fatalf("saveCacheToDisk: %v", err)
	}

	cache, err := loadCacheFromDisk(target)
	if err != nil {
		t.Fatalf("loadCacheFromDisk: %v", err)
	}
	if cache.TotalSize != result.TotalSize {
		t.Fatalf("total size mismatch: want %d, got %d", result.TotalSize, cache.TotalSize)
	}
	if len(cache.Entries) != len(result.Entries) {
		t.Fatalf("entry count mismatch: want %d, got %d", len(result.Entries), len(cache.Entries))
	}
	if len(cache.LargeFiles) != len(result.LargeFiles) {
		t.Fatalf("large file count mismatch: want %d, got %d", len(result.LargeFiles), len(cache.LargeFiles))
	}
}

func TestPruneAnalyzerCacheDirRemovesOnlyExpiredCacheFiles(t *testing.T) {
	cacheDir := t.TempDir()
	now := time.Now()
	oldTime := now.Add(-analyzerCacheTTL - time.Hour)
	freshTime := now.Add(-time.Hour)

	oldCache := filepath.Join(cacheDir, "old.cache")
	freshCache := filepath.Join(cacheDir, "fresh.cache")
	namedState := filepath.Join(cacheDir, overviewCacheFile)
	cacheDirEntry := filepath.Join(cacheDir, "directory.cache")
	symlinkTarget := filepath.Join(cacheDir, "target")
	symlinkCache := filepath.Join(cacheDir, "link.cache")

	for _, path := range []string{oldCache, freshCache, namedState, symlinkTarget} {
		if err := os.WriteFile(path, []byte("cache"), 0o644); err != nil {
			t.Fatalf("write %s: %v", path, err)
		}
	}
	if err := os.Mkdir(cacheDirEntry, 0o755); err != nil {
		t.Fatalf("mkdir cache dir entry: %v", err)
	}
	if err := os.Symlink(symlinkTarget, symlinkCache); err != nil {
		t.Fatalf("symlink cache entry: %v", err)
	}

	for _, path := range []string{oldCache, namedState, cacheDirEntry, symlinkCache} {
		if err := os.Chtimes(path, oldTime, oldTime); err != nil {
			t.Fatalf("chtimes %s: %v", path, err)
		}
	}
	if err := os.Chtimes(freshCache, freshTime, freshTime); err != nil {
		t.Fatalf("chtimes fresh cache: %v", err)
	}

	if err := pruneAnalyzerCacheDir(cacheDir, now); err != nil {
		t.Fatalf("pruneAnalyzerCacheDir: %v", err)
	}

	if _, err := os.Stat(oldCache); !os.IsNotExist(err) {
		t.Fatalf("expected expired cache file to be removed, stat err: %v", err)
	}
	for _, path := range []string{freshCache, namedState, cacheDirEntry, symlinkCache} {
		if _, err := os.Lstat(path); err != nil {
			t.Fatalf("expected %s to be preserved: %v", path, err)
		}
	}
}

func TestPruneAnalyzerCacheDirMissingDirectory(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "missing")
	if err := pruneAnalyzerCacheDir(missing, time.Now()); err != nil {
		t.Fatalf("expected missing cache dir to be ignored, got: %v", err)
	}
}

func TestPruneAnalyzerCacheDirIgnoresRemoveFailures(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can remove files from read-only directories")
	}

	cacheDir := t.TempDir()
	oldCache := filepath.Join(cacheDir, "old.cache")
	if err := os.WriteFile(oldCache, []byte("cache"), 0o644); err != nil {
		t.Fatalf("write old cache: %v", err)
	}
	oldTime := time.Now().Add(-analyzerCacheTTL - time.Hour)
	if err := os.Chtimes(oldCache, oldTime, oldTime); err != nil {
		t.Fatalf("chtimes old cache: %v", err)
	}

	if err := os.Chmod(cacheDir, 0o555); err != nil {
		t.Fatalf("chmod cache dir read-only: %v", err)
	}
	defer func() {
		_ = os.Chmod(cacheDir, 0o755)
	}()

	if err := pruneAnalyzerCacheDir(cacheDir, time.Now()); err != nil {
		t.Fatalf("expected remove failure to be ignored, got: %v", err)
	}
	if _, err := os.Stat(oldCache); err != nil {
		t.Fatalf("expected failed removal to leave cache file in place: %v", err)
	}
}

// writeAgedCacheFiles lays down n fresh cache files, oldest first, one minute
// apart so eviction order is unambiguous.
func writeAgedCacheFiles(t *testing.T, cacheDir string, n int, payload int) []string {
	t.Helper()
	base := time.Now().Add(-time.Duration(n) * time.Minute)
	names := make([]string, 0, n)
	for i := range n {
		name := filepath.Join(cacheDir, fmt.Sprintf("entry-%03d.cache", i))
		if err := os.WriteFile(name, []byte(strings.Repeat("x", payload)), 0o644); err != nil {
			t.Fatalf("write %s: %v", name, err)
		}
		stamp := base.Add(time.Duration(i) * time.Minute)
		if err := os.Chtimes(name, stamp, stamp); err != nil {
			t.Fatalf("chtimes %s: %v", name, err)
		}
		names = append(names, name)
	}
	return names
}

// A TTL alone cannot bound a store whose entries are all refreshed inside it;
// the count cap is what keeps the newest N and drops the rest, oldest first.
func TestPruneAnalyzerCacheDirEnforcesEntryCap(t *testing.T) {
	cacheDir := t.TempDir()
	names := writeAgedCacheFiles(t, cacheDir, 10, 16)

	if err := pruneAnalyzerCacheDirWithLimits(cacheDir, time.Now(), 4, 0); err != nil {
		t.Fatalf("pruneAnalyzerCacheDirWithLimits: %v", err)
	}

	for i, name := range names {
		_, err := os.Stat(name)
		if i < 6 && !os.IsNotExist(err) {
			t.Fatalf("expected oldest entry %s to be evicted, stat err: %v", name, err)
		}
		if i >= 6 && err != nil {
			t.Fatalf("expected newest entry %s to be retained: %v", name, err)
		}
	}
}

func TestPruneAnalyzerCacheDirEnforcesByteCap(t *testing.T) {
	cacheDir := t.TempDir()
	names := writeAgedCacheFiles(t, cacheDir, 10, 100)

	// The count cap is set out of the way so only the byte cap can evict:
	// room for exactly three of the 100-byte entries.
	if err := pruneAnalyzerCacheDirWithLimits(cacheDir, time.Now(), len(names), 300); err != nil {
		t.Fatalf("pruneAnalyzerCacheDirWithLimits: %v", err)
	}

	for i, name := range names {
		_, err := os.Stat(name)
		if i < 7 && !os.IsNotExist(err) {
			t.Fatalf("expected oldest entry %s to be evicted, stat err: %v", name, err)
		}
		if i >= 7 && err != nil {
			t.Fatalf("expected newest entry %s to be retained: %v", name, err)
		}
	}
}

// The legacy flat store shares `~/.cache/mole` with shell-side state, so the
// sweep is scoped to the two names the analyzer ever wrote there.
func TestSweepLegacyAnalyzerCacheRemovesOnlyAnalyzerFiles(t *testing.T) {
	root := t.TempDir()

	legacyEntry := filepath.Join(root, "deadbeef.cache")
	legacyOverview := filepath.Join(root, overviewCacheFile)
	shellState := filepath.Join(root, "installed_apps_cache")
	permissionFlag := filepath.Join(root, "permissions_granted")
	for _, path := range []string{legacyEntry, legacyOverview, shellState, permissionFlag} {
		if err := os.WriteFile(path, []byte("state"), 0o644); err != nil {
			t.Fatalf("write %s: %v", path, err)
		}
	}
	analyzerDir := filepath.Join(root, analyzerCacheDirName)
	if err := os.Mkdir(analyzerDir, 0o755); err != nil {
		t.Fatalf("mkdir analyzer dir: %v", err)
	}
	currentEntry := filepath.Join(analyzerDir, "deadbeef.cache")
	if err := os.WriteFile(currentEntry, []byte("current"), 0o644); err != nil {
		t.Fatalf("write current entry: %v", err)
	}

	if err := sweepLegacyAnalyzerCache(root); err != nil {
		t.Fatalf("sweepLegacyAnalyzerCache: %v", err)
	}

	for _, path := range []string{legacyEntry, legacyOverview} {
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatalf("expected legacy file %s to be swept, stat err: %v", path, err)
		}
	}
	for _, path := range []string{shellState, permissionFlag, currentEntry, analyzerDir} {
		if _, err := os.Lstat(path); err != nil {
			t.Fatalf("expected %s to be preserved: %v", path, err)
		}
	}
}

func TestSweepLegacyAnalyzerCacheMissingRoot(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "missing")
	if err := sweepLegacyAnalyzerCache(missing); err != nil {
		t.Fatalf("expected missing root to be ignored, got: %v", err)
	}
}

// Rejecting an expired entry without deleting it leaves the file on disk for a
// whole TTL, waiting on a prune pass that may never reach it.
func TestLoadCacheFromDiskRemovesExpiredEntry(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	target := filepath.Join(home, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}
	if err := saveCacheToDisk(target, scanResult{TotalSize: 1024, TotalFiles: 4}); err != nil {
		t.Fatalf("saveCacheToDisk: %v", err)
	}
	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatalf("getCachePath: %v", err)
	}

	expired := time.Now().Add(-analyzerCacheTTL - time.Hour)
	if err := os.Chtimes(cachePath, expired, expired); err != nil {
		t.Fatalf("chtimes cache: %v", err)
	}
	// ScanTime lives inside the payload, so age it there too.
	entry, err := loadRawCacheFromDisk(target)
	if err != nil {
		t.Fatalf("loadRawCacheFromDisk: %v", err)
	}
	entry.ScanTime = expired
	file, err := os.Create(cachePath)
	if err != nil {
		t.Fatalf("rewrite cache: %v", err)
	}
	if err := gob.NewEncoder(file).Encode(*entry); err != nil {
		file.Close() //nolint:errcheck
		t.Fatalf("encode cache: %v", err)
	}
	file.Close() //nolint:errcheck

	if _, err := loadCacheFromDisk(target); err == nil {
		t.Fatalf("expected expired cache to be rejected")
	}
	if _, err := os.Stat(cachePath); !os.IsNotExist(err) {
		t.Fatalf("expected expired cache file to be deleted, stat err: %v", err)
	}
}

func TestLoadCacheFromDiskRemovesEntryForMissingDirectory(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	target := filepath.Join(home, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}
	if err := saveCacheToDisk(target, scanResult{TotalSize: 1024, TotalFiles: 4}); err != nil {
		t.Fatalf("saveCacheToDisk: %v", err)
	}
	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatalf("getCachePath: %v", err)
	}
	if err := os.RemoveAll(target); err != nil {
		t.Fatalf("remove target: %v", err)
	}

	if _, err := loadCacheFromDisk(target); err == nil {
		t.Fatalf("expected missing directory to fail the load")
	}
	if _, err := os.Stat(cachePath); !os.IsNotExist(err) {
		t.Fatalf("expected orphaned cache file to be deleted, stat err: %v", err)
	}
}

func TestLoadRawCacheFromDiskRemovesUndecodableEntry(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	target := filepath.Join(home, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}
	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatalf("getCachePath: %v", err)
	}
	if err := os.WriteFile(cachePath, []byte("not gob"), 0o644); err != nil {
		t.Fatalf("write corrupt cache: %v", err)
	}

	if _, err := loadRawCacheFromDisk(target); err == nil {
		t.Fatalf("expected corrupt cache to fail decoding")
	}
	if _, err := os.Stat(cachePath); !os.IsNotExist(err) {
		t.Fatalf("expected corrupt cache file to be deleted, stat err: %v", err)
	}
}

// getCacheDir memoizes MkdirAll, so it has to notice when HOME moves or every
// test after the first would write into the first one's temp directory.
func TestGetCacheDirFollowsHomeChanges(t *testing.T) {
	firstHome := t.TempDir()
	t.Setenv("HOME", firstHome)
	first, err := getCacheDir()
	if err != nil {
		t.Fatalf("getCacheDir(first): %v", err)
	}
	if !strings.HasPrefix(first, firstHome) {
		t.Fatalf("cache dir %q not under HOME %q", first, firstHome)
	}

	secondHome := t.TempDir()
	t.Setenv("HOME", secondHome)
	second, err := getCacheDir()
	if err != nil {
		t.Fatalf("getCacheDir(second): %v", err)
	}
	if !strings.HasPrefix(second, secondHome) {
		t.Fatalf("cache dir %q not under new HOME %q", second, secondHome)
	}
	if first == second {
		t.Fatalf("expected cache dir to change with HOME, got %q twice", first)
	}
	if _, err := os.Stat(second); err != nil {
		t.Fatalf("expected new cache dir to be created: %v", err)
	}
}

// Every save rewrites the whole overview store, so re-measuring a directory to
// the size already on record must not touch the disk at all.
func TestStoreOverviewSizeSkipsWriteWhenValueUnchanged(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()

	const target = "/Users/someone/project"
	if err := storeOverviewSize(target, 4096); err != nil {
		t.Fatalf("storeOverviewSize: %v", err)
	}
	storePath, err := getOverviewSizeStorePath()
	if err != nil {
		t.Fatalf("getOverviewSizeStorePath: %v", err)
	}
	before, err := os.Stat(storePath)
	if err != nil {
		t.Fatal(err)
	}
	if err := storeOverviewSize(target, 4096); err != nil {
		t.Fatalf("storeOverviewSize(repeat): %v", err)
	}
	after, err := os.Stat(storePath)
	if err != nil || !os.SameFile(before, after) {
		t.Fatalf("unchanged save replaced the stored snapshot, stat err: %v", err)
	}

	if err := storeOverviewSize(target, 8192); err != nil {
		t.Fatalf("storeOverviewSize(changed): %v", err)
	}
	if _, err := os.Stat(storePath); err != nil {
		t.Fatalf("expected a changed size to be persisted: %v", err)
	}
}

func TestEnsureOverviewSnapshotCacheDropsExpiredAndLegacyEntries(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()

	storePath, err := getOverviewSizeStorePath()
	if err != nil {
		t.Fatalf("getOverviewSizeStorePath: %v", err)
	}
	seeded := map[string]overviewSizeSnapshot{
		"/fresh":   {Size: 1 << 20, Updated: time.Now().Add(-time.Hour), SchemaVersion: cacheSchemaVersion},
		"/expired": {Size: 1 << 20, Updated: time.Now().Add(-overviewCacheTTL - time.Hour), SchemaVersion: cacheSchemaVersion},
		"/empty":   {Size: 0, Updated: time.Now(), SchemaVersion: cacheSchemaVersion},
		"/legacy":  {Size: 1 << 20, Updated: time.Now()},
	}
	data, err := json.Marshal(seeded)
	if err != nil {
		t.Fatalf("marshal seed: %v", err)
	}
	if err := os.WriteFile(storePath, data, 0o644); err != nil {
		t.Fatalf("write seed: %v", err)
	}

	if _, err := loadStoredOverviewSize("/fresh"); err != nil {
		t.Fatalf("expected fresh snapshot to load: %v", err)
	}

	overviewSnapshotMu.Lock()
	_, hasExpired := overviewSnapshotCache["/expired"]
	_, hasEmpty := overviewSnapshotCache["/empty"]
	_, hasLegacy := overviewSnapshotCache["/legacy"]
	_, hasFresh := overviewSnapshotCache["/fresh"]
	overviewSnapshotMu.Unlock()

	if hasExpired || hasEmpty || hasLegacy {
		t.Fatalf("expected expired, empty, and legacy snapshots to be dropped on load")
	}
	if !hasFresh {
		t.Fatalf("expected fresh snapshot to survive load")
	}
}

func TestEvictOverviewSnapshotsKeepsNewest(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()

	base := time.Now().Add(-time.Duration(overviewCacheMaxEntries+1) * time.Minute)
	overviewSnapshotMu.Lock()
	overviewSnapshotCache = make(map[string]overviewSizeSnapshot, overviewCacheMaxEntries+1)
	for i := range overviewCacheMaxEntries + 1 {
		overviewSnapshotCache[fmt.Sprintf("/dir-%04d", i)] = overviewSizeSnapshot{
			Size:          int64(i + 1),
			Updated:       base.Add(time.Duration(i) * time.Minute),
			SchemaVersion: cacheSchemaVersion,
		}
	}
	evictOverviewSnapshotsLocked()
	remaining := len(overviewSnapshotCache)
	_, oldestKept := overviewSnapshotCache["/dir-0000"]
	_, newestKept := overviewSnapshotCache[fmt.Sprintf("/dir-%04d", overviewCacheMaxEntries)]
	overviewSnapshotMu.Unlock()

	if remaining != overviewCacheKeepEntries {
		t.Fatalf("expected %d snapshots after eviction, got %d", overviewCacheKeepEntries, remaining)
	}
	if oldestKept {
		t.Fatalf("expected the oldest snapshot to be evicted")
	}
	if !newestKept {
		t.Fatalf("expected the newest snapshot to be kept")
	}
}

// Dropping snapshots one child at a time rewrote the whole overview store per
// child; the tree invalidation has to land as a single save.
func TestInvalidateCacheTreeDropsChildSnapshotsInOneSave(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()

	parent := filepath.Join(home, "parent")
	childA := filepath.Join(parent, "a")
	childB := filepath.Join(parent, "b")
	for _, dir := range []string{childA, childB} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}
	for _, dir := range []string{parent, childA, childB} {
		if err := storeOverviewSize(dir, 1<<20); err != nil {
			t.Fatalf("storeOverviewSize(%s): %v", dir, err)
		}
		if err := saveCacheToDisk(dir, scanResult{TotalSize: 1 << 20, TotalFiles: 3}); err != nil {
			t.Fatalf("saveCacheToDisk(%s): %v", dir, err)
		}
	}

	unrelated := filepath.Join(home, "unrelated")
	if err := storeOverviewSize(unrelated, 2048); err != nil {
		t.Fatal(err)
	}
	storePath, err := getOverviewSizeStorePath()
	if err != nil {
		t.Fatalf("getOverviewSizeStorePath: %v", err)
	}
	before, err := os.Stat(storePath)
	if err != nil {
		t.Fatal(err)
	}
	invalidateCacheTree(parent)
	after, err := os.Stat(storePath)
	if err != nil || os.SameFile(before, after) {
		t.Fatalf("the invalidation did not replace the store: %v", err)
	}
	invalidateCacheTree(parent)
	repeated, err := os.Stat(storePath)
	if err != nil || !os.SameFile(after, repeated) {
		t.Fatalf("repeating the invalidation rewrote the store: %v", err)
	}

	data, err := os.ReadFile(storePath)
	if err != nil {
		t.Fatalf("expected the invalidation to persist once: %v", err)
	}
	var persisted map[string]overviewSizeSnapshot
	if err := json.Unmarshal(data, &persisted); err != nil {
		t.Fatalf("unmarshal store: %v", err)
	}
	if persisted[unrelated].Size != 2048 {
		t.Fatalf("unrelated snapshot was dropped: %+v", persisted)
	}
	for _, dir := range []string{parent, childA, childB} {
		if _, ok := persisted[dir]; ok {
			t.Fatalf("expected %s snapshot to be dropped", dir)
		}
		cachePath, err := getCachePath(dir)
		if err != nil {
			t.Fatalf("getCachePath(%s): %v", dir, err)
		}
		if _, err := os.Stat(cachePath); !os.IsNotExist(err) {
			t.Fatalf("expected %s cache entry to be removed, stat err: %v", dir, err)
		}
	}
}

// Atomic saves stage through temp files, and prune is the only thing that ever
// looks in that directory: without this, a process killed mid-write leaks a
// temp file that nothing would ever collect.
func TestPruneAnalyzerCacheDirRemovesStaleTempFiles(t *testing.T) {
	cacheDir := t.TempDir()
	now := time.Now()

	staleTemp := filepath.Join(cacheDir, "entry-123.tmp")
	freshTemp := filepath.Join(cacheDir, "entry-456.tmp")
	liveCache := filepath.Join(cacheDir, "live.cache")
	for _, path := range []string{staleTemp, freshTemp, liveCache} {
		if err := os.WriteFile(path, []byte("payload"), 0o644); err != nil {
			t.Fatalf("write %s: %v", path, err)
		}
	}
	old := now.Add(-staleTempFileTTL - time.Minute)
	if err := os.Chtimes(staleTemp, old, old); err != nil {
		t.Fatalf("chtimes stale temp: %v", err)
	}

	if err := pruneAnalyzerCacheDir(cacheDir, now); err != nil {
		t.Fatalf("pruneAnalyzerCacheDir: %v", err)
	}

	if _, err := os.Stat(staleTemp); !os.IsNotExist(err) {
		t.Fatalf("expected stale temp file to be removed, stat err: %v", err)
	}
	for _, path := range []string{freshTemp, liveCache} {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("expected %s to be preserved: %v", path, err)
		}
	}
}

func TestSaveCacheToDiskLeavesNoTempFiles(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	target := filepath.Join(home, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}
	if err := saveCacheToDisk(target, scanResult{TotalSize: 2048, TotalFiles: 8}); err != nil {
		t.Fatalf("saveCacheToDisk: %v", err)
	}

	cacheDir, err := getCacheDir()
	if err != nil {
		t.Fatalf("getCacheDir: %v", err)
	}
	entries, err := os.ReadDir(cacheDir)
	if err != nil {
		t.Fatalf("read cache dir: %v", err)
	}
	for _, entry := range entries {
		if strings.HasSuffix(entry.Name(), ".tmp") {
			t.Fatalf("expected no temp file left behind, found %s", entry.Name())
		}
	}
	if _, err := loadCacheFromDisk(target); err != nil {
		t.Fatalf("expected the entry to be readable after an atomic save: %v", err)
	}
}

func TestPeekCacheTotalFilesRejectsSchemaMismatch(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	target := filepath.Join(home, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}
	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatalf("getCachePath: %v", err)
	}
	file, err := os.Create(cachePath)
	if err != nil {
		t.Fatalf("create cache: %v", err)
	}
	stale := cacheEntry{TotalFiles: 42, SchemaVersion: cacheSchemaVersion + 1, ScanTime: time.Now()}
	if err := gob.NewEncoder(file).Encode(stale); err != nil {
		file.Close() //nolint:errcheck
		t.Fatalf("encode stale entry: %v", err)
	}
	file.Close() //nolint:errcheck

	if _, err := peekCacheTotalFiles(target); err == nil {
		t.Fatalf("expected a schema mismatch to be rejected")
	}
	if _, err := os.Stat(cachePath); !os.IsNotExist(err) {
		t.Fatalf("expected the stale entry to be deleted, stat err: %v", err)
	}
}

// The analyzer store must not sit in the directory the shell side uses for its
// own state: the legacy sweep and the entry caps both assume they own it.
func TestGetCacheDirIsAnalyzerScoped(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root, err := getMoleCacheRoot()
	if err != nil {
		t.Fatalf("getMoleCacheRoot: %v", err)
	}
	cacheDir, err := getCacheDir()
	if err != nil {
		t.Fatalf("getCacheDir: %v", err)
	}
	if want := filepath.Join(root, analyzerCacheDirName); cacheDir != want {
		t.Fatalf("cache dir = %q, want %q", cacheDir, want)
	}
	if _, err := os.Stat(cacheDir); err != nil {
		t.Fatalf("expected cache dir to be created: %v", err)
	}
}

func TestScanPathConcurrentWarmsChildDirectoryCache(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}
	if err := os.WriteFile(filepath.Join(root, "root.txt"), []byte("root-data"), 0o644); err != nil {
		t.Fatalf("write root data: %v", err)
	}
	// Only subtrees expensive enough to rescan are persisted, so the child has
	// to clear subdirCacheMinFiles to be warmed at all.
	for i := range subdirCacheMinFiles {
		name := filepath.Join(child, fmt.Sprintf("data-%d.bin", i))
		if err := os.WriteFile(name, []byte(strings.Repeat("x", 64)), 0o644); err != nil {
			t.Fatalf("write child data: %v", err)
		}
	}

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")

	if _, err := scanPathConcurrent(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current); err != nil {
		t.Fatalf("scanPathConcurrent(root): %v", err)
	}

	cached, err := loadCacheFromDisk(child)
	if err != nil {
		t.Fatalf("expected warmed child cache, got error: %v", err)
	}
	if cached.TotalSize <= 0 {
		t.Fatalf("expected positive cached child size, got %d", cached.TotalSize)
	}
	if len(cached.Entries) == 0 {
		t.Fatalf("expected cached child entries to be populated")
	}
	if cached.TotalFiles != subdirCacheMinFiles {
		t.Fatalf("expected warmed child cache to track local file count %d, got %d", subdirCacheMinFiles, cached.TotalFiles)
	}
	if !cached.NeedsRefresh {
		t.Fatalf("expected warmed child cache to be marked for refresh")
	}
}

// A cache file costs a 4KB block plus an inode to memoize what one readdir
// returns, so cheap subtrees must not get one. Unbounded admission is what grew
// ~/.cache/mole to 1.88M files / 7.82GB on a user's Mac.
func TestScanPathConcurrentSkipsCacheForCheapSubdir(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}
	if err := os.WriteFile(filepath.Join(root, "root.txt"), []byte("root-data"), 0o644); err != nil {
		t.Fatalf("write root data: %v", err)
	}
	if err := os.WriteFile(filepath.Join(child, "data.bin"), []byte(strings.Repeat("x", 4096)), 0o644); err != nil {
		t.Fatalf("write child data: %v", err)
	}

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")

	result, err := scanPathConcurrent(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current)
	if err != nil {
		t.Fatalf("scanPathConcurrent(root): %v", err)
	}

	childPath, err := getCachePath(child)
	if err != nil {
		t.Fatalf("getCachePath: %v", err)
	}
	if _, err := os.Stat(childPath); !os.IsNotExist(err) {
		t.Fatalf("expected cheap subtree to be left uncached, stat err: %v", err)
	}

	// The size still has to be reported; only the persistence is skipped.
	found := false
	for _, entry := range result.Entries {
		if entry.Path == child {
			found = true
			if entry.Size <= 0 {
				t.Fatalf("expected uncached child to still report a size, got %d", entry.Size)
			}
		}
	}
	if !found {
		t.Fatalf("expected child entry in scan result")
	}
}

func TestAnalyzeIncludesParallelsVMStorageButKeepsOtherVirtualizationSkips(t *testing.T) {
	root := t.TempDir()
	parallels := filepath.Join(root, "Parallels")
	orbStack := filepath.Join(root, "OrbStack")
	for _, dir := range []string{parallels, orbStack} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("create %s: %v", dir, err)
		}
		if err := os.WriteFile(filepath.Join(dir, "disk.img"), []byte(strings.Repeat("x", 4096)), 0o644); err != nil {
			t.Fatalf("write data in %s: %v", dir, err)
		}
	}

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")
	result, err := scanPathConcurrentWithOptions(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current, false, 0)
	if err != nil {
		t.Fatalf("scan root: %v", err)
	}

	foundParallels := false
	for _, entry := range result.Entries {
		switch entry.Path {
		case parallels:
			foundParallels = true
			if entry.Size <= 0 {
				t.Fatalf("expected Parallels to contribute a positive size, got %d", entry.Size)
			}
		case orbStack:
			t.Fatalf("expected existing OrbStack skip to remain in place")
		}
	}
	if !foundParallels {
		t.Fatalf("expected Parallels VM storage in scan entries")
	}
}

func TestLiveScanIncludesParallelsVMStorageButKeepsOtherVirtualizationSkips(t *testing.T) {
	root := t.TempDir()
	parallels := filepath.Join(root, "Parallels")
	orbStack := filepath.Join(root, "OrbStack")
	for _, dir := range []string{parallels, orbStack} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("create %s: %v", dir, err)
		}
	}

	initial, targets, err := readLiveScanInitialEntries(root, nil)
	entries := initial.Entries
	if err != nil {
		t.Fatalf("read live scan entries: %v", err)
	}

	foundParallelsEntry := false
	for _, entry := range entries {
		switch entry.Path {
		case parallels:
			foundParallelsEntry = true
		case orbStack:
			t.Fatalf("expected existing OrbStack skip to remain in live entries")
		}
	}
	foundParallelsTarget := false
	for _, target := range targets {
		switch target.path {
		case parallels:
			foundParallelsTarget = true
		case orbStack:
			t.Fatalf("expected existing OrbStack skip to remain in live targets")
		}
	}
	if !foundParallelsEntry || !foundParallelsTarget {
		t.Fatalf("expected Parallels in both live entries and targets, entry=%v target=%v", foundParallelsEntry, foundParallelsTarget)
	}
}

func TestShouldPersistSubdirCacheThresholds(t *testing.T) {
	cases := []struct {
		name   string
		result scanResult
		want   bool
	}{
		{"tiny subtree", scanResult{TotalFiles: 1, TotalSize: 4096}, false},
		{"just below file threshold", scanResult{TotalFiles: subdirCacheMinFiles - 1, TotalSize: 1024}, false},
		{"file threshold", scanResult{TotalFiles: subdirCacheMinFiles, TotalSize: 1024}, true},
		{"size threshold", scanResult{TotalFiles: 1, TotalSize: subdirCacheMinSize}, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := shouldPersistSubdirCache(tc.result); got != tc.want {
				t.Fatalf("shouldPersistSubdirCache(%+v) = %v, want %v", tc.result, got, tc.want)
			}
		})
	}
}

func TestScanPathConcurrentUsesChildCacheLargeFiles(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}

	largeFile := filepath.Join(child, "large.bin")
	if err := os.WriteFile(largeFile, []byte(strings.Repeat("x", 2<<20)), 0o644); err != nil {
		t.Fatalf("write large file: %v", err)
	}

	var childFiles, childDirs, childBytes int64
	childCurrent := &atomic.Value{}
	childCurrent.Store("")
	childResult, err := scanPathConcurrent(context.Background(), child, &childFiles, &childDirs, &childBytes, childCurrent)
	if err != nil {
		t.Fatalf("scanPathConcurrent(child): %v", err)
	}
	if err := saveCacheToDisk(child, childResult); err != nil {
		t.Fatalf("saveCacheToDisk(child): %v", err)
	}

	if err := os.Chmod(child, 0o000); err != nil {
		t.Fatalf("chmod child unreadable: %v", err)
	}
	defer func() {
		_ = os.Chmod(child, 0o755)
	}()

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")

	result, err := scanPathConcurrent(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current)
	if err != nil {
		t.Fatalf("scanPathConcurrent(root): %v", err)
	}

	foundChild := false
	for _, entry := range result.Entries {
		if entry.Path == child {
			foundChild = true
			if entry.Size != childResult.TotalSize {
				t.Fatalf("cached child size mismatch: want %d, got %d", childResult.TotalSize, entry.Size)
			}
			break
		}
	}
	if !foundChild {
		t.Fatalf("expected cached child directory in root entries")
	}

	foundLargeFile := false
	for _, file := range result.LargeFiles {
		if file.Path == largeFile {
			foundLargeFile = true
			break
		}
	}
	if !foundLargeFile {
		t.Fatalf("expected root large files to include cached child large file")
	}
}

func TestScanPathConcurrentWarmsChildCachesWithoutRecursiveSpotlight(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	childOne := filepath.Join(root, "child-one")
	childTwo := filepath.Join(root, "child-two")
	for _, dir := range []string{childOne, childTwo} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("create dir %s: %v", dir, err)
		}
		if err := os.WriteFile(filepath.Join(dir, "data.bin"), []byte(strings.Repeat("x", 4096)), 0o644); err != nil {
			t.Fatalf("write data in %s: %v", dir, err)
		}
	}

	originalRunner := spotlightQueryRunner
	spotlightRoots := []string{}
	spotlightQueryRunner = func(_ context.Context, queryRoot, _ string) ([]byte, error) {
		spotlightRoots = append(spotlightRoots, queryRoot)
		return nil, nil
	}
	t.Cleanup(func() {
		spotlightQueryRunner = originalRunner
	})

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")

	if _, err := scanPathConcurrent(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current); err != nil {
		t.Fatalf("scanPathConcurrent(root): %v", err)
	}

	if len(spotlightRoots) != 1 || spotlightRoots[0] != root {
		t.Fatalf("expected only root spotlight invocation, got %q", spotlightRoots)
	}
}

func TestScanPathConcurrentSkipsSpotlightWhenLargeFilesFull(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	if err := os.MkdirAll(root, 0o755); err != nil {
		t.Fatalf("mkdir root: %v", err)
	}
	payload := make([]byte, largeFileWarmupMinSize)
	for i := range maxLargeFiles + 1 {
		payload[0] = byte(i + 1)
		p := filepath.Join(root, fmt.Sprintf("large-%02d.bin", i))
		if err := os.WriteFile(p, payload, 0o644); err != nil {
			t.Fatalf("write %s: %v", p, err)
		}
	}

	originalRunner := spotlightQueryRunner
	var spotlightCalls atomic.Int32
	spotlightQueryRunner = func(_ context.Context, _, _ string) ([]byte, error) {
		spotlightCalls.Add(1)
		return nil, nil
	}
	t.Cleanup(func() {
		spotlightQueryRunner = originalRunner
	})

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")

	res, err := scanPathConcurrent(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current)
	if err != nil {
		t.Fatalf("scanPathConcurrent: %v", err)
	}
	if len(res.LargeFiles) != maxLargeFiles {
		t.Fatalf("large files len = %d, want %d", len(res.LargeFiles), maxLargeFiles)
	}
	if got := spotlightCalls.Load(); got != 0 {
		t.Fatalf("spotlightQueryRunner called %d times when large files already full, want 0", got)
	}
}

func TestSpotlightConsumerStopsWhenScanIsCanceled(t *testing.T) {
	root := t.TempDir()
	file := filepath.Join(root, "large.bin")
	if err := os.WriteFile(file, []byte("large"), 0o644); err != nil {
		t.Fatalf("write spotlight result: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	originalRunner := spotlightQueryRunner
	spotlightQueryRunner = func(_ context.Context, _, _ string) ([]byte, error) {
		cancel()
		return []byte(strings.Repeat(file+"\x00", 10_000)), nil
	}
	t.Cleanup(func() {
		spotlightQueryRunner = originalRunner
	})

	files, err := findLargeFilesWithSpotlight(ctx, root, 1, nil)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected canceled Spotlight consumer, got %v", err)
	}
	if len(files) != 0 {
		t.Fatalf("canceled Spotlight consumer returned %d files", len(files))
	}
}

// Every mdfind result must survive parsing, including the last one.
func TestSpotlightKeepsEveryOutputLine(t *testing.T) {
	root := t.TempDir()
	if isInFoldedDir(root) {
		// Spotlight drops candidates under folded names such as "tmp", so
		// nothing could be returned when TMPDIR sits below one.
		t.Skipf("temp dir %s is below a folded directory", root)
	}
	var paths []string
	for _, name := range []string{"a.bin", "b.bin", "c.bin"} {
		path := filepath.Join(root, name)
		if err := os.WriteFile(path, []byte(strings.Repeat("x", 4096)), 0o644); err != nil {
			t.Fatalf("write %s: %v", path, err)
		}
		paths = append(paths, path)
	}

	originalRunner := spotlightQueryRunner
	spotlightQueryRunner = func(_ context.Context, _, _ string) ([]byte, error) {
		return []byte(strings.Join(paths, "\x00") + "\x00"), nil
	}
	t.Cleanup(func() {
		spotlightQueryRunner = originalRunner
	})

	files, err := findLargeFilesWithSpotlight(context.Background(), root, 1, nil)
	if err != nil {
		t.Fatalf("findLargeFilesWithSpotlight returned error: %v", err)
	}
	got := make(map[string]bool, len(files))
	for _, file := range files {
		got[file.Path] = true
	}
	for _, path := range paths {
		if !got[path] {
			t.Fatalf("Spotlight result is missing %s; got %+v", path, files)
		}
	}
}

func TestScanCmdTreatsWarmedCacheAsStale(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)

	target := filepath.Join(home, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}

	result := scanResult{
		Entries:    []dirEntry{{Name: "child", Path: filepath.Join(target, "child"), Size: 1, IsDir: true}},
		LargeFiles: []fileEntry{{Name: "big.bin", Path: filepath.Join(target, "big.bin"), Size: 2 << 20}},
		TotalSize:  42,
		TotalFiles: 1,
	}
	ctx := context.Background()
	if err := saveCacheToDiskWithOptions(newScanPublication(ctx, nil), target, result, true); err != nil {
		t.Fatalf("saveCacheToDiskWithOptions: %v", err)
	}

	m := newModel(target, false)
	msg := m.scanCmd(target)()
	scanMsg, ok := msg.(scanResultMsg)
	if !ok {
		t.Fatalf("expected scanResultMsg, got %T", msg)
	}
	if !scanMsg.stale {
		t.Fatalf("expected warmed cache to trigger stale refresh path")
	}
	if scanMsg.result.TotalFiles != result.TotalFiles {
		t.Fatalf("expected cached result to survive stale load, got %d", scanMsg.result.TotalFiles)
	}
}

func TestCanceledCacheSaveDoesNotPublish(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	target := filepath.Join(home, "target")
	if err := os.Mkdir(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}

	ctx, cancelContext := context.WithCancel(context.Background())
	publication := newScanPublication(ctx, cancelContext)
	publication.cancel()
	err := saveCacheToDiskWithOptions(publication, target, scanResult{TotalSize: 42, TotalFiles: 1}, true)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected canceled cache save, got %v", err)
	}

	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatalf("resolve cache path: %v", err)
	}
	if _, err := os.Stat(cachePath); !os.IsNotExist(err) {
		t.Fatalf("canceled cache save published %s", cachePath)
	}
}

func TestCanceledCacheMutationsDoNotPublish(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	target := filepath.Join(home, "target")
	if err := os.Mkdir(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}
	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatalf("resolve cache path: %v", err)
	}

	ctx, cancelContext := context.WithCancel(context.Background())
	publication := newScanPublication(ctx, cancelContext)
	publication.mu.Lock()
	saveDone := make(chan error, 1)
	go func() {
		saveDone <- saveCacheToDiskWithOptions(publication, target, scanResult{TotalSize: 42, TotalFiles: 1}, true)
	}()
	waitForTestCondition(t, "cache save to reach its temporary file", func() bool {
		matches, globErr := filepath.Glob(filepath.Join(filepath.Dir(cachePath), "entry-*.tmp"))
		return globErr == nil && len(matches) > 0
	})
	cancelDone := make(chan struct{})
	go func() {
		publication.cancel()
		close(cancelDone)
	}()
	waitForTestCondition(t, "cache-save cancellation to start", publication.canceling.Load)
	publication.mu.Unlock()

	if err := <-saveDone; !errors.Is(err, context.Canceled) {
		t.Fatalf("expected cache save to lose publication order, got %v", err)
	}
	<-cancelDone
	if _, err := os.Stat(cachePath); !os.IsNotExist(err) {
		t.Fatalf("canceled cache save published %s", cachePath)
	}

	if err := saveCacheToDisk(target, scanResult{TotalSize: 84, TotalFiles: 2}); err != nil {
		t.Fatalf("seed cache entry: %v", err)
	}
	removeCtx, removeCancel := context.WithCancel(context.Background())
	removePublication := newScanPublication(removeCtx, removeCancel)
	removePublication.mu.Lock()
	removeDone := make(chan error, 1)
	go func() {
		removeDone <- removeCacheEntryForScan(removePublication, target)
	}()
	removeCancelDone := make(chan struct{})
	go func() {
		removePublication.cancel()
		close(removeCancelDone)
	}()
	waitForTestCondition(t, "cache-removal cancellation to start", removePublication.canceling.Load)
	removePublication.mu.Unlock()

	if err := <-removeDone; !errors.Is(err, context.Canceled) {
		t.Fatalf("expected cache removal to lose publication order, got %v", err)
	}
	<-removeCancelDone
	if _, err := os.Stat(cachePath); err != nil {
		t.Fatalf("canceled cache removal changed published state: %v", err)
	}
}

func TestLiveScanSortDefaultsToFreezeOnMove(t *testing.T) {
	// The former MOLE_ANALYZE_LIVE_SORT override is gone; the s key is the
	// only way to switch, so the environment must not change the default.
	t.Setenv("MOLE_ANALYZE_LIVE_SORT", "continuous")

	m := newModel(t.TempDir(), false)
	if m.liveSortMode != liveSortFreezeOnMove {
		t.Fatalf("expected freeze-on-move sort mode, got %v", m.liveSortMode)
	}
	if next := nextLiveSortMode(m.liveSortMode); next != liveSortContinuous {
		t.Fatalf("expected the s toggle to reach continuous, got %v", next)
	}
}

func TestLiveScanInitialListingShowsImmediateChildren(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}
	filePath := filepath.Join(root, "root.txt")
	if err := os.WriteFile(filePath, []byte("root-data"), 0o644); err != nil {
		t.Fatalf("write root file: %v", err)
	}

	m := newModel(root, false)
	msg := m.scanFreshCmd(root)()
	start, ok := msg.(liveScanStartMsg)
	if !ok {
		t.Fatalf("expected liveScanStartMsg, got %T", msg)
	}
	defer cancelAndDrainLiveScan(start)

	foundFile := false
	foundDir := false
	for _, entry := range start.entries {
		switch entry.Path {
		case filePath:
			foundFile = true
			if entry.Size <= 0 {
				t.Fatalf("expected file size to be known immediately, got %d", entry.Size)
			}
		case child:
			foundDir = true
			if entry.Size != -1 {
				t.Fatalf("expected child directory to start pending, got %d", entry.Size)
			}
		}
	}
	if !foundFile || !foundDir {
		t.Fatalf("expected immediate file and directory entries, got %+v", start.entries)
	}
}

func TestLiveFoldedScanWaitsForDuPermit(t *testing.T) {
	for _, cancelWaiting := range []bool{false, true} {
		t.Run(fmt.Sprintf("cancel_waiting_%t", cancelWaiting), func(t *testing.T) {
			started := installBlockingFoldedDirProbe(t)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			limiter := newScanLimiter(1)
			limiter.duSem = make(chan struct{}, 1)
			limiter.duSem <- struct{}{}
			var files, dirs, bytes int64
			currentPath := &atomic.Value{}
			currentPath.Store("")
			target := t.TempDir()
			done := make(chan error, 1)
			go func() {
				_, err := scanLiveTarget(ctx, liveScanTarget{path: target, kind: liveScanTargetFoldedDirectory},
					make(chan fileEntry, 1), limiter, &files, &dirs, &bytes, currentPath,
					scanCacheBypass, newScanPublication(ctx, cancel))
				done <- err
			}()
			time.Sleep(100 * time.Millisecond)
			if _, err := os.Stat(started); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("folded-directory du started while its resource budget was full")
			}
			if !cancelWaiting {
				<-limiter.duSem
				waitForTestPath(t, started)
			}
			cancel()
			select {
			case err := <-done:
				if !errors.Is(err, context.Canceled) {
					t.Fatalf("expected canceled scan, got %v", err)
				}
			case <-time.After(liveScanCancellationBudget):
				t.Fatal("folded scan did not cancel while waiting for or using du")
			}
		})
	}
}

func TestLiveScanCancellationStopsFoldedDirectoryProbe(t *testing.T) {
	root := t.TempDir()
	target := filepath.Join(root, "folded")
	if err := os.Mkdir(target, 0o755); err != nil {
		t.Fatalf("create folded directory: %v", err)
	}

	started := installBlockingFoldedDirProbe(t)

	ctx, cancelContext := context.WithCancel(context.Background())
	publication := newScanPublication(ctx, cancelContext)
	defer publication.cancel()
	limiter := newScanLimiter(1)
	var filesScanned, dirsScanned, bytesScanned int64
	currentPath := &atomic.Value{}
	currentPath.Store("")

	done := make(chan error, 1)
	go func() {
		_, err := scanLiveTarget(
			ctx,
			liveScanTarget{name: "folded", path: target, kind: liveScanTargetFoldedDirectory},
			make(chan fileEntry, maxLargeFiles*2),
			limiter,
			&filesScanned,
			&dirsScanned,
			&bytesScanned,
			currentPath,
			scanCacheBypass,
			publication,
		)
		done <- err
	}()

	waitForTestPath(t, started)

	publication.cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("expected canceled scan, got %v", err)
		}
	case <-time.After(liveScanCancellationBudget):
		t.Fatal("folded-directory probe kept running after live scan cancellation")
	}
}

func TestLiveScanCancellationStopsNestedFoldedDirectoryProbe(t *testing.T) {
	root := t.TempDir()
	target := filepath.Join(root, "target")
	if err := os.MkdirAll(filepath.Join(target, ".git"), 0o755); err != nil {
		t.Fatalf("create nested folded directory: %v", err)
	}
	started := installBlockingFoldedDirProbe(t)

	ctx, cancelContext := context.WithCancel(context.Background())
	publication := newScanPublication(ctx, cancelContext)
	defer publication.cancel()
	limiter := newScanLimiter(1)
	var filesScanned, dirsScanned, bytesScanned int64
	currentPath := &atomic.Value{}
	currentPath.Store("")

	done := make(chan error, 1)
	go func() {
		_, err := scanLiveTarget(
			ctx,
			liveScanTarget{name: "target", path: target, kind: liveScanTargetDirectory},
			make(chan fileEntry, maxLargeFiles*2),
			limiter,
			&filesScanned,
			&dirsScanned,
			&bytesScanned,
			currentPath,
			scanCacheBypass,
			publication,
		)
		done <- err
	}()

	waitForTestPath(t, started)
	publication.cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("expected canceled scan, got %v", err)
		}
	case <-time.After(liveScanCancellationBudget):
		t.Fatal("nested folded-directory probe kept running after live scan cancellation")
	}
}

func TestLiveScanEventStreamRejectsCompletionAfterCancellation(t *testing.T) {
	ctx, cancelContext := context.WithCancel(context.Background())
	stream := newLiveScanEventStream(newScanPublication(ctx, cancelContext), 1)

	stream.publishProgress(liveScanEventMsg{kind: liveScanChildProgress})
	stream.publishProgress(liveScanEventMsg{kind: liveScanChildProgress})
	stream.publish(liveScanEventMsg{kind: liveScanChildDone})

	canceled := make(chan struct{})
	go func() {
		stream.cancel()
		close(canceled)
	}()
	select {
	case <-canceled:
	case <-time.After(5 * time.Second):
		t.Fatal("cancel blocked behind queued live-scan events")
	}

	stream.publish(liveScanEventMsg{kind: liveScanComplete})
	stream.close()
	for event := range stream.events {
		if event.kind == liveScanComplete {
			t.Fatal("stream published completion after cancellation")
		}
	}
}

func TestLiveScanEventStreamReservesRequiredCapacity(t *testing.T) {
	ctx, cancelContext := context.WithCancel(context.Background())
	const targetCount = 3
	stream := newLiveScanEventStream(newScanPublication(ctx, cancelContext), targetCount)

	done := make(chan struct{})
	go func() {
		for range cap(stream.events) - stream.requiredSlots {
			stream.publishProgress(liveScanEventMsg{kind: liveScanChildProgress})
		}
		for range targetCount {
			stream.publish(liveScanEventMsg{kind: liveScanChildDone})
		}
		stream.publish(liveScanEventMsg{kind: liveScanComplete})
		stream.close()
		close(done)
	}()

	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("required live-scan events exhausted their reserved capacity")
	}
	if !errors.Is(ctx.Err(), context.Canceled) {
		t.Fatalf("closed stream did not release its context: %v", ctx.Err())
	}

	var required int
	for event := range stream.events {
		if event.kind != liveScanChildProgress {
			required++
		}
	}
	if required != targetCount+1 {
		t.Fatalf("got %d required events, want %d", required, targetCount+1)
	}
}

func TestCanceledLiveScanPublishesNoResultsOrCache(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	project := filepath.Join(root, "project")
	if err := os.MkdirAll(filepath.Join(project, "node_modules"), 0o755); err != nil {
		t.Fatalf("create folded subtree: %v", err)
	}
	for i := range subdirCacheMinFiles {
		path := filepath.Join(project, fmt.Sprintf("file-%03d.bin", i))
		if err := os.WriteFile(path, []byte("cacheable"), 0o644); err != nil {
			t.Fatalf("write cacheable file: %v", err)
		}
	}
	started := installBlockingFoldedDirProbe(t)

	m := newModel(root, false)
	start, ok := m.scanFreshCmd(root)().(liveScanStartMsg)
	if !ok {
		t.Fatal("expected live scan start message")
	}

	waitForTestPath(t, started)
	start.cancel()

	deadline := time.NewTimer(liveScanCancellationBudget)
	defer deadline.Stop()
	for {
		select {
		case event, open := <-start.events:
			if !open {
				cachePath, err := getCachePath(project)
				if err != nil {
					t.Fatalf("resolve project cache path: %v", err)
				}
				if _, err := os.Stat(cachePath); !os.IsNotExist(err) {
					t.Fatalf("canceled scan persisted partial cache at %s", cachePath)
				}
				return
			}
			switch event.kind {
			case liveScanChildDone, liveScanComplete:
				t.Fatalf("canceled scan published stale event kind %v", event.kind)
			}
		case <-deadline.C:
			t.Fatal("canceled live scan did not close promptly")
		}
	}
}

func TestLiveScanStartDoesNotAddSecondSpinnerTick(t *testing.T) {
	root := t.TempDir()
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}

	m := newModel(root, false)
	start := m.scanFreshCmd(root)().(liveScanStartMsg)
	defer cancelAndDrainLiveScan(start)

	_, cmd := m.Update(start)
	if cmd == nil {
		t.Fatalf("expected live scan start to wait for scan events")
	}
	if _, ok := cmd().(tickMsg); ok {
		t.Fatalf("live scan start must not schedule an extra spinner tick")
	}
}

func TestOverviewHomeNavigationRendersImmediateRows(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	downloads := filepath.Join(home, "Downloads")
	desktop := filepath.Join(home, "Desktop")
	for _, dir := range []string{downloads, desktop} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("create %s: %v", dir, err)
		}
	}
	if err := os.WriteFile(filepath.Join(home, "note.txt"), []byte("home-note"), 0o644); err != nil {
		t.Fatalf("write home file: %v", err)
	}

	m := newModel("/", true)
	for i, entry := range m.entries {
		if entry.Path == home {
			m.selected = i
			break
		}
	}

	updated, cmd := m.enterSelectedDir()
	if cmd == nil {
		t.Fatalf("expected Home navigation to start a scan")
	}
	got := updated.(model)
	if got.path != home {
		t.Fatalf("expected path %s, got %s", home, got.path)
	}

	msg := cmd()
	batch, ok := msg.(tea.BatchMsg)
	if !ok {
		t.Fatalf("expected navigation command batch, got %T", msg)
	}
	var start liveScanStartMsg
	for _, batchCmd := range batch {
		if batchCmd == nil {
			continue
		}
		if candidate, ok := batchCmd().(liveScanStartMsg); ok {
			start = candidate
			break
		}
	}
	if start.events == nil {
		t.Fatalf("expected batch to include live scan start")
	}
	defer cancelAndDrainLiveScan(start)

	updated, _ = got.Update(start)
	got = updated.(model)
	view := got.View().Content
	for _, want := range []string{"Downloads", "Desktop", "note.txt"} {
		if !strings.Contains(view, want) {
			t.Fatalf("expected Home view to contain %q, got:\n%s", want, view)
		}
	}
}

func TestLiveScanChildUpdateUpdatesRowTotalAndCache(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}
	if err := os.WriteFile(filepath.Join(child, "data.bin"), []byte(strings.Repeat("x", 4096)), 0o644); err != nil {
		t.Fatalf("write child file: %v", err)
	}

	m := newModel(root, false)
	start := m.scanFreshCmd(root)().(liveScanStartMsg)
	defer cancelAndDrainLiveScan(start)

	updated, _ := m.Update(start)
	liveModel := updated.(model)

	deadline := time.After(5 * time.Second)
	for {
		select {
		case event := <-start.events:
			if event.kind != liveScanChildDone {
				continue
			}
			updated, _ = liveModel.Update(event)
			liveModel = updated.(model)

			var found dirEntry
			for _, entry := range liveModel.entries {
				if entry.Path == child {
					found = entry
					break
				}
			}
			if found.Path == "" {
				t.Fatalf("expected child row to remain visible")
			}
			if found.Size <= 0 {
				t.Fatalf("expected child row size to update, got %d", found.Size)
			}
			if liveModel.totalSize != found.Size {
				t.Fatalf("expected total size %d, got %d", found.Size, liveModel.totalSize)
			}
			cached, ok := liveModel.cache[child]
			if !ok {
				t.Fatalf("expected child result to warm in-memory cache")
			}
			if cached.TotalSize != found.Size {
				t.Fatalf("cached child size mismatch: want %d, got %d", found.Size, cached.TotalSize)
			}
			return
		case <-deadline:
			t.Fatalf("timed out waiting for child update")
		}
	}
}

func TestManualRefreshBypassesNestedSubdirCache(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	nested := filepath.Join(root, "a", "b")
	if err := os.MkdirAll(nested, 0o755); err != nil {
		t.Fatalf("create nested directory: %v", err)
	}
	for i := range subdirCacheMinFiles {
		path := filepath.Join(nested, fmt.Sprintf("data-%d.bin", i))
		if err := os.WriteFile(path, []byte(strings.Repeat("x", 64)), 0o644); err != nil {
			t.Fatalf("write nested data: %v", err)
		}
	}
	removedPath := filepath.Join(nested, "removed.bin")
	if err := os.WriteFile(removedPath, []byte(strings.Repeat("x", 2*1024*1024)), 0o644); err != nil {
		t.Fatalf("write removable data: %v", err)
	}

	m := newModel(root, false)
	warmed := runScanResultCmd(t, m.scanFreshCmd(root))
	if warmed.err != nil {
		t.Fatalf("warm scan: %v", warmed.err)
	}
	if _, err := loadCacheFromDisk(nested); err != nil {
		t.Fatalf("expected nested cache to be warmed: %v", err)
	}

	if err := os.Remove(removedPath); err != nil {
		t.Fatalf("remove nested data: %v", err)
	}

	reused := runScanResultCmd(t, m.scanFreshCmd(root))
	if reused.err != nil {
		t.Fatalf("cached scan: %v", reused.err)
	}
	if reused.result.TotalSize != warmed.result.TotalSize {
		t.Fatalf("expected ordinary scan to reuse nested cache size %d, got %d", warmed.result.TotalSize, reused.result.TotalSize)
	}

	updated, cmd := m.Update(tea.KeyPressMsg{Code: 'R', Text: "R"})
	if cmd == nil {
		t.Fatalf("expected manual refresh command")
	}
	if !updated.(model).scanning {
		t.Fatalf("expected manual refresh to enter scanning state")
	}
	refreshed := runScanResultCmd(t, cmd)
	if refreshed.err != nil {
		t.Fatalf("manual refresh: %v", refreshed.err)
	}
	if refreshed.result.TotalSize >= warmed.result.TotalSize {
		t.Fatalf("expected manual refresh to drop removed file size below %d, got %d", warmed.result.TotalSize, refreshed.result.TotalSize)
	}

	cached, err := loadCacheFromDisk(nested)
	if err != nil {
		t.Fatalf("load refreshed nested cache: %v", err)
	}
	for _, entry := range cached.Entries {
		if entry.Path == removedPath {
			t.Fatalf("manual refresh left removed file in nested cache")
		}
	}
}

func TestLiveScanStartPreservesEntryFilterBackingList(t *testing.T) {
	root := t.TempDir()
	// The filter matches the whole path too, and the temp root is random: a
	// query of plain letters ("app") matched a root named ...stubs.jaPpYv and
	// rendered both rows. An underscore never appears in those names.
	apps := filepath.Join(root, "my_apps")
	logs := filepath.Join(root, "logs")

	m := newModel(root, false)
	m.entryFilter = "y_a"
	_ = m.scanFreshCmd(root)
	defer m.cancelLiveScan()
	start := liveScanStartMsg{
		id:   m.liveScanID,
		path: root,
		entries: []dirEntry{
			{Name: "my_apps", Path: apps, Size: -1, IsDir: true},
			{Name: "logs", Path: logs, Size: -1, IsDir: true},
		},
		events: make(chan liveScanEventMsg),
		cancel: func() {},
	}

	updated, _ := m.Update(start)
	got := updated.(model)
	if len(got.entriesAll) != 2 {
		t.Fatalf("expected backing list to keep both live entries, got %+v", got.entriesAll)
	}
	if len(got.entries) != 1 || got.entries[0].Path != apps {
		t.Fatalf("expected active filter to render only apps, got %+v", got.entries)
	}
}

func TestLiveScanSurvivesResizeAndAcceptsCtrlC(t *testing.T) {
	root := t.TempDir()
	m := newModel(root, false)
	id, publication := m.newLiveScanRequest()
	defer publication.cancel()
	events := make(chan liveScanEventMsg)
	entries := make([]dirEntry, 24)
	for i := range entries {
		name := fmt.Sprintf("child-%02d", i)
		entries[i] = dirEntry{Name: name, Path: filepath.Join(root, name), IsDir: true, Size: -1}
	}
	updated, _ := m.Update(liveScanStartMsg{
		id: id, path: root, entries: entries, events: events, cancel: publication.cancel,
	})
	m = updated.(model)
	m.selected = 18
	child := m.entries[m.selected]
	for _, height := range []int{12, 32} {
		updated, _ = m.Update(tea.WindowSizeMsg{Width: 100, Height: height})
		m = updated.(model)
		if !m.scanning || m.liveScanEvents != events || publication.ctx.Err() != nil {
			t.Fatalf("resize to height %d interrupted the live scan", height)
		}
		if m.selectedEntryPath() != child.Path || !strings.Contains(m.View().Content, child.Name) {
			t.Fatalf("resize to height %d lost selected child %s", height, child.Name)
		}
	}

	// A message already in flight must still reach the original listing.
	child.Size = 4096
	updated, _ = m.Update(liveScanEventMsg{id: id, path: root, kind: liveScanChildProgress, entry: child})
	m = updated.(model)
	if m.totalSize != child.Size {
		t.Fatalf("progress after resize: got %d bytes, want %d", m.totalSize, child.Size)
	}
	final, cmd := m.Update(tea.KeyPressMsg{Code: 'c', Mod: tea.ModCtrl})
	if cmd == nil {
		t.Fatal("Ctrl+C during scan returned no command")
	}
	if _, ok := cmd().(tea.QuitMsg); !ok {
		t.Fatal("Ctrl+C during scan did not request quit")
	}
	// runTUIMode stops measurements on the model returned by Bubble Tea.
	exiting := final.(model)
	exiting.stopMeasurementsForExit()
	if publication.ctx.Err() != context.Canceled {
		t.Fatal("exit left the resized scan active")
	}
}

func TestLiveScanIgnoresStaleEventsAfterNavigation(t *testing.T) {
	root := t.TempDir()
	other := t.TempDir()

	m := newModel(other, false)
	m.liveScanID = 2
	m.liveScanEvents = make(chan liveScanEventMsg)
	m.entries = []dirEntry{{Name: "current", Path: filepath.Join(other, "current"), Size: 1}}
	m.totalSize = 1

	stale := liveScanEventMsg{
		id:   1,
		path: root,
		kind: liveScanChildDone,
		entry: dirEntry{
			Name:  "stale",
			Path:  filepath.Join(root, "stale"),
			Size:  99,
			IsDir: true,
		},
		result: scanResult{TotalSize: 99},
	}

	updated, _ := m.Update(stale)
	got := updated.(model)
	if got.totalSize != 1 || len(got.entries) != 1 || got.entries[0].Name != "current" {
		t.Fatalf("stale event changed model: %+v", got)
	}
}

func TestLiveScanDefaultCursorStaysOnFirstRowAcrossReorder(t *testing.T) {
	root := t.TempDir()
	a := filepath.Join(root, "a")
	b := filepath.Join(root, "b")

	m := newModel(root, false)
	m.liveScanID = 1
	m.liveScanEvents = make(chan liveScanEventMsg)
	m.scanning = true
	m.autoSortLiveEntries = true
	m.liveScanningPaths = map[string]bool{a: true, b: true}
	m.entries = []dirEntry{
		{Name: "a", Path: a, Size: -1, IsDir: true},
		{Name: "b", Path: b, Size: -1, IsDir: true},
	}
	m.entriesAll = slices.Clone(m.entries)

	updated, _ := m.Update(liveScanEventMsg{
		id:     1,
		path:   root,
		kind:   liveScanChildDone,
		entry:  dirEntry{Name: "b", Path: b, Size: 10, IsDir: true},
		result: scanResult{TotalSize: 10},
	})
	m = updated.(model)
	updated, _ = m.Update(tickMsg(time.Now()))
	m = updated.(model)
	if got := []string{m.entries[0].Path, m.entries[1].Path}; !slices.Equal(got, []string{b, a}) {
		t.Fatalf("expected live sort to reorder by size, got %v", got)
	}
	if m.selected != 0 || m.entries[m.selected].Path != b {
		t.Fatalf("expected default cursor to stay on the first row, selected=%d entries=%+v", m.selected, m.entries)
	}

	updated, _ = m.enterSelectedDir()
	got := updated.(model)
	if got.path != b {
		t.Fatalf("expected Enter to drill into first-row path %s, got %s", b, got.path)
	}
}

func TestLiveScanProgressUpdatesRowBarAndPercent(t *testing.T) {
	root := t.TempDir()
	child := filepath.Join(root, "child")
	sibling := filepath.Join(root, "sibling.bin")

	m := newModel(root, false)
	m.liveScanID = 1
	m.liveScanEvents = make(chan liveScanEventMsg)
	m.scanning = true
	m.autoSortLiveEntries = false
	m.liveScanningPaths = map[string]bool{child: true}
	m.entries = []dirEntry{
		{Name: "child", Path: child, Size: -1, IsDir: true},
		{Name: "sibling.bin", Path: sibling, Size: 100},
	}
	m.totalSize = 100

	updated, _ := m.Update(liveScanEventMsg{
		id:    1,
		path:  root,
		kind:  liveScanChildProgress,
		entry: dirEntry{Name: "child", Path: child, Size: 10, IsDir: true},
	})
	m = updated.(model)
	firstRow := rowContaining(m.View().Content, "child")
	firstFill := progressFillCount(firstRow)
	if !strings.Contains(firstRow, "9.1%") {
		t.Fatalf("expected first progress row to show 9.1%%, got:\n%s", firstRow)
	}

	updated, _ = m.Update(liveScanEventMsg{
		id:    1,
		path:  root,
		kind:  liveScanChildProgress,
		entry: dirEntry{Name: "child", Path: child, Size: 50, IsDir: true},
	})
	m = updated.(model)
	secondRow := rowContaining(m.View().Content, "child")
	secondFill := progressFillCount(secondRow)
	if !strings.Contains(secondRow, "33.3%") {
		t.Fatalf("expected second progress row to show 33.3%%, got:\n%s", secondRow)
	}
	if secondFill <= firstFill {
		t.Fatalf("expected child progress bar fill to increase, first=%d second=%d\nfirst: %s\nsecond: %s", firstFill, secondFill, firstRow, secondRow)
	}
	if m.totalSize != 150 {
		t.Fatalf("expected total known size to grow to 150, got %d", m.totalSize)
	}
	if _, ok := m.cache[child]; ok {
		t.Fatalf("progress event must not warm child cache before completion")
	}
	if !m.liveScanningPaths[child] {
		t.Fatalf("progress event must keep child marked as scanning")
	}
}

func TestLiveScanContinuousSortKeepsCursorByPath(t *testing.T) {
	root := t.TempDir()
	a := filepath.Join(root, "a")
	b := filepath.Join(root, "b")

	m := newModel(root, false)
	m.liveScanID = 1
	m.liveScanEvents = make(chan liveScanEventMsg)
	m.scanning = true
	m.autoSortLiveEntries = true
	m.liveSortMode = liveSortContinuous
	m.liveScanningPaths = map[string]bool{a: true, b: true}
	m.entries = []dirEntry{
		{Name: "a", Path: a, Size: -1, IsDir: true},
		{Name: "b", Path: b, Size: -1, IsDir: true},
	}

	updated, _ := m.Update(liveScanEventMsg{
		id:     1,
		path:   root,
		kind:   liveScanChildDone,
		entry:  dirEntry{Name: "b", Path: b, Size: 10, IsDir: true},
		result: scanResult{TotalSize: 10},
	})
	m = updated.(model)
	updated, _ = m.Update(tickMsg(time.Now()))
	m = updated.(model)
	updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
	m = updated.(model)
	updated, _ = m.Update(tickMsg(time.Now()))
	m = updated.(model)
	if m.entries[m.selected].Path != a {
		t.Fatalf("expected selection to move to a before reorder, got selected=%d entries=%+v", m.selected, m.entries)
	}

	updated, _ = m.Update(liveScanEventMsg{
		id:     1,
		path:   root,
		kind:   liveScanChildDone,
		entry:  dirEntry{Name: "a", Path: a, Size: 100, IsDir: true},
		result: scanResult{TotalSize: 100},
	})
	m = updated.(model)
	updated, _ = m.Update(tickMsg(time.Now()))
	m = updated.(model)
	if got := []string{m.entries[0].Path, m.entries[1].Path}; !slices.Equal(got, []string{a, b}) {
		t.Fatalf("expected live sort to continue after navigation, got %v", got)
	}
	if m.entries[m.selected].Path != a {
		t.Fatalf("expected cursor-by-path to stay on %s after reorder, selected=%d entries=%+v", a, m.selected, m.entries)
	}
}

func TestLiveScanSortCanFreezeAfterNavigationKey(t *testing.T) {
	root := t.TempDir()
	a := filepath.Join(root, "a")
	b := filepath.Join(root, "b")

	m := newModel(root, false)
	m.liveScanID = 1
	m.liveScanEvents = make(chan liveScanEventMsg)
	m.scanning = true
	m.autoSortLiveEntries = true
	m.liveSortMode = liveSortFreezeOnMove
	m.liveScanningPaths = map[string]bool{a: true, b: true}
	m.entries = []dirEntry{
		{Name: "a", Path: a, Size: -1, IsDir: true},
		{Name: "b", Path: b, Size: -1, IsDir: true},
	}

	updated, _ := m.Update(liveScanEventMsg{
		id:     1,
		path:   root,
		kind:   liveScanChildDone,
		entry:  dirEntry{Name: "b", Path: b, Size: 10, IsDir: true},
		result: scanResult{TotalSize: 10},
	})
	m = updated.(model)
	updated, _ = m.Update(tickMsg(time.Now()))
	m = updated.(model)
	updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
	m = updated.(model)
	updated, _ = m.Update(tickMsg(time.Now()))
	m = updated.(model)
	if m.autoSortLiveEntries {
		t.Fatalf("expected freeze-on-move to disable live sort")
	}
	before := []string{m.entries[0].Path, m.entries[1].Path}

	updated, _ = m.Update(liveScanEventMsg{
		id:     1,
		path:   root,
		kind:   liveScanChildDone,
		entry:  dirEntry{Name: "a", Path: a, Size: 100, IsDir: true},
		result: scanResult{TotalSize: 100},
	})
	m = updated.(model)
	updated, _ = m.Update(tickMsg(time.Now()))
	m = updated.(model)
	after := []string{m.entries[0].Path, m.entries[1].Path}
	if !slices.Equal(before, after) {
		t.Fatalf("expected freeze-on-move to keep row order %v, got %v", before, after)
	}
}

func TestLiveScanSortDoesNotFreezeWhenCursorCannotMove(t *testing.T) {
	root := t.TempDir()

	m := newModel(root, false)
	m.scanning = true
	m.autoSortLiveEntries = true
	m.liveSortMode = liveSortFreezeOnMove
	m.entries = []dirEntry{
		{Name: "only", Path: filepath.Join(root, "only"), Size: 10, IsDir: true},
	}

	updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyUp})
	m = updated.(model)
	if !m.autoSortLiveEntries {
		t.Fatal("an up key at the first row must not freeze live sorting")
	}

	updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
	m = updated.(model)
	if !m.autoSortLiveEntries {
		t.Fatal("a down key with no next row must not freeze live sorting")
	}
}

func TestScanningViewRendersRowsWithSpinner(t *testing.T) {
	m := model{
		path:      "/tmp/project",
		scanning:  true,
		spinner:   1,
		totalSize: 8,
		entries: []dirEntry{
			{Name: "child", Path: "/tmp/project/child", Size: -1, IsDir: true},
			{Name: "file.txt", Path: "/tmp/project/file.txt", Size: 8},
		},
		liveScanningPaths: map[string]bool{"/tmp/project/child": true},
	}

	view := m.View().Content
	if !strings.Contains(view, "child") || !strings.Contains(view, "file.txt") {
		t.Fatalf("expected scanning view to render rows, got:\n%s", view)
	}
	if !strings.Contains(view, spinnerFrames[m.spinner]+" scanning") {
		t.Fatalf("expected pending directory spinner in row, got:\n%s", view)
	}
}

func TestScanningViewShowsSpinnerDividerForPartiallySizedFolders(t *testing.T) {
	m := model{
		path:      "/tmp/project",
		scanning:  true,
		spinner:   1,
		totalSize: 150,
		entries: []dirEntry{
			{Name: "child", Path: "/tmp/project/child", Size: 50, IsDir: true},
			{Name: "file.txt", Path: "/tmp/project/file.txt", Size: 100},
		},
		liveScanningPaths: map[string]bool{"/tmp/project/child": true},
	}

	view := m.View().Content
	childRow := rowContaining(view, "child")
	fileRow := rowContaining(view, "file.txt")
	if !strings.Contains(childRow, spinnerFrames[m.spinner]) {
		t.Fatalf("expected active child row divider to show spinner, got:\n%s", childRow)
	}
	if strings.Contains(fileRow, spinnerFrames[m.spinner]) {
		t.Fatalf("expected non-scanning file row to keep static divider, got:\n%s", fileRow)
	}
}

func TestEnterSelectedDirMarksScanningParentForRefresh(t *testing.T) {
	root := t.TempDir()
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}

	cancelled := false
	m := newModel(root, false)
	m.entries = []dirEntry{{Name: "child", Path: child, Size: -1, IsDir: true}}
	m.scanning = true
	m.liveScanID = 1
	m.liveScanCancel = func() { cancelled = true }

	updated, cmd := m.enterSelectedDir()
	if cmd == nil {
		t.Fatalf("expected child navigation to start a scan")
	}
	got := updated.(model)
	if !cancelled {
		t.Fatalf("expected active parent scan to be cancelled")
	}
	if len(got.history) != 1 || !got.history[0].NeedsRefresh {
		t.Fatalf("expected scanning parent history to be marked for refresh, got %+v", got.history)
	}
}

func TestEnterSelectedDirRefreshesStaleInMemoryCache(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)

	parent := filepath.Join(home, "parent")
	child := filepath.Join(parent, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}

	freshPath := filepath.Join(child, "fresh.bin")
	if err := os.WriteFile(freshPath, []byte("fresh-data"), 0o644); err != nil {
		t.Fatalf("write fresh file: %v", err)
	}
	freshInfo, err := os.Stat(freshPath)
	if err != nil {
		t.Fatalf("stat fresh file: %v", err)
	}
	freshSize := getActualFileSize(freshPath, freshInfo)

	warmed := scanResult{
		Entries:    []dirEntry{{Name: "stale.bin", Path: filepath.Join(child, "stale.bin"), Size: 1}},
		TotalSize:  1,
		TotalFiles: 1,
	}
	ctx := context.Background()
	if err := saveCacheToDiskWithOptions(newScanPublication(ctx, nil), child, warmed, true); err != nil {
		t.Fatalf("saveCacheToDiskWithOptions: %v", err)
	}

	m := newModel(parent, false)
	m.entries = []dirEntry{{Name: "child", Path: child, Size: 9, IsDir: true}}
	m.cache[child] = historyEntry{
		Path:         child,
		Entries:      []dirEntry{{Name: "stale.bin", Path: filepath.Join(child, "stale.bin"), Size: 1}},
		TotalSize:    1,
		TotalFiles:   1,
		NeedsRefresh: true,
	}

	updated, cmd := m.enterSelectedDir()
	if cmd == nil {
		t.Fatalf("expected stale in-memory child cache to trigger a refresh")
	}

	got := updated.(model)
	if got.path != child {
		t.Fatalf("expected path %s, got %s", child, got.path)
	}
	if !got.scanning {
		t.Fatalf("expected directory to remain scanning while refreshing stale cache")
	}
	if got.totalSize != 1 {
		t.Fatalf("expected stale cache contents to be shown immediately, got %d", got.totalSize)
	}

	scanMsg := runScanResultCmd(t, cmd)
	if scanMsg.stale {
		t.Fatalf("expected stale cached navigation to force a fresh scan")
	}
	if scanMsg.result.TotalSize != freshSize {
		t.Fatalf("expected fresh rescan total size %d, got %d", freshSize, scanMsg.result.TotalSize)
	}
	if scanMsg.result.Entries[0].Name != "fresh.bin" {
		t.Fatalf("expected rescan to surface live filesystem contents, got %+v", scanMsg.result.Entries)
	}
}

func TestGoBackRefreshesHistoryEntryNeedingRefresh(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)

	child := filepath.Join(home, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}

	freshPath := filepath.Join(child, "fresh.bin")
	if err := os.WriteFile(freshPath, []byte("fresh-data-2"), 0o644); err != nil {
		t.Fatalf("write fresh file: %v", err)
	}
	freshInfo, err := os.Stat(freshPath)
	if err != nil {
		t.Fatalf("stat fresh file: %v", err)
	}
	freshSize := getActualFileSize(freshPath, freshInfo)

	warmed := scanResult{
		Entries:    []dirEntry{{Name: "stale.bin", Path: filepath.Join(child, "stale.bin"), Size: 2}},
		TotalSize:  2,
		TotalFiles: 1,
	}
	ctx := context.Background()
	if err := saveCacheToDiskWithOptions(newScanPublication(ctx, nil), child, warmed, true); err != nil {
		t.Fatalf("saveCacheToDiskWithOptions: %v", err)
	}

	m := newModel(filepath.Join(child, "grandchild"), false)
	m.history = []historyEntry{{
		Path:         child,
		Entries:      []dirEntry{{Name: "stale.bin", Path: filepath.Join(child, "stale.bin"), Size: 2}},
		TotalSize:    2,
		TotalFiles:   1,
		NeedsRefresh: true,
	}}

	updated, cmd := m.goBack()
	if cmd == nil {
		t.Fatalf("expected stale history entry to trigger a refresh")
	}

	got := updated.(model)
	if got.path != child {
		t.Fatalf("expected path %s after goBack, got %s", child, got.path)
	}
	if !got.scanning {
		t.Fatalf("expected goBack to keep scanning while refreshing stale history entry")
	}
	if got.totalSize != 2 {
		t.Fatalf("expected stale history snapshot to be restored immediately, got %d", got.totalSize)
	}

	scanMsg := runScanResultCmd(t, cmd)
	if scanMsg.stale {
		t.Fatalf("expected stale history navigation to force a fresh scan")
	}
	if scanMsg.result.TotalSize != freshSize {
		t.Fatalf("expected fresh rescan total size %d, got %d", freshSize, scanMsg.result.TotalSize)
	}
	if scanMsg.result.Entries[0].Name != "fresh.bin" {
		t.Fatalf("expected rescan to surface live filesystem contents, got %+v", scanMsg.result.Entries)
	}
}

func TestScanPathConcurrentWarmsChildCacheWithLiveProgress(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}

	const dirCount = 32
	const filesPerDir = 256
	for i := range dirCount {
		dir := filepath.Join(child, fmt.Sprintf("dir-%02d", i))
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("create nested dir %s: %v", dir, err)
		}
		for j := range filesPerDir {
			file := filepath.Join(dir, fmt.Sprintf("file-%03d.bin", j))
			if err := os.WriteFile(file, []byte("x"), 0o644); err != nil {
				t.Fatalf("write %s: %v", file, err)
			}
		}
	}

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")

	done := make(chan struct{})
	errCh := make(chan error, 1)
	go func() {
		_, err := scanPathConcurrent(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current)
		errCh <- err
		close(done)
	}()

	deadline := time.Now().Add(5 * time.Second)
	sawLiveProgress := false
	for time.Now().Before(deadline) {
		if atomic.LoadInt64(&filesScanned) > 0 {
			select {
			case <-done:
			default:
				sawLiveProgress = true
			}
			if sawLiveProgress {
				break
			}
		}
		select {
		case <-done:
			if !sawLiveProgress {
				t.Fatalf("expected live progress before child warm scan completed, final files=%d", atomic.LoadInt64(&filesScanned))
			}
		default:
		}
		time.Sleep(2 * time.Millisecond)
	}

	if !sawLiveProgress {
		t.Fatalf("expected filesScanned to advance before warm child scan finished")
	}

	select {
	case err := <-errCh:
		if err != nil {
			t.Fatalf("scanPathConcurrent(root): %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("scan did not complete")
	}
}

func TestMeasureOverviewSize(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	target := filepath.Join(home, "measure")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}
	content := []byte(strings.Repeat("x", 4096))
	if err := os.WriteFile(filepath.Join(target, "data.bin"), content, 0o644); err != nil {
		t.Fatalf("write file: %v", err)
	}

	size, err := measureOverviewSize(context.Background(), target)
	if err != nil {
		t.Fatalf("measureOverviewSize: %v", err)
	}
	if size <= 0 {
		t.Fatalf("expected positive size, got %d", size)
	}

	// Ensure snapshot stored.
	cached, err := loadStoredOverviewSize(target)
	if err != nil {
		t.Fatalf("loadStoredOverviewSize: %v", err)
	}
	if cached != size {
		t.Fatalf("snapshot mismatch: want %d, got %d", size, cached)
	}

	// Ensure measureOverviewSize does not use cache
	// APFS block size is 4KB, 4097 bytes should use more blocks
	content = []byte(strings.Repeat("x", 4097))
	if err := os.WriteFile(filepath.Join(target, "data2.bin"), content, 0o644); err != nil {
		t.Fatalf("write file: %v", err)
	}
	size2, err := measureOverviewSize(context.Background(), target)
	if err != nil {
		t.Fatalf("measureOverviewSize: %v", err)
	}
	if size2 == size {
		t.Fatalf("measureOverwiewSize used cache")
	}
}

func TestIsHandledByMoClean(t *testing.T) {
	tests := []struct {
		name string
		path string
		want bool
	}{
		// Paths mo clean handles.
		{"user caches", "/Users/test/Library/Caches/com.example", true},
		{"user logs", "/Users/test/Library/Logs/DiagnosticReports", true},
		{"saved app state", "/Users/test/Library/Saved Application State/com.example", true},
		{"user trash", "/Users/test/.Trash/deleted-file", true},
		{"diagnostic reports", "/Users/test/Library/DiagnosticReports/crash.log", true},

		// Paths mo clean does NOT handle.
		{"project node_modules", "/Users/test/project/node_modules", false},
		{"project build", "/Users/test/project/build", false},
		{"home directory", "/Users/test", false},
		{"random path", "/some/random/path", false},
		{"empty string", "", false},

		// Partial matches should not trigger (case sensitive).
		{"lowercase caches", "/users/test/library/caches/foo", false},
		{"different trash path", "/Users/test/Trash/file", false}, // Missing dot prefix
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := isHandledByMoClean(tt.path)
			if got != tt.want {
				t.Errorf("isHandledByMoClean(%q) = %v, want %v", tt.path, got, tt.want)
			}
		})
	}
}

func TestIsCleanableDir(t *testing.T) {
	tests := []struct {
		name string
		path string
		want bool
	}{
		// Empty path.
		{"empty string", "", false},

		// Project dependencies (should be cleanable).
		{"node_modules", "/Users/test/project/node_modules", true},
		{"nested node_modules", "/Users/test/project/packages/app/node_modules", true},
		{"venv", "/Users/test/project/venv", true},
		{"dot venv", "/Users/test/project/.venv", true},
		{"pycache", "/Users/test/project/src/__pycache__", true},
		{"build dir", "/Users/test/project/build", true},
		{"dist dir", "/Users/test/project/dist", true},
		{"target dir", "/Users/test/project/target", true},
		{"next.js cache", "/Users/test/project/.next", true},
		{"DerivedData", "/Users/test/Library/Developer/Xcode/DerivedData", true},
		{"Pods", "/Users/test/project/ios/Pods", true},
		{"gradle cache", "/Users/test/project/.gradle", true},
		{"coverage", "/Users/test/project/coverage", true},
		{"terraform", "/Users/test/infra/.terraform", true},

		// Paths handled by mo clean (should NOT be cleanable).
		{"user caches", "/Users/test/Library/Caches/com.example", false},
		{"user logs", "/Users/test/Library/Logs/app.log", false},
		{"trash", "/Users/test/.Trash/deleted", false},

		// Not in projectDependencyDirs.
		{"src dir", "/Users/test/project/src", false},
		{"random dir", "/Users/test/project/random", false},
		{"home dir", "/Users/test", false},
		{".git dir", "/Users/test/project/.git", false},

		// Edge cases.
		{"just basename node_modules", "node_modules", true},
		{"root path", "/", false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := isCleanableDir(tt.path)
			if got != tt.want {
				t.Errorf("isCleanableDir(%q) = %v, want %v", tt.path, got, tt.want)
			}
		})
	}
}

func TestLoadCacheExpiresWhenDirectoryChanges(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	target := filepath.Join(home, "change-target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}

	result := scanResult{TotalSize: 5}
	if err := saveCacheToDisk(target, result); err != nil {
		t.Fatalf("saveCacheToDisk: %v", err)
	}

	// Advance mtime beyond grace period.
	time.Sleep(time.Millisecond * 10)
	if err := os.Chtimes(target, time.Now(), time.Now()); err != nil {
		t.Fatalf("chtimes: %v", err)
	}

	// Simulate older cache entry to exceed grace window.
	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatalf("getCachePath: %v", err)
	}
	if _, err := os.Stat(cachePath); err != nil {
		t.Fatalf("stat cache: %v", err)
	}
	oldTime := time.Now().Add(-time.Hour)
	if err := os.Chtimes(cachePath, oldTime, oldTime); err != nil {
		t.Fatalf("chtimes cache: %v", err)
	}

	file, err := os.Open(cachePath)
	if err != nil {
		t.Fatalf("open cache: %v", err)
	}
	var entry cacheEntry
	if err := gob.NewDecoder(file).Decode(&entry); err != nil {
		t.Fatalf("decode cache: %v", err)
	}
	_ = file.Close()

	entry.ScanTime = time.Now().Add(-8 * 24 * time.Hour)

	tmp := cachePath + ".tmp"
	f, err := os.Create(tmp)
	if err != nil {
		t.Fatalf("create tmp cache: %v", err)
	}
	if err := gob.NewEncoder(f).Encode(&entry); err != nil {
		t.Fatalf("encode tmp cache: %v", err)
	}
	_ = f.Close()
	if err := os.Rename(tmp, cachePath); err != nil {
		t.Fatalf("rename tmp cache: %v", err)
	}

	if _, err := loadCacheFromDisk(target); err == nil {
		t.Fatalf("expected cache load to fail after stale scan time")
	}
}

// setChangedAfterRecentScan runs save while dir's mtime is a minute old, then
// moves the mtime to now: a file added or removed right after the scan, as when
// a user downloads something and reopens analyze.
func setChangedAfterRecentScan(t *testing.T, dir string, save func()) {
	t.Helper()
	old := time.Now().Add(-time.Minute)
	if err := os.Chtimes(dir, old, old); err != nil {
		t.Fatalf("chtimes %s: %v", dir, err)
	}
	save()
	if err := os.Chtimes(dir, time.Now(), time.Now()); err != nil {
		t.Fatalf("chtimes %s: %v", dir, err)
	}
}

// A directory whose own entries changed after a recent scan used to be served
// as current for up to 24 hours: the TUI showed the old sizes with no refresh,
// and a parent scan folded the old subtree total into its own.
func TestLoadCacheRefusesRecentEntryAfterDirectoryChanges(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)

	target := filepath.Join(home, "recent-change-target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}
	result := scanResult{TotalSize: 5, TotalFiles: 1}
	setChangedAfterRecentScan(t, target, func() {
		if err := saveCacheToDisk(target, result); err != nil {
			t.Fatalf("saveCacheToDisk: %v", err)
		}
	})

	if _, err := loadCacheFromDisk(target); err == nil {
		t.Fatalf("expected a changed directory's cache to be refused as current")
	}

	m := newModel(target, false)
	scanMsg, ok := m.scanCmd(target)().(scanResultMsg)
	if !ok {
		t.Fatalf("expected scanCmd to paint the cached result")
	}
	if !scanMsg.stale {
		t.Fatalf("expected the cached result to be painted as stale and refreshed")
	}
	if scanMsg.result.TotalSize != result.TotalSize {
		t.Fatalf("expected the cached total %d while refreshing, got %d", result.TotalSize, scanMsg.result.TotalSize)
	}
}

func TestScanPathConcurrentRescansChangedChildCache(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	root := filepath.Join(home, "root")
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatalf("create child: %v", err)
	}
	dataPath := filepath.Join(child, "data.bin")
	if err := os.WriteFile(dataPath, []byte(strings.Repeat("x", 4096)), 0o644); err != nil {
		t.Fatalf("write child data: %v", err)
	}
	info, err := os.Stat(dataPath)
	if err != nil {
		t.Fatalf("stat child data: %v", err)
	}
	liveSize := getActualFileSize(dataPath, info)

	const cachedSize = 1 << 30
	stale := scanResult{
		Entries:    []dirEntry{{Name: "gone.bin", Path: filepath.Join(child, "gone.bin"), Size: cachedSize}},
		TotalSize:  cachedSize,
		TotalFiles: 1,
	}
	setChangedAfterRecentScan(t, child, func() {
		if err := saveCacheToDiskWithOptions(newScanPublication(context.Background(), nil), child, stale, true); err != nil {
			t.Fatalf("saveCacheToDiskWithOptions: %v", err)
		}
	})

	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")
	result, err := scanPathConcurrent(context.Background(), root, &filesScanned, &dirsScanned, &bytesScanned, current)
	if err != nil {
		t.Fatalf("scanPathConcurrent(root): %v", err)
	}
	if result.TotalSize != liveSize {
		t.Fatalf("expected the changed child to be rescanned to %d, got total %d", liveSize, result.TotalSize)
	}
}

func TestLoadStaleCacheFromDiskAllowsRecentExpiredCache(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	target := filepath.Join(home, "stale-cache-target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}

	result := scanResult{TotalSize: 7, TotalFiles: 2}
	if err := saveCacheToDisk(target, result); err != nil {
		t.Fatalf("saveCacheToDisk: %v", err)
	}

	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatalf("getCachePath: %v", err)
	}
	file, err := os.Open(cachePath)
	if err != nil {
		t.Fatalf("open cache: %v", err)
	}
	var entry cacheEntry
	if err := gob.NewDecoder(file).Decode(&entry); err != nil {
		t.Fatalf("decode cache: %v", err)
	}
	_ = file.Close()

	// Expired for normal cache validation but still inside stale fallback window.
	entry.ModTime = time.Now().Add(-48 * time.Hour)
	entry.ScanTime = time.Now().Add(-48 * time.Hour)

	tmp := cachePath + ".tmp"
	f, err := os.Create(tmp)
	if err != nil {
		t.Fatalf("create tmp cache: %v", err)
	}
	if err := gob.NewEncoder(f).Encode(&entry); err != nil {
		t.Fatalf("encode tmp cache: %v", err)
	}
	_ = f.Close()
	if err := os.Rename(tmp, cachePath); err != nil {
		t.Fatalf("rename tmp cache: %v", err)
	}

	if err := os.Chtimes(target, time.Now(), time.Now()); err != nil {
		t.Fatalf("chtimes target: %v", err)
	}

	if _, err := loadCacheFromDisk(target); err == nil {
		t.Fatalf("expected normal cache load to fail")
	}
	if _, err := loadStaleCacheFromDisk(target); err != nil {
		t.Fatalf("expected stale cache load to succeed, got error: %v", err)
	}
}

func TestLoadStaleCacheFromDiskExpiresByStaleTTL(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	target := filepath.Join(home, "stale-cache-expired-target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatalf("create target: %v", err)
	}

	result := scanResult{TotalSize: 9, TotalFiles: 3}
	if err := saveCacheToDisk(target, result); err != nil {
		t.Fatalf("saveCacheToDisk: %v", err)
	}

	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatalf("getCachePath: %v", err)
	}
	file, err := os.Open(cachePath)
	if err != nil {
		t.Fatalf("open cache: %v", err)
	}
	var entry cacheEntry
	if err := gob.NewDecoder(file).Decode(&entry); err != nil {
		t.Fatalf("decode cache: %v", err)
	}
	_ = file.Close()

	entry.ScanTime = time.Now().Add(-(staleCacheTTL + time.Hour))

	tmp := cachePath + ".tmp"
	f, err := os.Create(tmp)
	if err != nil {
		t.Fatalf("create tmp cache: %v", err)
	}
	if err := gob.NewEncoder(f).Encode(&entry); err != nil {
		t.Fatalf("encode tmp cache: %v", err)
	}
	_ = f.Close()
	if err := os.Rename(tmp, cachePath); err != nil {
		t.Fatalf("rename tmp cache: %v", err)
	}

	if _, err := loadStaleCacheFromDisk(target); err == nil {
		t.Fatalf("expected stale cache load to fail after stale TTL")
	}
}

func TestScanPathPermissionError(t *testing.T) {
	root := t.TempDir()
	lockedDir := filepath.Join(root, "locked")
	if err := os.Mkdir(lockedDir, 0o755); err != nil {
		t.Fatalf("create locked dir: %v", err)
	}

	// Create a file before locking.
	if err := os.WriteFile(filepath.Join(lockedDir, "secret.txt"), []byte("shh"), 0o644); err != nil {
		t.Fatalf("write secret: %v", err)
	}

	// Remove permissions.
	if err := os.Chmod(lockedDir, 0o000); err != nil {
		t.Fatalf("chmod 000: %v", err)
	}
	defer func() {
		// Restore permissions for cleanup.
		_ = os.Chmod(lockedDir, 0o755)
	}()

	var files, dirs, bytes int64
	current := &atomic.Value{}
	current.Store("")

	// Scanning the locked dir itself should fail.
	_, err := scanPathConcurrent(context.Background(), lockedDir, &files, &dirs, &bytes, current)
	if err == nil {
		t.Fatalf("expected error scanning locked directory, got nil")
	}
	if !os.IsPermission(err) {
		t.Logf("unexpected error type: %v", err)
	}
}

func TestCalculateDirSizeFastHighFanoutCompletes(t *testing.T) {
	root := t.TempDir()

	// Reproduce high fan-out nested directory pattern that previously risked semaphore deadlock.
	const fanout = 256
	for i := range fanout {
		nested := filepath.Join(root, fmt.Sprintf("dir-%03d", i), "nested")
		if err := os.MkdirAll(nested, 0o755); err != nil {
			t.Fatalf("create nested dir: %v", err)
		}
		if err := os.WriteFile(filepath.Join(nested, "data.bin"), []byte("x"), 0o644); err != nil {
			t.Fatalf("write nested file: %v", err)
		}
	}

	var files, dirs, bytes int64
	current := &atomic.Value{}
	current.Store("")

	done := make(chan int64, 1)
	go func() {
		size, err := calculateDirSizeFast(context.Background(), root, &files, &dirs, &bytes, current)
		if err != nil {
			t.Errorf("calculateDirSizeFast: %v", err)
		}
		done <- size
	}()

	select {
	case total := <-done:
		if total <= 0 {
			t.Fatalf("expected positive total size, got %d", total)
		}
		if got := atomic.LoadInt64(&files); got < fanout {
			t.Fatalf("expected at least %d files scanned, got %d", fanout, got)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("calculateDirSizeFast did not complete under high fan-out")
	}
}

func TestSystemOverviewRootsDefaultsToRealSystemPaths(t *testing.T) {
	roots := systemOverviewRoots()
	if len(roots) != 2 {
		t.Fatalf("expected 2 default system roots, got %d", len(roots))
	}
	if roots[0].Path != "/Applications" || roots[1].Path != "/Library" {
		t.Fatalf("unexpected default system roots: %q, %q", roots[0].Path, roots[1].Path)
	}
	for _, root := range roots {
		if root.Size != -1 || !root.IsDir {
			t.Fatalf("default root %q must start pending and be a dir, got size=%d isDir=%v",
				root.Path, root.Size, root.IsDir)
		}
	}
}

func TestDeleteViewHidesZeroTally(t *testing.T) {
	// The delete counter is path-level and only advances once a move finishes, so a
	// single large directory sits at zero for the whole operation. Printing
	// "0 items removed" there reads as a stalled delete.
	var counter int64
	m := model{deleting: true, deleteCount: &counter}

	view := m.View().Content
	if strings.Contains(view, "0 items") {
		t.Fatalf("expected no zero tally while nothing has completed, got:\n%s", view)
	}
	if !strings.Contains(view, "Moving to Trash") {
		t.Fatalf("expected a progress line while deleting, got:\n%s", view)
	}

	atomic.StoreInt64(&counter, 2)
	view = m.View().Content
	if !strings.Contains(view, "2") || !strings.Contains(view, "items") {
		t.Fatalf("expected the tally once paths completed, got:\n%s", view)
	}
}

func TestDeleteProgressPartialFailureRemovesSucceededPathsAndRefreshes(t *testing.T) {
	var filesScanned int64
	var dirsScanned int64
	var bytesScanned int64
	var currentPath atomic.Value
	parent := t.TempDir()
	removed := filepath.Join(parent, "removed")
	failed := filepath.Join(parent, "failed")

	m := model{
		path:         parent,
		entries:      []dirEntry{{Path: removed, Size: 10}, {Path: failed, Size: 20}},
		entriesAll:   []dirEntry{{Path: removed, Size: 10}, {Path: failed, Size: 20}},
		totalSize:    30,
		deleting:     true,
		filesScanned: &filesScanned,
		dirsScanned:  &dirsScanned,
		bytesScanned: &bytesScanned,
		currentPath:  &currentPath,
		cache: map[string]historyEntry{
			parent: {},
		},
		multiSelected:      map[string]bool{removed: true, failed: true},
		largeMultiSelected: map[string]bool{},
	}

	updated, cmd := m.Update(deleteProgressMsg{
		done:         true,
		err:          fmt.Errorf("permission denied"),
		count:        1,
		removedPaths: []string{removed},
	})
	got := updated.(model)

	if len(got.entries) != 1 || got.entries[0].Path != failed {
		t.Fatalf("expected only failed path to remain, got %#v", got.entries)
	}
	if got.totalSize != 20 {
		t.Fatalf("expected successful removal to update total size, got %d", got.totalSize)
	}
	if !strings.Contains(got.status, "Moved 1 items to Trash, some failed") {
		t.Fatalf("expected partial-failure status, got %q", got.status)
	}
	if entry := got.cache[parent]; !entry.NeedsRefresh {
		t.Fatal("expected current path cache to be marked for refresh")
	}
	if cmd == nil {
		t.Fatal("expected partial success to trigger a rescan")
	}
}

func TestDeleteFailurePartialAndAuditWarningRenderInViews(t *testing.T) {
	// A complete post-delete rescan stores an overview size; keep it out of the
	// caller's analyzer cache.
	t.Setenv("HOME", t.TempDir())
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	const longPath = "/Users/example/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
	newDirModel := func(showLarge bool, entryCount int) (model, string, string) {
		var filesScanned, dirsScanned, bytesScanned int64
		var currentPath atomic.Value
		parent := t.TempDir()
		removed := filepath.Join(parent, "removed")
		failed := filepath.Join(parent, "failed")
		entries := []dirEntry{{Name: "removed", Path: removed, Size: 10}, {Name: "failed", Path: failed, Size: 20}}
		for i := len(entries); i < entryCount; i++ {
			name := fmt.Sprintf("item-%02d", i)
			entries = append(entries, dirEntry{Name: name, Path: filepath.Join(parent, name), Size: int64(100 + i)})
		}
		var total int64
		for _, e := range entries {
			total += e.Size
		}
		m := model{
			width:              80,
			height:             24,
			path:               parent,
			showLargeFiles:     showLarge,
			entries:            slices.Clone(entries),
			entriesAll:         slices.Clone(entries),
			largeFiles:         []fileEntry{{Name: "removed", Path: removed, Size: 10}, {Name: "failed", Path: failed, Size: 20}},
			largeFilesAll:      []fileEntry{{Name: "removed", Path: removed, Size: 10}, {Name: "failed", Path: failed, Size: 20}},
			totalSize:          total,
			deleting:           true,
			filesScanned:       &filesScanned,
			dirsScanned:        &dirsScanned,
			bytesScanned:       &bytesScanned,
			currentPath:        &currentPath,
			cache:              map[string]historyEntry{parent: {}},
			multiSelected:      map[string]bool{},
			largeMultiSelected: map[string]bool{},
		}
		t.Cleanup(func() { m.cancelBackgroundCacheWrites(nil) })
		return m, removed, failed
	}
	finishRescan := func(t *testing.T, m model, entries []dirEntry, large []fileEntry) model {
		t.Helper()
		var total int64
		for _, e := range entries {
			total += e.Size
		}
		updated, _ := m.Update(scanResultMsg{
			id:     m.liveScanID,
			path:   m.path,
			result: scanResult{Entries: entries, LargeFiles: large, TotalSize: total, State: scanComplete},
		})
		got := updated.(model)
		got.cancelBackgroundCacheWrites(nil)
		return got
	}
	// What the Bubble Tea renderer can show: it clips each line at the
	// terminal width and drops lines from the top beyond its height.
	assertOnScreen := func(t *testing.T, m model, want ...string) {
		t.Helper()
		view := m.View().Content
		lines := strings.Split(view, "\n")
		if len(lines) > m.height {
			t.Fatalf("view has %d lines for a %d-line terminal, so the header scrolls off:\n%s", len(lines), m.height, view)
		}
		if !strings.Contains(view, "Analyze Disk") {
			t.Fatalf("header is not on screen:\n%s", view)
		}
		var visible strings.Builder
		for _, line := range lines {
			if w := ansi.StringWidth(line); w > m.width {
				t.Fatalf("line is %d cells wide in a %d-cell terminal and will be clipped: %q", w, m.width, ansi.Strip(line))
			}
			visible.WriteString(ansi.Strip(line))
		}
		squash := func(s string) string { return strings.Join(strings.Fields(s), "") }
		screen := squash(visible.String())
		for _, text := range want {
			if !strings.Contains(screen, squash(text)) {
				t.Fatalf("%q is not visible at %dx%d:\n%s", text, m.width, m.height, view)
			}
		}
	}

	t.Run("total refusal shows the reason and keeps the selected last row visible", func(t *testing.T) {
		m, _, _ := newDirModel(false, 40)
		m.selected = len(m.entries) - 1
		m.clampEntrySelection()
		last := m.entries[m.selected].Name
		updated, _ := m.Update(deleteProgressMsg{
			done:  true,
			err:   fmt.Errorf("protected path cannot be deleted: %s", longPath),
			count: 0,
		})
		assertOnScreen(t, updated.(model), "Failed to move to Trash: protected path cannot be deleted: "+longPath, last)
	})

	t.Run("partial failure and log warning survive the rescan of a full list", func(t *testing.T) {
		m, removed, _ := newDirModel(false, 40)
		m.selected = len(m.entries) - 1
		m.clampEntrySelection()
		last := m.entries[m.selected].Name
		updated, _ := m.Update(deleteProgressMsg{
			done:         true,
			err:          fmt.Errorf("protected path cannot be deleted: %s", longPath),
			count:        1,
			removedPaths: []string{removed},
			logWarning:   "could not update operations log",
		})
		got := updated.(model)
		remaining := slices.DeleteFunc(slices.Clone(got.entriesAll), func(e dirEntry) bool { return e.Path == removed })
		got = finishRescan(t, got, remaining, nil)
		assertOnScreen(t, got,
			"Moved 1 items to Trash, some failed: protected path cannot be deleted: "+longPath,
			"could not update operations log",
			last)
	})

	t.Run("log warning shows in Top Files and clears on navigation", func(t *testing.T) {
		m, removed, failed := newDirModel(true, 2)
		m.history = []historyEntry{{Path: filepath.Dir(m.path), Entries: []dirEntry{{Name: "p", Path: m.path, Size: 30, IsDir: true}}}}
		updated, _ := m.Update(deleteProgressMsg{
			done:         true,
			count:        1,
			removedPaths: []string{removed},
			logWarning:   "could not update operations log",
		})
		got := finishRescan(t, updated.(model),
			[]dirEntry{{Name: "failed", Path: failed, Size: 20}},
			[]fileEntry{{Name: "failed", Path: failed, Size: 20}})
		assertOnScreen(t, got, "could not update operations log")

		got.showLargeFiles = false
		updated, _ = got.goBack()
		got = updated.(model)
		if strings.Contains(got.View().Content, "could not update operations log") {
			t.Fatalf("expected the notice to clear on goBack, got:\n%s", got.View().Content)
		}
	})
}

func TestPathIsWithinHandlesFilesystemRoot(t *testing.T) {
	cases := []struct {
		path, root string
		want       bool
	}{
		{"/Users/me/Downloads", "/", true},
		{"/", "/", true},
		{"/Users/me/Downloads", "/Users/me", true},
		{"/Users/me", "/Users/me", true},
		{"/Users/meow", "/Users/me", false},
		{"/Users", "/Users/me", false},
	}
	for _, tc := range cases {
		if got := pathIsWithin(tc.path, tc.root); got != tc.want {
			t.Errorf("pathIsWithin(%q, %q) = %v, want %v", tc.path, tc.root, got, tc.want)
		}
	}
}

// The overview history entry's path is "/", so the old HasPrefix(path, "/"+"/")
// ancestor check never matched it: going back after a delete restored the
// pre-delete overview sizes, and the $HOME snapshot and cache entry, whose
// mtime a deep delete never touches, kept serving them on the next launch.
func TestDeleteRefreshesOverviewRowsOnGoBack(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	downloads := filepath.Join(home, "Downloads")
	if err := os.MkdirAll(downloads, 0o755); err != nil {
		t.Fatalf("create downloads: %v", err)
	}
	removed := filepath.Join(downloads, "big.bin")
	const homeSize, appsSize = int64(5 << 30), int64(2 << 30)
	if err := storeOverviewSize(home, homeSize); err != nil {
		t.Fatalf("storeOverviewSize: %v", err)
	}
	if err := saveCacheToDisk(home, scanResult{TotalSize: homeSize, TotalFiles: 1}); err != nil {
		t.Fatalf("saveCacheToDisk: %v", err)
	}

	m := newModel(downloads, false)
	m.scanning = false
	m.deleting = true
	m.entriesAll = []dirEntry{{Name: "big.bin", Path: removed, Size: 1 << 30}}
	m.entries = m.entriesAll
	m.overviewSizeCache = map[string]int64{home: homeSize, "/Applications": appsSize}
	m.history = []historyEntry{
		{
			Path:       "/",
			IsOverview: true,
			Entries: []dirEntry{
				{Name: "Home", Path: home, IsDir: true, Size: homeSize},
				{Name: "Applications", Path: "/Applications", IsDir: true, Size: appsSize},
			},
			TotalSize: homeSize + appsSize,
		},
		{Path: home, TotalSize: homeSize},
	}

	updated, _ := m.Update(deleteProgressMsg{done: true, count: 1, path: removed})
	got := updated.(model)

	if _, err := loadStoredOverviewSize(home); err == nil {
		t.Errorf("expected the delete to drop the stored $HOME overview snapshot")
	}
	if _, err := loadCacheFromDisk(home); err == nil {
		t.Errorf("expected the delete to drop the cached $HOME scan")
	}
	if _, ok := got.overviewSizeCache[home]; ok {
		t.Errorf("expected the delete to drop the in-memory $HOME overview size")
	}
	if got.overviewSizeCache["/Applications"] != appsSize {
		t.Errorf("expected an unrelated overview size to survive, got %d", got.overviewSizeCache["/Applications"])
	}

	back, _ := got.goBack()
	back, cmd := back.(model).goBack()
	overview := back.(model)
	if !overview.inOverviewMode() {
		t.Fatalf("expected to be back on the overview, got path %q", overview.path)
	}
	if overview.entries[0].Size != -1 {
		t.Fatalf("expected the Home row to be remeasured, got restored size %d", overview.entries[0].Size)
	}
	if overview.entries[1].Size != appsSize {
		t.Fatalf("expected the Applications row to keep %d, got %d", appsSize, overview.entries[1].Size)
	}
	if cmd == nil || overview.overviewScanningSet[home] == nil {
		t.Fatalf("expected going back to schedule the Home row measurement")
	}
	if overview.scanning {
		t.Fatalf("expected no directory scan of / when returning to the overview")
	}
}

// The no-argument invocation is the overview scan. Flipping that routing used to
// be invisible: every Go and CLI JSON test passed with the overview branch
// disabled, because the CLI cases all pass an explicit directory.
func TestResolveScanTargetRouting(t *testing.T) {
	cases := []struct {
		name         string
		envPath      string
		args         []string
		wantOverview bool
		wantPath     string
	}{
		{name: "no target is the overview scan", wantOverview: true, wantPath: "/"},
		{name: "explicit arg is a directory scan", args: []string{"/tmp"}, wantPath: "/tmp"},
		{name: "env target is a directory scan", envPath: "/tmp", wantPath: "/tmp"},
		{name: "env target wins over args", envPath: "/tmp", args: []string{"/var"}, wantPath: "/tmp"},
		{name: "relative arg resolves to absolute", args: []string{"."}, wantPath: mustAbs(t, ".")},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			path, isOverview, err := resolveScanTarget(tc.envPath, tc.args)
			if err != nil {
				t.Fatalf("resolveScanTarget: %v", err)
			}
			if isOverview != tc.wantOverview {
				t.Errorf("isOverview = %v, want %v", isOverview, tc.wantOverview)
			}
			if path != tc.wantPath {
				t.Errorf("path = %q, want %q", path, tc.wantPath)
			}
		})
	}
}

func mustAbs(t *testing.T, path string) string {
	t.Helper()
	abs, err := filepath.Abs(path)
	if err != nil {
		t.Fatalf("filepath.Abs(%q): %v", path, err)
	}
	return abs
}

func TestLiveScanKeepsUnavailableDirectoryAndPartialTotal(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}
	home := scanHome(t)
	t.Setenv("HOME", home)
	root := filepath.Join(home, "root")
	locked := filepath.Join(root, "locked")
	writeFileWithSize(t, filepath.Join(root, "readable"), 4096)
	writeFileWithSize(t, filepath.Join(locked, "hidden"), 1<<20)
	if err := os.Chmod(locked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })
	m := newModel(root, false)
	msg := runScanResultCmd(t, m.scanFreshCmd(root))
	if msg.err != nil || msg.result.State != scanPartial || msg.result.TotalSize != 4096 {
		t.Fatalf("live scan lost partial result: %+v", msg)
	}
	for _, entry := range msg.result.Entries {
		if entry.Path == locked {
			if entry.State != scanUnavailable || entry.Size != 0 {
				t.Fatalf("unavailable entry: %+v", entry)
			}
			return
		}
	}
	t.Fatal("live scan omitted unreadable directory")
}

func TestPartialScanViewRetainsUnavailableEntries(t *testing.T) {
	root := filepath.Join(t.TempDir(), "root")
	locked := filepath.Join(root, "locked")
	result := scanResult{
		State: scanPartial, TotalSize: 4096, TotalFiles: 1,
		Entries: []dirEntry{
			{Name: "readable", Path: filepath.Join(root, "readable"), Size: 4096},
			{Name: "locked", Path: locked, IsDir: true, State: scanUnavailable},
		},
	}
	m := model{path: root, width: 80, height: 24, cache: make(map[string]historyEntry), overviewSizeCache: map[string]int64{root: 1 << 20}}
	m.finishLiveScan(result)
	if len(m.entries) != 2 || m.scanState != scanPartial || m.overviewSizeCache[root] != 1<<20 {
		t.Fatalf("completion lost partial state or published incomplete snapshot: %+v", m)
	}
	view := m.View().Content
	if !strings.Contains(view, "locked") || !strings.Contains(view, "unknown") || !strings.Contains(view, humanizeBytes(4096)+"+") {
		t.Fatalf("partial view must retain unknown row and mark total: %s", view)
	}
	saved := snapshotFromModel(m)
	if saved.State != scanPartial || m.cache[root].State != scanPartial {
		t.Fatalf("navigation discarded coverage: %+v", saved)
	}
	m.multiSelected = map[string]bool{locked: true}
	m.deleteTarget = &m.entries[1]
	m.deleteConfirm = true
	if !strings.Contains(m.View().Content, "locked, unknown") {
		t.Fatalf("confirmation pretended size was zero: %s", m.View().Content)
	}
}

func TestPartialScanCoverageSurvivesEntryLimit(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}
	home := scanHome(t)
	t.Setenv("HOME", home)
	root := filepath.Join(home, "root")
	locked := filepath.Join(root, "locked")
	writeFileWithSize(t, filepath.Join(locked, "hidden"), 1<<20)
	for i := range maxEntries {
		writeFileWithSize(t, filepath.Join(root, fmt.Sprintf("readable-%02d", i)), 4096)
	}
	if err := os.Chmod(locked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })
	m := newModel(root, false)
	msg := runScanResultCmd(t, m.scanFreshCmd(root))
	if msg.err != nil || msg.result.State != scanPartial || msg.result.TotalSize != int64(maxEntries*4096) || len(msg.result.Entries) != maxEntries+1 {
		t.Fatalf("live listing lost entries or aggregate coverage: %+v", msg)
	}
	// Recursive summaries still retain only the largest rows, while carrying
	// aggregate coverage for the unavailable entries they leave out.
	summary, err := scanPathConcurrent(context.Background(), root, m.filesScanned, m.dirsScanned, m.bytesScanned, m.currentPath)
	if err != nil || summary.State != scanPartial || summary.TotalSize != msg.result.TotalSize || len(summary.Entries) != maxEntries {
		t.Fatalf("bounded summary lost aggregate coverage: %+v, %v", summary, err)
	}
	for _, entry := range summary.Entries {
		if entry.Path == locked {
			t.Fatal("unknown entry displaced a larger measured entry")
		}
	}
	document := performDirectoryScanForJSON(root)
	if document.ScanStatus != scanPartial || document.TotalSize != msg.result.TotalSize || len(document.Entries) != maxEntries+1 {
		t.Fatalf("JSON lost complete listing or aggregate coverage: %+v", document)
	}
	for _, entry := range document.Entries {
		if entry.Path == locked && entry.ScanStatus == scanUnavailable {
			return
		}
	}
	t.Fatal("JSON omitted unavailable entry")
}

func TestPartialNavigationRefreshRecoversCoverage(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}
	home := scanHome(t)
	t.Setenv("HOME", home)
	root := filepath.Join(home, "root")
	readable := filepath.Join(root, "readable")
	locked := filepath.Join(root, "locked")
	writeFileWithSize(t, filepath.Join(readable, "file"), 4096)
	writeFileWithSize(t, filepath.Join(locked, "hidden"), 1<<20)
	if err := os.Chmod(locked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })
	m := newModel(root, false)
	updated, _ := m.Update(runScanResultCmd(t, m.scanFreshCmd(root)))
	m = updated.(model)
	if m.scanState != scanPartial || len(m.entries) != 2 {
		t.Fatalf("initial scan did not exercise missing coverage: %+v", m.entries)
	}
	m.selectEntryPath(readable)
	updated, cmd := m.enterSelectedDir()
	m = updated.(model)
	updated, _ = m.Update(runScanResultCmd(t, cmd))
	m = updated.(model)
	if m.path != readable || m.scanState != scanComplete {
		t.Fatalf("drill-down retained parent coverage: path=%s state=%s", m.path, m.scanState)
	}
	if err := os.Chmod(locked, 0o755); err != nil {
		t.Fatal(err)
	}
	// A permission denial is not retried on navigation; only an explicit
	// refresh picks up the changed access.
	updated, cmd = m.goBack()
	m = updated.(model)
	if m.path != root || m.scanState != scanPartial || m.scanning || cmd != nil {
		t.Fatalf("return lost partial history or rescanned a denied folder: path=%s state=%s scanning=%t", m.path, m.scanState, m.scanning)
	}
	updated, cmd = m.updateKey(tea.KeyPressMsg{Code: 'r', Text: "r"})
	m = updated.(model)
	updated, _ = m.Update(runScanResultCmd(t, cmd))
	m = updated.(model)
	if m.scanState != scanComplete || m.scanning || m.totalSize != 4096+(1<<20) || m.cache[root].NeedsRefresh || strings.Contains(m.View().Content, "unknown") {
		t.Fatalf("refresh did not recover authoritative coverage: state=%s total=%d scanning=%t\n%s", m.scanState, m.totalSize, m.scanning, m.View().Content)
	}
}

func TestOverviewPartialMeasurementKeepsBytesAndUnknownRows(t *testing.T) {
	root := t.TempDir()
	m := model{path: "/", isOverview: true, width: 80, height: 24, entries: []dirEntry{{Name: "Unavailable", Path: root, IsDir: true, Size: -1}}}
	updated, _ := m.Update(overviewSizeMsg{Path: root, Err: os.ErrPermission})
	m = updated.(model)
	if m.entries[0].State != scanUnavailable || !strings.Contains(m.View().Content, "unknown") {
		t.Fatalf("overview hid failed measurement: %+v\n%s", m.entries, m.View().Content)
	}
	updated, _ = m.Update(overviewSizeMsg{Path: root, Size: 4096, Err: os.ErrPermission})
	m = updated.(model)
	if m.totalSize != 4096 || m.entries[0].State != scanPartial || !strings.Contains(m.View().Content, humanizeBytes(4096)+"+") {
		t.Fatalf("overview discarded partial bytes: %+v\n%s", m.entries, m.View().Content)
	}
}

func TestOverviewPercentagesCountCoveredRowsOnce(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	library := filepath.Join(home, "Library")
	docker := filepath.Join(library, "Containers", "com.docker.docker", "Data")
	m := model{path: "/", isOverview: true, width: 100, height: 24, scanState: scanComplete, entries: []dirEntry{
		{Name: "Home", Path: home, IsDir: true, Size: 300, State: scanComplete},
		{Name: "User Library", Path: library, IsDir: true, Size: 200, State: scanComplete},
		{Name: "Docker Data", Path: docker, IsDir: true, Size: -1},
	}}
	updated, _ := m.Update(overviewSizeMsg{Path: docker, Size: 50})
	m = updated.(model)
	// Docker Data sits inside User Library, so it must not inflate the base
	// the percentages are taken over (same rule as the JSON total_size).
	if m.totalSize != 500 {
		t.Fatalf("overview total = %d, want 500", m.totalSize)
	}
	if view := m.View().Content; !strings.Contains(view, "60.0%") || !strings.Contains(view, "10.0%") {
		t.Fatalf("overview percentages not taken over 500 bytes:\n%s", view)
	}
}

func TestOverviewMeasurementFailureStatus(t *testing.T) {
	for _, tc := range []struct {
		name   string
		size   int64
		err    error
		prefix string
		reason string
		state  scanState
	}{
		{"partial permission", 4096, os.ErrPermission, "Partial size", "access denied", scanPartial},
		{"unavailable permission", 0, os.ErrPermission, "Size unavailable", "access denied", scanUnavailable},
		{"partial timeout", 4096, context.DeadlineExceeded, "Partial size", "timed out", scanPartial},
		{"unavailable timeout", 0, context.DeadlineExceeded, "Size unavailable", "timed out", scanUnavailable},
		{"cancelled", 0, context.Canceled, "Size unavailable", "cancelled", scanUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := filepath.Join(t.TempDir(), "Library", "Developer", "CoreSimulator", "Devices")
			pending := filepath.Join(root, "pending")
			m := model{
				path: "/", isOverview: true, width: 80, height: 24,
				entries: []dirEntry{
					{Name: "Xcode Simulators", Path: root, IsDir: true, Size: -1},
					{Name: "Pending", Path: pending, IsDir: true, Size: -1},
				},
				overviewScanningSet: map[string]*scanPublication{pending: {}},
			}
			wrapped := fmt.Errorf("du incomplete for %s: %w", root, tc.err)
			updated, _ := m.Update(overviewSizeMsg{Path: root, Size: tc.size, Err: wrapped})
			m = updated.(model)
			if !strings.HasPrefix(m.status, tc.prefix) || !strings.Contains(m.status, tc.reason) ||
				strings.Count(m.status, "Xcode Simulators") != 1 || strings.Contains(m.status, root) {
				t.Fatalf("misleading or repetitive measurement status: %q", m.status)
			}
			if m.entries[0].Size != tc.size || m.entries[0].State != tc.state || m.totalSize != tc.size || !m.overviewScanning {
				t.Fatalf("status changed measurement coverage or stopped later work: %+v", m)
			}
			view := m.View().Content
			if !strings.Contains(view, tc.reason) {
				t.Fatalf("measurement reason is absent from view: %s", view)
			}
			for line := range strings.SplitSeq(view, "\n") {
				if strings.Contains(line, tc.prefix) && ansi.StringWidth(line) > m.width {
					t.Fatalf("measurement status overflows %d columns: %q", m.width, line)
				}
			}
		})
	}
}

func TestSelectionAndConfirmationPreserveMeasurementCoverage(t *testing.T) {
	for _, tc := range []struct {
		name  string
		size  int64
		state scanState
		label string
	}{
		{name: "partial", size: 2048, state: scanPartial, label: humanizeBytes(2048) + "+"},
		{name: "complete", size: 2048, label: humanizeBytes(2048)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			m := model{path: root, width: 100, height: 24, entries: []dirEntry{
				{Name: "target", Path: filepath.Join(root, "target"), Size: tc.size, State: tc.state},
				{Name: "readable", Path: filepath.Join(root, "readable"), Size: 4096},
			}}
			updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace})
			m = updated.(model)
			if m.status != "1 selected, "+tc.label {
				t.Fatalf("selection lost coverage: %q", m.status)
			}
			updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
			m = updated.(model)
			if !strings.Contains(m.View().Content, "target, "+tc.label) {
				t.Fatalf("confirmation disagrees with selection: %s", m.View().Content)
			}
			updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyEsc})
			m = updated.(model)
			m.selected = 1
			updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace})
			m = updated.(model)
			label := humanizeBytes(4096 + tc.size)
			if tc.state != scanComplete {
				label += "+"
			}
			if m.status != "2 selected, "+label {
				t.Fatalf("mixed selection lost coverage: %q", m.status)
			}
			updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
			m = updated.(model)
			if !strings.Contains(m.View().Content, "2 items, "+label) {
				t.Fatalf("mixed confirmation disagrees with selection: %s", m.View().Content)
			}
		})
	}
}

func TestAnalyzeJSONReportsPartialCoverageAndUnavailableSizes(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}
	home := t.TempDir()
	t.Setenv("HOME", home)
	root := filepath.Join(home, "root")
	locked := filepath.Join(root, "locked")
	writeFileWithSize(t, filepath.Join(root, "readable"), 4096)
	writeFileWithSize(t, filepath.Join(locked, "hidden"), 1<<20)
	if err := os.Chmod(locked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })
	for _, overview := range []bool{false, true} {
		t.Run(fmt.Sprintf("overview=%t", overview), func(t *testing.T) {
			var result jsonOutput
			if overview {
				result = performOverviewScanForJSONWithEntries(root, nil, []dirEntry{{Name: "locked", Path: locked, IsDir: true, Size: -1}, {Name: "root", Path: root, IsDir: true, Size: -1}})
			} else {
				result = performDirectoryScanForJSON(root)
			}
			data, err := json.Marshal(result)
			if err != nil {
				t.Fatal(err)
			}
			var document struct {
				ScanStatus string `json:"scan_status"`
				TotalSize  int64  `json:"total_size"`
				Entries    []struct {
					Path       string `json:"path"`
					Size       int64  `json:"size"`
					ScanStatus string `json:"scan_status"`
				} `json:"entries"`
			}
			if err := json.Unmarshal(data, &document); err != nil {
				t.Fatal(err)
			}
			if document.ScanStatus != "partial" || document.TotalSize < 4096 {
				t.Fatalf("JSON lost coverage or bytes: %s", data)
			}
			for _, entry := range document.Entries {
				if entry.Path == locked {
					if entry.ScanStatus != "unavailable" || entry.Size != 0 {
						t.Fatalf("JSON fabricated unknown size: %s", data)
					}
					return
				}
			}
			t.Fatalf("JSON omitted unavailable entry: %s", data)
		})
	}
}

func TestDeniedFolderPartialIsServedFromDiskCacheOnRevisit(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}
	home := scanHome(t)
	t.Setenv("HOME", home)
	root := filepath.Join(home, "root")
	locked := filepath.Join(root, "locked")
	writeFileWithSize(t, filepath.Join(root, "readable"), 4096)
	writeFileWithSize(t, filepath.Join(locked, "hidden"), 1<<20)
	if err := os.Chmod(locked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })

	first := newModel(root, false)
	// The live scan completes through finishLiveScan, which owns the disk write.
	first.finishLiveScan(runScanResultCmd(t, first.scanCmd(root)).result)
	if first.scanState != scanPartial || snapshotFromModel(first).NeedsRefresh || first.cache[root].NeedsRefresh {
		t.Fatalf("denial-only partial forced a refresh: state=%s", first.scanState)
	}
	// finishLiveScan writes the disk cache in the background.
	deadline := time.Now().Add(2 * time.Second)
	for {
		if _, err := loadCacheFromDisk(root); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("denial-only partial was never written to the disk cache")
		}
		time.Sleep(10 * time.Millisecond)
	}

	for visit := 1; visit <= 2; visit++ {
		m := newModel(root, false)
		msg, ok := m.scanCmd(root)().(scanResultMsg)
		if !ok || msg.stale || msg.err != nil {
			t.Fatalf("visit %d rescanned instead of using the disk cache: %T %+v", visit, msg, msg)
		}
		updated, cmd := m.Update(msg)
		m = updated.(model)
		if cmd != nil || m.scanning || m.scanState != scanPartial || !strings.Contains(m.View().Content, humanizeBytes(4096)+"+") {
			t.Fatalf("visit %d lost partial state or refreshed: state=%s scanning=%t\n%s", visit, m.scanState, m.scanning, m.View().Content)
		}
	}
}

func TestTransientPartialIsNotCachedAndDenialOnlyPartialIs(t *testing.T) {
	var mixedFailures scanFailures
	mixedFailures.record(os.ErrPermission)
	mixedFailures.record(syscall.EDEADLK)

	for _, tc := range []struct {
		name      string
		stderr    string
		walkerErr error
		transient bool
	}{
		{name: "permission denied", stderr: "du: /x/locked: Permission denied", walkerErr: os.ErrPermission},
		{name: "operation not permitted", stderr: "du: /x/Mail: Operation not permitted", walkerErr: syscall.EPERM},
		{name: "io error", stderr: "du: /x/disk: Input/output error", walkerErr: syscall.EIO, transient: true},
		{name: "dataless directory", stderr: "du: /x/placeholder: Resource deadlock avoided", walkerErr: syscall.EDEADLK, transient: true},
		{name: "mixed failures", stderr: "du: /x/locked: Permission denied\ndu: /x/placeholder: Resource deadlock avoided", walkerErr: mixedFailures.err(), transient: true},
		{name: "no diagnostic", walkerErr: errors.New("unknown failure"), transient: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			root := filepath.Join(home, "root")
			folded := filepath.Join(root, "node_modules")
			writeFileWithSize(t, filepath.Join(folded, "file"), 1)
			stubDir := t.TempDir()
			script := fmt.Sprintf("#!/bin/sh\nprintf '8\\tpartial\\n'\nprintf '%%s\\n' '%s' >&2\nexit 1\n", tc.stderr)
			if err := os.WriteFile(filepath.Join(stubDir, "du"), []byte(script), 0o755); err != nil {
				t.Fatal(err)
			}
			t.Setenv("PATH", stubDir)
			useDuStub(t, filepath.Join(stubDir, "du"))
			originalSpotlight := spotlightQueryRunner
			spotlightQueryRunner = func(context.Context, string, string) ([]byte, error) { return nil, errors.New("no Spotlight here") }
			t.Cleanup(func() { spotlightQueryRunner = originalSpotlight })

			previous := foldedDirSizeFn
			foldedDirSizeFn = func(context.Context, string, *scanLimiter, *int64, *int64, *int64, *atomic.Value) (foldedDirResult, error) {
				return foldedDirResult{size: 8192}, tc.walkerErr
			}
			t.Cleanup(func() { foldedDirSizeFn = previous })

			var files, dirs, bytes int64
			current := &atomic.Value{}
			current.Store("")
			result, err := scanPathConcurrentWithOptions(context.Background(), root, &files, &dirs, &bytes, current, false, 0)
			if err != nil {
				t.Fatal(err)
			}
			if result.State != scanPartial || result.TotalSize != 8192 {
				t.Fatalf("partial folded walk result lost: state=%s size=%d", result.State, result.TotalSize)
			}
			if err := saveCacheToDisk(root, result); err != nil {
				t.Fatal(err)
			}
			cached, cacheErr := loadCacheFromDisk(root)
			if tc.transient && cacheErr == nil {
				t.Fatalf("transient partial was cached: %+v", cached)
			}
			if !tc.transient && (cacheErr != nil || cached.State != scanPartial) {
				t.Fatalf("denial-only partial was not cached as partial: %+v, %v", cached, cacheErr)
			}
			if got := historyEntryFromScanResult(root, result, historyEntry{}, false).NeedsRefresh; got != tc.transient {
				t.Fatalf("history NeedsRefresh = %t, want %t", got, tc.transient)
			}
			m := model{path: root, cache: make(map[string]historyEntry)}
			m.finishLiveScan(result)
			if got := snapshotFromModel(m).NeedsRefresh; got != tc.transient {
				t.Fatalf("revisit NeedsRefresh = %t, want %t", got, tc.transient)
			}

			size, measureErr := measureOverviewSize(context.Background(), folded)
			if size != 8192 || measureErr == nil {
				t.Fatalf("overview lost partial du bytes: %d, %v", size, measureErr)
			}
			stored, state, storeErr := loadStoredOverviewMeasurement(folded)
			if tc.transient && storeErr == nil {
				t.Fatalf("transient overview measurement was stored: %d", stored)
			}
			if !tc.transient && (storeErr != nil || stored != 8192 || state != scanPartial) {
				t.Fatalf("denial-only overview measurement not stored as partial: %d, %s, %v", stored, state, storeErr)
			}
		})
	}
}

func TestPreviousSchemaCacheEntryIsRejected(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	target := filepath.Join(home, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatal(err)
	}
	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatal(err)
	}
	file, err := os.Create(cachePath)
	if err != nil {
		t.Fatal(err)
	}
	// Schema 4 wrote no scan state, so its entries would all read as complete.
	old := cacheEntry{TotalSize: 4096, TotalFiles: 1, ModTime: time.Now(), ScanTime: time.Now(), SchemaVersion: 4}
	if err := gob.NewEncoder(file).Encode(old); err != nil {
		file.Close() //nolint:errcheck
		t.Fatal(err)
	}
	file.Close() //nolint:errcheck
	if entry, err := loadCacheFromDisk(target); err == nil {
		t.Fatalf("schema 4 entry was accepted: %+v", entry)
	}
	if _, err := os.Stat(cachePath); !os.IsNotExist(err) {
		t.Fatalf("schema 4 entry was kept, stat err: %v", err)
	}
}

func TestCacheSchemaSevenFromBeforeCloneDeduplicationIsRejected(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	target := filepath.Join(home, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatal(err)
	}
	cachePath, err := getCachePath(target)
	if err != nil {
		t.Fatal(err)
	}
	file, err := os.Create(cachePath)
	if err != nil {
		t.Fatal(err)
	}
	// Schema 7 totals can still hold every APFS clone in full.
	old := cacheEntry{TotalSize: 1 << 30, TotalFiles: 3, ModTime: time.Now(), ScanTime: time.Now(), SchemaVersion: 7}
	if err := gob.NewEncoder(file).Encode(old); err != nil {
		file.Close() //nolint:errcheck
		t.Fatal(err)
	}
	file.Close() //nolint:errcheck
	if entry, err := loadCacheFromDisk(target); err == nil {
		t.Fatalf("schema 7 entry was accepted: %+v", entry)
	}
}

func TestUnavailableEntryCannotBeSelectedForDeletion(t *testing.T) {
	root := t.TempDir()
	locked := filepath.Join(root, "locked")
	readable := filepath.Join(root, "readable")
	m := model{path: root, width: 100, height: 24, entries: []dirEntry{
		{Name: "locked", Path: locked, IsDir: true, State: scanUnavailable},
		{Name: "readable", Path: readable, Size: 4096},
	}}
	updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace})
	m = updated.(model)
	if len(m.multiSelected) != 0 || !strings.Contains(m.View().Content, "locked") {
		t.Fatalf("unavailable entry was selected or hidden: %v", m.multiSelected)
	}
	updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
	m = updated.(model)
	if m.deleteConfirm || m.deleteTarget != nil {
		t.Fatalf("unavailable entry reached delete confirmation: %+v", m.deleteTarget)
	}
	m.selected = 1
	updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace})
	m = updated.(model)
	m.selected = 0
	updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace})
	m = updated.(model)
	if len(m.multiSelected) != 1 || !m.multiSelected[readable] {
		t.Fatalf("multi-select took the unavailable entry: %v", m.multiSelected)
	}
	updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
	m = updated.(model)
	if !m.deleteConfirm || m.deleteTarget == nil || m.deleteTarget.Path != readable {
		t.Fatalf("readable selection lost its confirmation: %+v", m.deleteTarget)
	}
}

func TestOldSchemaSizesAreRejectedByEveryLoader(t *testing.T) {
	for _, loader := range []string{"fresh", "stale", "overview-gob", "overview-json"} {
		for _, version := range []int{5, 6, cacheSchemaVersion} {
			t.Run(fmt.Sprintf("%s/schema%d", loader, version), func(t *testing.T) {
				home := t.TempDir()
				t.Setenv("HOME", home)
				resetOverviewSnapshotForTest()
				t.Cleanup(resetOverviewSnapshotForTest)
				target := filepath.Join(home, "target")
				if err := os.MkdirAll(target, 0o755); err != nil {
					t.Fatal(err)
				}
				if loader == "overview-json" {
					path, err := getOverviewSizeStorePath()
					if err != nil {
						t.Fatal(err)
					}
					data, err := json.Marshal(map[string]overviewSizeSnapshot{target: {Size: 4096, Updated: time.Now(), SchemaVersion: version}})
					if err != nil {
						t.Fatal(err)
					}
					if err := os.WriteFile(path, data, 0o600); err != nil {
						t.Fatal(err)
					}
				} else {
					path, err := getCachePath(target)
					if err != nil {
						t.Fatal(err)
					}
					file, err := os.Create(path)
					if err != nil {
						t.Fatal(err)
					}
					directory, err := readDirectoryVersion(target)
					if err != nil {
						t.Fatal(err)
					}
					entry := cacheEntry{TotalSize: 4096, TotalFiles: 1, DirectoryID: directory.directoryIdentity, ModTime: directory.ModTime, ScanTime: time.Now(), SchemaVersion: version}
					err = gob.NewEncoder(file).Encode(entry)
					_ = file.Close()
					if err != nil {
						t.Fatal(err)
					}
				}
				var err error
				switch loader {
				case "fresh":
					_, err = loadCacheFromDisk(target)
				case "stale":
					_, err = loadStaleCacheFromDisk(target)
				case "overview-gob":
					_, _, err = loadOverviewCachedMeasurement(target)
				case "overview-json":
					_, _, err = loadStoredOverviewMeasurement(target)
				}
				if version <= 6 && err == nil {
					t.Fatalf("schema %d stale sizes were accepted", version)
				}
				if version > 6 && err != nil {
					t.Fatalf("current schema rejected: %v", err)
				}
			})
		}
	}
}

func TestOverviewScanRefillsOnlyAvailableSlots(t *testing.T) {
	m := model{path: "/", isOverview: true}
	for i := range maxConcurrentOverview * 3 {
		m.entries = append(m.entries, dirEntry{Path: fmt.Sprintf("/fixture/%d", i), Size: -1})
	}
	t.Cleanup(func() {
		for _, publication := range m.overviewScanningSet {
			publication.cancel()
		}
	})
	if m.scheduleOverviewScans() == nil || len(m.overviewScanningSet) != maxConcurrentOverview {
		t.Fatal("initial scan did not fill the overview budget")
	}
	if m.scheduleOverviewScans() != nil || !m.overviewScanning || len(m.overviewScanningSet) != maxConcurrentOverview {
		t.Fatal("full overview budget must keep active scans without dispatching more")
	}
	completed := m.entries[0].Path
	m.entries[0].Size = 1
	m.overviewScanningSet[completed].cancel()
	delete(m.overviewScanningSet, completed)
	if m.scheduleOverviewScans() == nil || len(m.overviewScanningSet) != maxConcurrentOverview {
		t.Fatal("one completion must refill exactly one slot")
	}
}

// countTickMsgs runs cmd and every command it batches, counting the tick
// loops it would start. Scan commands for missing fixture paths return fast.
func countTickMsgs(t *testing.T, cmd tea.Cmd) int {
	t.Helper()
	if cmd == nil {
		return 0
	}
	switch msg := cmd().(type) {
	case tickMsg:
		return 1
	case tea.BatchMsg:
		total := 0
		for _, sub := range msg {
			total += countTickMsgs(t, sub)
		}
		return total
	default:
		return 0
	}
}

func TestOverviewRefillsKeepOneTickLoop(t *testing.T) {
	m := model{path: "/", isOverview: true}
	for i := range maxConcurrentOverview + 4 {
		m.entries = append(m.entries, dirEntry{Path: fmt.Sprintf("/nonexistent-mole-fixture/%d", i), Size: -1})
	}
	t.Cleanup(func() { m.cancelOverviewScans(nil) })
	if got := countTickMsgs(t, m.scheduleOverviewScans()); got != 1 {
		t.Fatalf("initial dispatch started %d tick loops, want 1", got)
	}
	// Each completion refills one slot. The running loop keeps the spinner
	// moving, so a refill that also armed a loop would speed it up per row.
	for i := range 4 {
		completed := m.entries[i].Path
		m.entries[i].Size = 1
		m.overviewScanningSet[completed].cancel()
		delete(m.overviewScanningSet, completed)
		if got := countTickMsgs(t, m.scheduleOverviewScans()); got != 0 {
			t.Fatalf("refill %d started %d extra tick loops", i+1, got)
		}
	}
}

// Inspect dispatch without running scan, snapshot, or deletion commands. The
// positive control below pins Bubble Tea's tick and batch command identities.
func scheduledTickCount(t *testing.T, cmd tea.Cmd) int {
	t.Helper()
	if cmd == nil {
		return 0
	}
	name := runtime.FuncForPC(reflect.ValueOf(cmd).Pointer()).Name()
	if strings.Contains(name, ".Tick.") {
		return 1
	}
	if strings.Contains(name, ".compactCmds[") {
		batch, ok := cmd().(tea.BatchMsg)
		if !ok {
			t.Fatalf("batch command returned an unexpected message: %s", name)
		}
		count := 0
		for _, sub := range batch {
			count += scheduledTickCount(t, sub)
		}
		return count
	}
	return 0
}

func newTickLoopTestModel(t *testing.T, overview bool) model {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	m := newModel(filepath.Join(t.TempDir(), "missing"), false)
	m.isOverview = overview
	if overview {
		m.path = "/"
	}
	m.scanning = !overview
	for i := range maxConcurrentOverview + 3 {
		m.entries = append(m.entries, dirEntry{
			Name: fmt.Sprintf("fixture-%d", i), Path: filepath.Join(os.Getenv("HOME"), fmt.Sprintf("missing-%d", i)),
			IsDir: true, Size: -1,
		})
	}
	return m
}

func TestTickLoopEntrypoints(t *testing.T) {
	if got := scheduledTickCount(t, tea.Batch(tickCmd(), tea.Batch(tickCmd(), nil))); got != 2 {
		t.Fatalf("tick counter positive control = %d, want 2", got)
	}

	for _, overview := range []bool{false, true} {
		t.Run(fmt.Sprintf("init overview=%t", overview), func(t *testing.T) {
			m := newTickLoopTestModel(t, overview)
			defer func() { m.cancelOverviewScans(nil); m.cancelBackgroundCacheWrites(nil) }()
			msg := m.Init()()
			var cmd tea.Cmd
			if batch, ok := msg.(tea.BatchMsg); ok {
				cmd = tea.Batch(batch...)
			} else {
				updated, next := m.Update(msg)
				m, cmd = updated.(model), next
			}
			if got := scheduledTickCount(t, cmd); got != 1 || !m.tickRunning {
				t.Fatalf("initial ticks=%d, retained running=%t; want one retained loop", got, m.tickRunning)
			}
			if overview {
				path := m.entries[0].Path
				updated, refill := m.Update(overviewSizeMsg{Path: path, Size: 1, publication: m.overviewScanningSet[path]})
				m = updated.(model)
				if got := scheduledTickCount(t, refill); got != 0 {
					t.Fatalf("completion before the first tick added %d loops", got)
				}
			}
		})
	}

	cases := []struct {
		name  string
		setup func(*model)
		msg   tea.Msg
	}{
		{"overview refresh", func(m *model) { m.isOverview, m.path = true, "/" }, tea.KeyPressMsg{Code: 'r', Text: "r"}},
		{"directory refresh", func(m *model) {}, tea.KeyPressMsg{Code: 'r', Text: "r"}},
		{"return to pending overview", func(m *model) {}, tea.KeyPressMsg{Code: tea.KeyEsc}},
		{"return to full overview", func(m *model) {
			m.isOverview, m.path = true, "/"
			m.scheduleOverviewScans()
			m.isOverview, m.path = false, "/fixture"
		}, tea.KeyPressMsg{Code: tea.KeyEsc}},
		{"history overview", func(m *model) {
			m.isOverview, m.path = true, "/"
			m.scheduleOverviewScans()
			m.history = []historyEntry{{Path: "/", IsOverview: true, Entries: m.entries}}
			m.isOverview, m.path = false, "/fixture"
		}, tea.KeyPressMsg{Code: 'b', Text: "b"}},
		{"stale history", func(m *model) {
			m.history = []historyEntry{{Path: "/fixture/parent", NeedsRefresh: true}}
		}, tea.KeyPressMsg{Code: 'b', Text: "b"}},
		{"enter directory", func(m *model) {}, tea.KeyPressMsg{Code: tea.KeyEnter}},
		{"enter stale directory", func(m *model) {
			m.cache[m.entries[0].Path] = historyEntry{NeedsRefresh: true}
		}, tea.KeyPressMsg{Code: tea.KeyEnter}},
		{"stale scan result", func(m *model) { m.liveScanID, m.path = 1, "/fixture" }, scanResultMsg{id: 1, path: "/fixture", stale: true}},
		{"single delete", func(m *model) {
			m.deleteConfirm, m.deleteTarget = true, &m.entries[0]
		}, tea.KeyPressMsg{Code: tea.KeyEnter}},
		{"batch delete", func(m *model) {
			m.deleteConfirm = true
			m.multiSelected = map[string]bool{m.entries[0].Path: true, m.entries[1].Path: true}
		}, tea.KeyPressMsg{Code: tea.KeyEnter}},
		{"scan after delete", func(m *model) { m.deleting = true }, deleteProgressMsg{done: true, path: "/fixture/removed"}},
	}
	for _, tc := range cases {
		for _, running := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s running=%t", tc.name, running), func(t *testing.T) {
				m := newTickLoopTestModel(t, false)
				m.width, m.height = 100, 24
				defer func() { m.cancelOverviewScans(nil); m.cancelBackgroundCacheWrites(nil) }()
				tc.setup(&m)
				m.tickRunning = running
				updated, cmd := m.Update(tc.msg)
				m = updated.(model)
				want := 1
				if running {
					want = 0
				}
				if got := scheduledTickCount(t, cmd); got != want || !m.tickRunning {
					t.Fatalf("new ticks=%d, running=%t; want %d new ticks and running=true", got, m.tickRunning, want)
				}
			})
		}
	}
}

func TestTickLoopStopsAndRestarts(t *testing.T) {
	m := newTickLoopTestModel(t, false)
	m.tickRunning = true
	updated, cmd := m.Update(tickMsg{})
	m = updated.(model)
	if got := scheduledTickCount(t, cmd); got != 1 || !m.tickRunning || m.spinner != 1 {
		t.Fatalf("active tick: next=%d running=%t spinner=%d", got, m.tickRunning, m.spinner)
	}
	m.scanning = false
	updated, cmd = m.Update(tickMsg{})
	m = updated.(model)
	if cmd != nil || m.tickRunning || m.spinner != 1 {
		t.Fatal("idle tick must stop without advancing the spinner")
	}
	updated, cmd = m.Update(tea.KeyPressMsg{Code: 'r', Text: "r"})
	m = updated.(model)
	if got := scheduledTickCount(t, cmd); got != 1 || !m.tickRunning {
		t.Fatalf("restart: new ticks=%d running=%t; want one running loop", got, m.tickRunning)
	}
	updated, cmd = m.Update(tea.KeyPressMsg{Code: 'r', Text: "r"})
	m = updated.(model)
	if got := scheduledTickCount(t, cmd); got != 0 || !m.tickRunning {
		t.Fatalf("repeated refresh: extra ticks=%d running=%t", got, m.tickRunning)
	}
}

func TestSwitchToOverviewKeepsFullBudgetScanning(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	m := model{path: "/", isOverview: true}
	for i := range maxConcurrentOverview {
		m.entries = append(m.entries, dirEntry{Path: fmt.Sprintf("/fixture/%d", i), Size: -1})
	}
	m.scheduleOverviewScans()
	t.Cleanup(func() { m.cancelOverviewScans(nil) })
	if len(m.overviewScanningSet) != maxConcurrentOverview {
		t.Fatal("fixture must fill the overview scan budget")
	}
	m.isOverview = false
	m.path = t.TempDir()
	m.status = "Ready"
	if m.switchToOverviewMode() == nil || !m.overviewScanning || m.status == "Ready" {
		t.Fatal("returning to an active overview must retain its scanning status")
	}
	if len(m.overviewScanningSet) != maxConcurrentOverview {
		t.Fatal("returning to an active overview must not dispatch excess scans")
	}
}

func TestGoBackToOverviewRestartsFullBudgetTick(t *testing.T) {
	m := model{path: "/", isOverview: true}
	for i := range maxConcurrentOverview * 2 {
		m.entries = append(m.entries, dirEntry{Path: fmt.Sprintf("/fixture/%d", i), Size: -1})
	}
	m.scheduleOverviewScans()
	t.Cleanup(func() { m.cancelOverviewScans(nil) })
	m.history = []historyEntry{{Path: "/", IsOverview: true, Entries: m.entries}}
	m.isOverview = false
	m.path = "/fixture/completed"
	m.status = "Loaded folder"
	m.scanning = false
	stopped, cmd := m.Update(tickMsg{})
	if cmd != nil {
		t.Fatal("completed drill-down must stop its tick chain")
	}
	m = stopped.(model)
	updated, cmd := m.goBack()
	got := updated.(model)
	if cmd == nil || !got.overviewScanning || got.status == "Loaded folder" {
		t.Fatal("history return must restore the active overview status and tick")
	}
	if _, ok := cmd().(tickMsg); !ok {
		t.Fatal("history return must restart animation without dispatching more scans")
	}
	if len(got.overviewScanningSet) != maxConcurrentOverview {
		t.Fatal("history return exceeded the overview concurrency budget")
	}
}

func TestGoBackToOverviewKeepsSizesMeasuredMeanwhile(t *testing.T) {
	m := newModel("/", true)
	m.entries = []dirEntry{
		{Name: "Opened", Path: "/fixture/opened", Size: -1, IsDir: true},
		{Name: "Measured", Path: "/fixture/measured", Size: -1, IsDir: true},
		{Name: "Pending", Path: "/fixture/pending", Size: -1, IsDir: true},
	}
	m.scheduleOverviewScans()
	t.Cleanup(func() { m.cancelOverviewScans(nil) })
	publication := m.overviewScanningSet["/fixture/measured"]
	m.history = []historyEntry{{Path: "/", IsOverview: true, Entries: slices.Clone(m.entries)}}
	m.isOverview, m.path = false, "/fixture/opened"

	updated, _ := m.Update(overviewSizeMsg{Path: "/fixture/measured", Size: 4096, publication: publication})
	m = updated.(model)
	updated, _ = m.goBack()
	got := updated.(model)
	if got.entries[1].Size != 4096 || got.overviewScanningSet["/fixture/measured"] != nil {
		t.Fatalf("Back dropped a size measured meanwhile: size %d, measured again %t",
			got.entries[1].Size, got.overviewScanningSet["/fixture/measured"] != nil)
	}
	if got.entries[2].Size != -1 {
		t.Fatalf("a row without a measurement reads %d, want pending", got.entries[2].Size)
	}
}

// A row that misses only closed folders is as measured as it will get, so Back
// keeps it, marked partial, until a refresh or new access can change it.
func TestGoBackToOverviewKeepsPartialSizesMeasuredMeanwhile(t *testing.T) {
	const library, logs = "/fixture/Library", "/fixture/Library/Logs"
	denied := fmt.Errorf("closed folder: %w", os.ErrPermission)
	for _, tc := range []struct {
		name    string
		err     error
		refresh bool
		granted bool
		want    int64
	}{
		{"denied", denied, false, false, 4096},
		{"timed-out", context.DeadlineExceeded, false, false, -1},
		{"refreshed-below", denied, true, false, -1},
		{"access-granted", denied, false, true, -1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("HOME", scanHome(t))
			t.Setenv("MOLE_HAS_FDA", "0")
			m := newModel("/", true)
			m.entries = []dirEntry{{Name: "User Library", Path: library, Size: -1, IsDir: true}}
			m.scheduleOverviewScans()
			t.Cleanup(func() { m.cancelOverviewScans(nil) })
			publication := m.overviewScanningSet[library]
			m.history = []historyEntry{{Path: "/", IsOverview: true, Entries: slices.Clone(m.entries)}}
			m.isOverview, m.path = false, logs

			updated, _ := m.Update(overviewSizeMsg{Path: library, Size: 4096, Err: tc.err, publication: publication})
			m = updated.(model)
			if tc.refresh {
				updated, _ = m.Update(tea.KeyPressMsg{Code: 'r', Text: "r"})
				m = updated.(model)
				m.cancelLiveScan()
			}
			if tc.granted {
				t.Setenv("MOLE_HAS_FDA", "1")
			}
			updated, _ = m.goBack()
			m = updated.(model)
			row := m.entries[0]
			if row.Size != tc.want || tc.want > 0 && row.State != scanPartial {
				t.Fatalf("row = %d, %s; want %d and partial when kept", row.Size, row.State, tc.want)
			}
			if measuring := m.overviewScanningSet[library] != nil; measuring != (tc.want < 0) {
				t.Fatalf("measured again = %t, want %t", measuring, tc.want < 0)
			}
		})
	}
}

func TestGoBackToOverviewSortsAndTotalsWhenTheLastSizeArrivedMeanwhile(t *testing.T) {
	m := newModel("/", true)
	m.isOverview, m.path = false, "/fixture/small"
	m.overviewScanning = true
	m.overviewSizeCache = map[string]int64{"/fixture/large": 8192}
	m.history = []historyEntry{{Path: "/", IsOverview: true, TotalSize: 4096, Entries: []dirEntry{
		{Name: "Small", Path: "/fixture/small", Size: 4096, IsDir: true},
		{Name: "Large", Path: "/fixture/large", Size: -1, IsDir: true},
	}}}

	updated, _ := m.goBack()
	got := updated.(model)
	if got.entries[0].Path != "/fixture/large" || got.totalSize != 12288 || got.overviewScanning {
		t.Fatalf("first row %s, total %d, scanning %t; want the large folder first, 12288 and no scan",
			got.entries[0].Path, got.totalSize, got.overviewScanning)
	}
}

func TestGoBackToOverviewMeasuresAFolderRefreshedMeanwhile(t *testing.T) {
	for name, sizeWhenOpened := range map[string]int64{"pending": -1, "measured": 4096} {
		t.Run(name, func(t *testing.T) {
			root := scanHome(t)
			m := newModel("/", true)
			m.isOverview, m.path = false, root
			m.overviewSizeCache = map[string]int64{root: 4096}
			m.history = []historyEntry{{Path: "/", IsOverview: true, Entries: []dirEntry{
				{Name: "Refreshed", Path: root, Size: sizeWhenOpened, IsDir: true},
			}}}

			updated, _ := m.Update(tea.KeyPressMsg{Code: 'r', Text: "r"})
			m = updated.(model)
			updated, _ = m.goBack()
			got := updated.(model)
			t.Cleanup(func() { got.cancelOverviewScans(nil) })
			if got.entries[0].Size != -1 || got.overviewScanningSet[root] == nil {
				t.Fatalf("size %d shown from before the refresh, want the row measured again", got.entries[0].Size)
			}
		})
	}
}

func TestDeleteRejectsAlreadyMeasuredOverviewMessage(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	root := filepath.Join(home, "project")
	removed := filepath.Join(root, "large.bin")
	writeFileWithSize(t, removed, 8192)
	m := newModel("/", true)
	m.entries = []dirEntry{{Name: "Project", Path: root, IsDir: true, Size: -1}}
	batch := m.scheduleOverviewScans()().(tea.BatchMsg)
	old := batch[0]().(overviewSizeMsg)
	if old.Err != nil || old.Size <= 0 {
		t.Fatalf("old scan never completed: %+v", old)
	}
	// The scan finished, but its message waits behind a delete in the event loop.
	m.path, m.isOverview = root, false
	m.entries = []dirEntry{{Name: "large.bin", Path: removed, Size: 8192}}
	m.entriesAll = slices.Clone(m.entries)
	updated, _ := m.Update(deleteProgressMsg{done: true, count: 1, path: removed})
	m = updated.(model)
	updated, _ = m.Update(old)
	m = updated.(model)
	if _, ok := m.overviewSizeCache[root]; ok {
		t.Fatal("late overview message restored deleted bytes")
	}
	if _, err := loadStoredOverviewSize(root); err == nil {
		t.Fatal("deleted overview snapshot survived")
	}
}

func TestDeleteCancelsOverviewPublicationBeforeInvalidation(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	root, sibling := filepath.Join(home, "project"), filepath.Join(home, "applications")
	writeFileWithSize(t, filepath.Join(root, "nested", "file"), 8192)
	writeFileWithSize(t, filepath.Join(sibling, "file"), 4096)
	bin := filepath.Join(home, "bin")
	if err := os.MkdirAll(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	marker := filepath.Join(home, "du-started")
	t.Setenv("OVERVIEW_TEST_MARKER", marker)
	if err := os.WriteFile(filepath.Join(bin, "du"), []byte("#!/bin/sh\nprintf started > \"$OVERVIEW_TEST_MARKER\"\nprintf '4 total\\n'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	useDuStub(t, filepath.Join(bin, "du"))
	m := newModel("/", true)
	m.entries = []dirEntry{{Name: "Project", Path: root, IsDir: true, Size: -1}, {Name: "Applications", Path: sibling, IsDir: true, Size: -1}}
	batch := m.scheduleOverviewScans()().(tea.BatchMsg)
	oldPublication, siblingPublication := m.overviewScanningSet[root], m.overviewScanningSet[sibling]
	// Block publication after measurement, without adding a timing hook to production.
	oldPublication.mu.Lock()
	oldResults := make(chan overviewSizeMsg, 1)
	go func() { oldResults <- batch[0]().(overviewSizeMsg) }()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := os.Stat(marker); err == nil {
			break
		}
		if time.Now().After(deadline) {
			oldPublication.mu.Unlock()
			t.Fatal("measurement never reached du")
		}
		time.Sleep(time.Millisecond)
	}
	m.path, m.isOverview = root, false
	deleted := make(chan model, 1)
	go func() {
		updated, _ := m.Update(deleteProgressMsg{done: true, count: 1, path: filepath.Join(root, "nested", "file")})
		deleted <- updated.(model)
	}()
	for !oldPublication.canceling.Load() {
		if time.Now().After(deadline) {
			oldPublication.mu.Unlock()
			t.Fatal("delete did not cancel the affected scan")
		}
		time.Sleep(time.Millisecond)
	}
	oldPublication.mu.Unlock()
	select {
	case m = <-deleted:
	case <-time.After(5 * time.Second):
		t.Fatal("delete blocked")
	}
	old := <-oldResults
	if !errors.Is(old.Err, context.Canceled) {
		t.Fatalf("old measurement was not canceled: %+v", old)
	}
	if _, err := loadStoredOverviewSize(root); err == nil {
		t.Fatal("old measurement republished after invalidation")
	}
	if m.overviewScanningSet[sibling] != siblingPublication || siblingPublication.ctx.Err() != nil {
		t.Fatal("unrelated scan was canceled")
	}
	m.path, m.isOverview = "/", true
	m.entries = []dirEntry{{Name: "Project", Path: root, IsDir: true, Size: -1}, {Name: "Applications", Path: sibling, IsDir: true, Size: -1}}
	// The first dispatch's tick loop is still running, so this refill is the
	// scan command alone rather than a batch with another tick.
	newScan := m.scheduleOverviewScans()
	newPublication := m.overviewScanningSet[root]
	if newPublication == nil || newPublication == oldPublication {
		t.Fatal("replacement scan missing")
	}
	updated, _ := m.Update(old)
	m = updated.(model)
	if m.overviewScanningSet[root] != newPublication {
		t.Fatal("old message cleared the replacement scan")
	}
	if _, ok := m.overviewSizeCache[root]; ok {
		t.Fatal("old message restored an in-memory size")
	}
	fresh := newScan().(overviewSizeMsg)
	updated, _ = m.Update(fresh)
	m = updated.(model)
	if fresh.Err != nil || m.overviewSizeCache[root] != 4096 {
		t.Fatalf("fresh scan was not published: %+v", fresh)
	}
	if size, err := loadStoredOverviewSize(root); err != nil || size != 4096 {
		t.Fatalf("fresh disk snapshot: %d, %v", size, err)
	}
	other := batch[1]().(overviewSizeMsg)
	updated, _ = m.Update(other)
	m = updated.(model)
	if other.Err != nil || m.overviewSizeCache[sibling] != 4096 {
		t.Fatalf("unrelated scan could not complete: %+v", other)
	}
}

func TestBackKeepsOverviewPrefetch(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	library := filepath.Join(home, "Library")
	writeFileWithSize(t, filepath.Join(library, "local"), 8192)
	writeFileWithSize(t, filepath.Join(library, "CloudStorage", "remote"), 65536)
	for _, row := range createOverviewEntries() {
		if row.Path != library {
			if err := storeOverviewSize(row.Path, 1); err != nil {
				t.Fatal(err)
			}
		}
	}
	m := newModel(library, false)
	m.prefetch = newOverviewPrefetch(createOverviewEntries())
	defer m.stopMeasurementsForExit()
	// Hold the command until after Back. A second scan would replace its identity.
	started, cmd := m.Update(initializeMsg{})
	m = started.(model)
	job := m.overviewScanningSet[library]
	if job == nil || len(m.overviewScanningSet) != 1 {
		t.Fatal("expected only the uncached Library scan")
	}
	batch := cmd().(tea.BatchMsg)
	// Saving the full listing must leave the filtered measurement alive.
	m.finishLiveScan(scanResult{TotalSize: 8192 + 65536, TotalFiles: 2})
	if m.cachePublications[library] == nil || m.overviewSizeCache[library] != 0 {
		t.Fatal("full Library listing supplied a filtered size")
	}
	next, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyLeft})
	m = next.(model)
	if !m.inOverviewMode() || m.prefetch != nil || m.overviewScanningSet[library] != job || job.ctx.Err() != nil {
		t.Fatal("Back restarted or canceled the running Library scan")
	}
	msg := batch[len(batch)-1]().(overviewSizeMsg)
	next, _ = m.Update(msg)
	m = next.(model)
	if msg.Err != nil || msg.Size <= 0 || msg.Size >= 65536 || m.overviewSizeCache[library] != msg.Size || m.overviewScanning || hasPendingOverviewEntries(m.entries) {
		t.Fatalf("overview did not use the filtered result: %+v", msg)
	}
}

func TestBackDropsPrefetchForReadyAndMissingRows(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	m := newModel(home, false)
	defer m.stopMeasurementsForExit()
	missing := filepath.Join(home, "gone")
	m.prefetch = newOverviewPrefetch([]dirEntry{{Path: home}, {Path: missing}})
	m.refillPrefetch()
	ready, gone := m.overviewScanningSet[home], m.overviewScanningSet[missing]
	// Every remaining row acquired a size while the directory was open.
	for _, row := range createOverviewEntries() {
		if err := storeOverviewSize(row.Path, 4096); err != nil {
			t.Fatal(err)
		}
	}
	m.switchToOverviewMode()
	if ready.ctx.Err() == nil || gone.ctx.Err() == nil || m.overviewScanning || len(m.overviewScanningSet) != 0 {
		t.Fatal("Back kept a scan with no pending row")
	}
	next, _ := m.Update(overviewSizeMsg{Path: home, Size: 1234, publication: ready})
	if next.(model).overviewSizeCache[home] != 4096 {
		t.Fatal("late prefetch replaced a cached size")
	}
}

func TestBackRetriesExpiredPrefetch(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	m := newModel(home, false)
	defer m.stopMeasurementsForExit()
	ctx, cancel := context.WithCancel(context.Background())
	m.startOverviewScan(ctx, home, -1)
	old := m.overviewScanningSet[home]
	cancel()
	m.switchToOverviewMode()
	// The timeout won the race with Back, but its message was still queued.
	next, _ := m.Update(overviewSizeMsg{Path: home, publication: old, Err: context.Canceled})
	m = next.(model)
	if job := m.overviewScanningSet[home]; job == nil || job == old || job.ctx.Err() != nil {
		t.Fatal("expired prefetch left Home unavailable")
	}
}

func TestPrefetchRefillsAndSkipsInvalidatedRows(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	m := newModel(filepath.Join(home, "1"), false)
	defer m.stopMeasurementsForExit()
	var rows []dirEntry
	for i := range maxConcurrentOverview + 3 {
		rows = append(rows, dirEntry{Path: filepath.Join(home, fmt.Sprint(i))})
	}
	m.prefetch = newOverviewPrefetch(rows)
	m.refillPrefetch()
	if len(m.overviewScanningSet) != maxConcurrentOverview || len(m.prefetch.paths) != 3 {
		t.Fatal("wrong background scan budget")
	}
	skipped, last := rows[maxConcurrentOverview].Path, rows[maxConcurrentOverview+1].Path
	m.cancelOverviewScans([]string{skipped})
	first := rows[0].Path
	next, _ := m.Update(overviewSizeMsg{Path: first, Size: 1, publication: m.overviewScanningSet[first]})
	m = next.(model)
	if m.overviewScanningSet[skipped] != nil || m.overviewScanningSet[last] == nil || len(m.overviewScanningSet) != maxConcurrentOverview {
		t.Fatal("prefetch did not refill the free slot with the next valid row")
	}
	next, _ = m.Update(tea.KeyPressMsg{Code: 'r', Text: "r"})
	m = next.(model)
	if m.overviewScanningSet[m.path] != nil || m.overviewScanningSet[rows[len(rows)-1].Path] == nil {
		t.Fatal("refresh did not free the canceled slot for the next row")
	}
}

func TestPrefetchHonorsSelectiveCacheWriteCancellation(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	root, sibling := filepath.Join(home, "project"), filepath.Join(home, "applications")
	writeFileWithSize(t, filepath.Join(root, "file"), 8192)
	writeFileWithSize(t, filepath.Join(sibling, "file"), 4096)
	m := newModel(root, false)
	m.prefetch = newOverviewPrefetch([]dirEntry{{Path: root}, {Path: sibling}})
	defer m.cancelOverviewScans(nil)
	batch := m.refillPrefetch()().(tea.BatchMsg)
	old, other := m.overviewScanningSet[root], m.overviewScanningSet[sibling]
	m.cancelOverviewScans([]string{filepath.Join(root, "file")})
	invalidateCacheAncestry([]string{filepath.Join(root, "file")})
	for _, cmd := range batch {
		cmd()
	}
	if _, err := loadStoredOverviewSize(root); err == nil {
		t.Fatal("canceled prefetch restored a snapshot")
	}
	if size, err := loadStoredOverviewSize(sibling); err != nil || size <= 0 {
		t.Fatalf("unrelated prefetch lost: %d, %v", size, err)
	}
	if old.ctx.Err() == nil || other.ctx.Err() != nil || m.overviewScanningSet[sibling] != other {
		t.Fatal("wrong prefetch cancellation boundary")
	}
}

func TestCompletedScanCacheWritesRemainCancelable(t *testing.T) {
	for _, live := range []bool{true, false} {
		t.Run(fmt.Sprintf("live=%t", live), func(t *testing.T) {
			home := scanHome(t)
			t.Setenv("HOME", home)
			resetOverviewSnapshotForTest()
			t.Cleanup(resetOverviewSnapshotForTest)
			root := filepath.Join(home, "project")
			writeFileWithSize(t, filepath.Join(root, "file"), 4096)
			m := newModel(root, false)
			defer m.stopMeasurementsForExit()
			m.startOverviewScan(context.Background(), root, -1)
			old := m.overviewScanningSet[root]
			result := scanResult{TotalSize: 4096, TotalFiles: 1, Entries: []dirEntry{{Name: "file", Path: filepath.Join(root, "file"), Size: 4096}}}
			if live {
				m.finishLiveScan(result)
			} else {
				_ = m.scanCmd(root)
				updated, _ := m.Update(scanResultMsg{id: m.liveScanID, path: root, result: result})
				m = updated.(model)
			}
			next, _ := m.Update(overviewSizeMsg{Path: root, Size: 1234, publication: old})
			m = next.(model)
			if old.ctx.Err() == nil || m.overviewSizeCache[root] != result.TotalSize {
				t.Fatal("late overview scan superseded a complete directory result")
			}
			publication := m.cachePublications[root]
			if publication == nil {
				t.Fatal("completed scan wrote without a cancelable publication")
			}
			m.cancelBackgroundCacheWrites([]string{filepath.Join(root, "file")})
			invalidateCacheAncestry([]string{filepath.Join(root, "file")})
			if err := publication.commit(func() error { return storeOverviewSize(root, 8192) }); !errors.Is(err, context.Canceled) {
				t.Fatalf("late write accepted: %v", err)
			}
			if err := saveCacheToDiskWithOptions(publication, root, result, false); !errors.Is(err, context.Canceled) {
				t.Fatalf("late gob write accepted: %v", err)
			}
			if _, err := loadStoredOverviewSize(root); err == nil {
				t.Fatal("snapshot survived cancellation")
			}
			if _, err := loadCacheFromDisk(root); err == nil {
				t.Fatal("directory cache survived cancellation")
			}
		})
	}
}

func TestDirectoryRefreshCancelsEarlierOverviewRequest(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	root, sibling := filepath.Join(home, "project"), filepath.Join(home, "applications")
	writeFileWithSize(t, filepath.Join(root, "file"), 8192)
	writeFileWithSize(t, filepath.Join(sibling, "file"), 4096)
	m := newModel("/", true)
	m.entries = []dirEntry{{Name: "Project", Path: root, IsDir: true, Size: -1}, {Name: "Applications", Path: sibling, IsDir: true, Size: -1}}
	batch := m.scheduleOverviewScans()().(tea.BatchMsg)
	oldPublication, otherPublication := m.overviewScanningSet[root], m.overviewScanningSet[sibling]
	old := batch[0]().(overviewSizeMsg)
	if old.Err != nil || old.Size <= 0 {
		t.Fatalf("old request did not measure: %+v", old)
	}
	// Enter the directory while overview messages are still pending, then refresh it.
	m.path, m.isOverview = root, false
	updated, _ := m.updateKey(tea.KeyPressMsg{Code: 'r', Text: "r"})
	m = updated.(model)
	if oldPublication.ctx.Err() == nil {
		t.Fatal("directory refresh left its overview request active")
	}
	updated, _ = m.Update(old)
	m = updated.(model)
	if _, ok := m.overviewSizeCache[root]; ok {
		t.Fatal("old message restored the refreshed size")
	}
	if _, err := loadStoredOverviewSize(root); err == nil {
		t.Fatal("old snapshot survived refresh")
	}
	if m.overviewScanningSet[sibling] != otherPublication || otherPublication.ctx.Err() != nil {
		t.Fatal("refresh canceled an unrelated request")
	}
	other := batch[1]().(overviewSizeMsg)
	updated, _ = m.Update(other)
	m = updated.(model)
	if other.Err != nil || m.overviewSizeCache[sibling] <= 0 {
		t.Fatalf("unrelated request did not finish: %+v", other)
	}
}

func TestDeleteAfterRefreshCancelsLiveScanBeforeCacheInvalidation(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	root := filepath.Join(home, "project")
	removed := filepath.Join(root, "file")
	writeFileWithSize(t, removed, 4096)
	entry := dirEntry{Name: "file", Path: removed, Size: 4096}
	result := scanResult{TotalSize: 4096, TotalFiles: 1, Entries: []dirEntry{entry}}
	m := newModel(root, false)
	m.width, m.height = 100, 24
	m.scanning = false
	m.entries, m.entriesAll = []dirEntry{entry}, []dirEntry{entry}

	updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
	m = updated.(model)
	if !m.deleteConfirm {
		t.Fatal("delete confirmation was not reached")
	}
	updated, deleteCmd := m.updateKey(tea.KeyPressMsg{Code: tea.KeyEnter})
	m = updated.(model)
	if !m.deleting || deleteCmd == nil {
		t.Fatal("confirmed delete was not scheduled")
	}
	// Keep the deletion command pending. Refresh is accepted during deletion;
	// deliver its scan-start message without running either external command.
	updated, refreshCmd := m.updateKey(tea.KeyPressMsg{Code: 'r', Text: "r"})
	m = updated.(model)
	if !m.deleting || !m.scanning || refreshCmd == nil {
		t.Fatal("refresh during deletion was not scheduled")
	}
	canceled := false
	refreshedID := m.liveScanID
	updated, _ = m.Update(liveScanStartMsg{
		id: refreshedID, path: root, entries: result.Entries, totalSize: result.TotalSize,
		totalFiles: result.TotalFiles, events: make(chan liveScanEventMsg),
		cancel: func() {
			// Model a publication that won the lock just before cancellation.
			// cancel must wait for it, then invalidation must remove its output.
			canceled = true
			if err := storeOverviewSize(root, result.TotalSize); err != nil {
				t.Fatal(err)
			}
			if err := saveCacheToDisk(root, result); err != nil {
				t.Fatal(err)
			}
			if size, err := loadStoredOverviewSize(root); err != nil || size != result.TotalSize {
				t.Fatalf("snapshot publication did not run: %d, %v", size, err)
			}
			if cached, err := loadCacheFromDisk(root); err != nil || cached.TotalSize != result.TotalSize {
				t.Fatalf("directory publication did not run: %+v, %v", cached, err)
			}
		},
	})
	m = updated.(model)
	if m.liveScanCancel == nil || !m.deleting || !m.scanning {
		t.Fatal("live scan did not start while deletion was pending")
	}
	updated, _ = m.Update(deleteProgressMsg{done: true, count: 1, path: removed})
	m = updated.(model)
	defer m.cancelLiveScan()
	if !canceled || m.liveScanID == refreshedID || m.liveScanID == 0 {
		t.Fatal("delete completion did not cancel the refreshed scan and reserve its replacement")
	}
	if _, err := loadStoredOverviewSize(root); err == nil {
		t.Error("live scan restored an overview snapshot after delete invalidation")
	}
	if _, err := loadCacheFromDisk(root); err == nil {
		t.Error("live scan restored a directory cache after delete invalidation")
	}
}

func TestSizeColumnKeepsUnitsAlignedForPartialRows(t *testing.T) {
	complete := sizeColumn(measuredSizeLabel(2*1024*1024*1024, scanComplete))
	partial := sizeColumn(measuredSizeLabel(37*1024*1024*1024, scanPartial))
	unknown := sizeColumn(measuredSizeLabel(0, scanUnavailable))
	for _, col := range []string{complete, partial, unknown} {
		if len(col) != 10 {
			t.Fatalf("size column %q is %d columns, want 10", col, len(col))
		}
	}
	if strings.Index(complete, "GB") != strings.Index(partial, "GB") {
		t.Fatalf("units drift between %q and %q", complete, partial)
	}
	if partial[9] != '+' || complete[9] != ' ' || unknown[9] != ' ' {
		t.Fatalf("partial marker not in its own last column: %q %q %q", complete, partial, unknown)
	}
}

func TestOverviewPartialMarkerSitsRightOfAlignedUnits(t *testing.T) {
	const gb = int64(1024 * 1024 * 1024)
	m := model{
		path:       "/",
		isOverview: true,
		selected:   -1,
		entries: []dirEntry{
			{Name: "User Library", Path: "/tmp/lib", Size: 37 * gb, IsDir: true, State: scanPartial},
			{Name: "Applications", Path: "/tmp/apps", Size: 2 * gb, IsDir: true, State: scanComplete},
		},
		totalSize: 39 * gb,
		scanState: scanPartial,
	}

	unitColumn := map[string]int{}
	for line := range strings.SplitSeq(ansi.Strip(m.View().Content), "\n") {
		for _, name := range []string{"User Library", "Applications"} {
			if strings.Contains(line, name) {
				// Display columns, not bytes: each bar block is a multibyte rune.
				unitColumn[name] = ansi.StringWidth(line[:strings.LastIndex(line, "GB")])
			}
		}
	}
	if len(unitColumn) != 2 || unitColumn["User Library"] != unitColumn["Applications"] {
		t.Fatalf("partial and complete rows should share the unit column, got %v in:\n%s", unitColumn, ansi.Strip(m.View().Content))
	}
}

// Rows of equal size must not swap places between scans, refreshes or --json
// runs; the list a user is reading should hold still.
func TestSortDirEntriesBySizeBreaksTiesByPath(t *testing.T) {
	entries := []dirEntry{
		{Name: "c", Path: "/x/c", Size: 100},
		{Name: "a", Path: "/x/a", Size: 100},
		{Name: "big", Path: "/x/big", Size: 500},
		{Name: "b", Path: "/x/b", Size: 100},
	}

	sortDirEntriesBySize(entries)

	want := []string{"/x/big", "/x/a", "/x/b", "/x/c"}
	for i, path := range want {
		if entries[i].Path != path {
			t.Fatalf("row %d: got %s, want %s (all: %+v)", i, entries[i].Path, path, entries)
		}
	}
}

func TestSortFileEntriesBySizeBreaksTiesByPath(t *testing.T) {
	files := []fileEntry{
		{Name: "z", Path: "/f/z", Size: 7},
		{Name: "y", Path: "/f/y", Size: 7},
		{Name: "top", Path: "/f/top", Size: 9},
	}

	sortFileEntriesBySize(files)

	want := []string{"/f/top", "/f/y", "/f/z"}
	for i, path := range want {
		if files[i].Path != path {
			t.Fatalf("row %d: got %s, want %s", i, files[i].Path, path)
		}
	}
}

func TestOverviewSortBreaksTiesByPath(t *testing.T) {
	m := model{entries: []dirEntry{
		{Name: "b", Path: "/o/b", Size: 10},
		{Name: "a", Path: "/o/a", Size: 10},
	}}

	m.sortOverviewEntriesBySize()

	if m.entries[0].Path != "/o/a" || m.entries[1].Path != "/o/b" {
		t.Fatalf("overview rows of equal size must order by path, got %+v", m.entries)
	}
}

func TestSizeHeapsPopEqualSizesInPathOrderWhateverTheArrivalOrder(t *testing.T) {
	popPaths := func(order []string) []string {
		h := &entryHeap{}
		heap.Init(h)
		for _, path := range order {
			heap.Push(h, dirEntry{Path: path, Size: 42})
		}
		popped := make([]string, 0, len(order))
		for h.Len() > 0 {
			popped = append(popped, heap.Pop(h).(dirEntry).Path)
		}
		return popped
	}
	first := popPaths([]string{"/p/a", "/p/b", "/p/c", "/p/d"})
	second := popPaths([]string{"/p/d", "/p/b", "/p/a", "/p/c"})
	for i := range first {
		if first[i] != second[i] {
			t.Fatalf("pop order depends on arrival order: %v vs %v", first, second)
		}
	}

	fileHeap := &largeFileHeap{}
	heap.Init(fileHeap)
	for _, path := range []string{"/q/c", "/q/a", "/q/b"} {
		heap.Push(fileHeap, fileEntry{Path: path, Size: 5})
	}
	var filePaths []string
	for fileHeap.Len() > 0 {
		filePaths = append(filePaths, heap.Pop(fileHeap).(fileEntry).Path)
	}
	if filePaths[0] != "/q/c" || filePaths[2] != "/q/a" {
		t.Fatalf("the later path must be evicted first, got %v", filePaths)
	}
}

func TestTopLargeFilesKeepsEarlierEqualSizePathsAfterHeapFills(t *testing.T) {
	files := make([]fileEntry, 0, maxLargeFiles+1)
	for i := 0; i <= maxLargeFiles; i++ {
		files = append(files, fileEntry{Path: fmt.Sprintf("/files/%04d", i), Size: 1 << 30})
	}
	forward := topLargeFiles(append([]fileEntry(nil), files...))
	slices.Reverse(files)
	backward := topLargeFiles(files)
	for i := range forward {
		if forward[i].Path != backward[i].Path {
			t.Fatalf("arrival order changed selection: %s vs %s", forward[i].Path, backward[i].Path)
		}
	}
}

func TestLiveScanRejectsOlderSamePathStart(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	m := newModel(t.TempDir(), false)
	oldCmd := m.scanCmd(m.path)
	newCmd := m.scanCmd(m.path)
	newer := newCmd().(liveScanStartMsg)
	next, _ := m.Update(newer)
	m = next.(model)
	older := oldCmd().(liveScanStartMsg)
	next, _ = m.Update(older)
	got := next.(model)
	defer got.cancelLiveScan()
	if got.liveScanID != newer.id {
		t.Fatalf("older request replaced newest scan: got=%d newest=%d", got.liveScanID, newer.id)
	}
}

func TestLiveScanRejectsStartAfterCancel(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	m := newModel(t.TempDir(), false)
	cmd := m.scanCmd(m.path)
	m.cancelLiveScan()
	start := cmd().(liveScanStartMsg)
	if !errors.Is(start.err, context.Canceled) {
		t.Fatalf("canceled command still enumerated directory: %v", start.err)
	}
	next, wait := m.Update(start)
	got := next.(model)
	defer got.cancelLiveScan()
	if got.liveScanID != 0 || wait != nil {
		t.Fatalf("canceled queued request became active: id=%d", got.liveScanID)
	}
}

func TestLiveScanRejectsDelayedStartedRequest(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	m := newModel(t.TempDir(), false)
	oldStart := m.scanCmd(m.path)().(liveScanStartMsg)
	newerCmd := m.scanCmd(m.path)
	newStart := newerCmd().(liveScanStartMsg)
	next, _ := m.Update(newStart)
	m = next.(model)
	next, cmd := m.Update(oldStart)
	got := next.(model)
	defer got.cancelLiveScan()
	if got.liveScanID != newStart.id || cmd != nil {
		t.Fatal("delayed start superseded active request")
	}
}

func TestLiveScanCurrentRequestCompletes(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	m := newModel(t.TempDir(), false)
	cmd := m.scanCmd(m.path)
	next, wait := m.Update(cmd())
	m = next.(model)
	if wait == nil {
		t.Fatal("current request did not start event delivery")
	}
	next, _ = m.Update(wait())
	got := next.(model)
	defer got.cancelBackgroundCacheWrites(nil)
	if got.scanning || got.liveScanID != 0 {
		t.Fatalf("empty directory did not complete: scanning=%v id=%d", got.scanning, got.liveScanID)
	}
	// Completion publishes the model before its cache writer finishes. Wait
	// for that writer's final rename before TempDir removes its directory.
	waitForTestCondition(t, "completed empty listing to reach disk cache", func() bool {
		_, err := loadCacheFromDisk(got.path)
		return err == nil
	})
}

func TestLiveScanVariantsRejectSupersededStart(t *testing.T) {
	for _, bypass := range []bool{false, true} {
		t.Run(fmt.Sprintf("bypass=%t", bypass), func(t *testing.T) {
			t.Setenv("HOME", t.TempDir())
			m := newModel(t.TempDir(), false)
			var older, newer tea.Cmd
			if bypass {
				older, newer = m.scanBypassingCacheCmd(m.path), m.scanBypassingCacheCmd(m.path)
			} else {
				older, newer = m.scanFreshCmd(m.path), m.scanFreshCmd(m.path)
			}
			next, _ := m.Update(newer())
			m = next.(model)
			id := m.liveScanID
			next, wait := m.Update(older())
			m = next.(model)
			defer m.cancelLiveScan()
			if id == 0 || m.liveScanID != id || wait != nil {
				t.Fatal("older scan replaced current request")
			}
		})
	}
}

func TestCachedScanRejectsSupersededResult(t *testing.T) {
	for _, warmed := range []bool{false, true} {
		t.Run(fmt.Sprintf("warmed=%t", warmed), func(t *testing.T) {
			t.Setenv("HOME", scanHome(t))
			root := t.TempDir()
			result := scanResult{TotalSize: 42, TotalFiles: 1}
			if err := saveCacheToDiskWithOptions(newScanPublication(context.Background(), nil), root, result, warmed); err != nil {
				t.Fatal(err)
			}
			m := newModel(root, false)
			older := m.scanCmd(root)()
			if _, ok := older.(scanResultMsg); !ok {
				t.Fatalf("expected cached result, got %T", older)
			}
			next, _ := m.Update(m.scanFreshCmd(root)())
			m = next.(model)
			id := m.liveScanID
			next, wait := m.Update(older)
			m = next.(model)
			defer m.cancelLiveScan()
			if id == 0 || m.liveScanID != id || m.totalSize != 0 || wait != nil {
				t.Fatal("cached result replaced the newer live scan")
			}
		})
	}
}

// Siblings that share a long start must stay distinguishable on a narrow
// terminal, so a row name keeps its tail rather than only its start.
func TestNarrowRowsKeepTheTailOfLongSiblingNames(t *testing.T) {
	names := []string{
		"quarterly-financial-report-2023-final.xlsx",
		"quarterly-financial-report-2024-final.xlsx",
	}
	m := model{
		path:      filepath.Join(t.TempDir(), "docs"),
		width:     70,
		height:    30,
		scanState: scanComplete,
		totalSize: 2048,
	}
	for _, n := range names {
		m.entries = append(m.entries, dirEntry{Name: n, Path: filepath.Join(m.path, n), Size: 1024, State: scanComplete})
	}

	view := ansi.Strip(m.View().Content)
	for _, n := range names {
		tail := n[len(n)-14:]
		if rowContaining(view, tail) == "" {
			t.Fatalf("no row keeps the tail %q of %q in:\n%s", tail, n, view)
		}
	}
}

func TestCursorNavigationSkipsHiddenEdgesAndStopsOnUnavailableRows(t *testing.T) {
	t.Run("overview trailing and leading hidden rows are skipped without losing cursor", func(t *testing.T) {
		entries := []dirEntry{
			{Name: "Home", Path: "/Users/test", Size: 4096, IsDir: true, State: scanComplete},
			{Name: "uv Cache", Path: "/Users/test/.cache/uv", Size: 0, IsDir: true, State: scanComplete},
			{Name: "pip Cache", Path: "/Users/test/.cache/pip", Size: 0, IsDir: true, State: scanComplete},
		}
		m := model{
			path:       "/",
			isOverview: true,
			width:      80,
			height:     24,
			entries:    entries,
			totalSize:  4096,
			scanState:  scanComplete,
		}

		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
		m = updated.(model)
		if m.selected != 0 {
			t.Fatalf("down at last visible row moved selection to %d, want 0", m.selected)
		}
		if !strings.Contains(ansi.Strip(m.View().Content), "▶") {
			t.Fatalf("cursor marker disappeared from overview:\n%s", ansi.Strip(m.View().Content))
		}

		leadingHidden := model{
			path:       "/",
			isOverview: true,
			width:      80,
			height:     24,
			selected:   1,
			entries: []dirEntry{
				{Name: "uv Cache", Path: "/Users/test/.cache/uv", Size: 0, IsDir: true, State: scanComplete},
				{Name: "Home", Path: "/Users/test", Size: 4096, IsDir: true, State: scanComplete},
			},
			totalSize: 4096,
			scanState: scanComplete,
		}
		updated, _ = leadingHidden.updateKey(tea.KeyPressMsg{Code: tea.KeyUp})
		got := updated.(model)
		if got.selected != 1 {
			t.Fatalf("up at first visible row moved selection to %d, want 1", got.selected)
		}
	})

	t.Run("overview cursor does not freeze sort when only hidden rows lie ahead", func(t *testing.T) {
		m := model{
			path:                "/",
			isOverview:          true,
			width:               80,
			height:              24,
			liveSortMode:        liveSortFreezeOnMove,
			autoSortLiveEntries: true,
			entries: []dirEntry{
				{Name: "Home", Path: "/Users/test", Size: 4096, IsDir: true, State: scanComplete},
				{Name: "uv Cache", Path: "/Users/test/.cache/uv", Size: 0, IsDir: true, State: scanComplete},
			},
		}
		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
		m = updated.(model)
		if m.selected != 0 || !m.autoSortLiveEntries {
			t.Fatalf("got selected=%d autoSort=%t, want selected=0 autoSort=true", m.selected, m.autoSortLiveEntries)
		}
	})

	t.Run("directory listing cursor reaches every rendered row, zero-byte ones included", func(t *testing.T) {
		m := model{
			path:   "/fixture",
			width:  80,
			height: 24,
			entries: []dirEntry{
				{Name: "active", Path: "/fixture/active", Size: 4096, IsDir: true, State: scanComplete},
				{Name: "empty.log", Path: "/fixture/empty.log", Size: 0, State: scanComplete},
				{Name: "notes", Path: "/fixture/notes", Size: 0, IsDir: true, State: scanComplete},
			},
		}
		for want := 1; want <= 2; want++ {
			updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
			m = updated.(model)
			if m.selected != want {
				t.Fatalf("down landed on %d, want %d", m.selected, want)
			}
		}
		if !strings.Contains(ansi.Strip(m.View().Content), "▶") {
			t.Fatalf("cursor marker disappeared from the listing:\n%s", ansi.Strip(m.View().Content))
		}
		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyUp})
		if got := updated.(model).selected; got != 1 {
			t.Fatalf("up landed on %d, want 1", got)
		}
	})

	t.Run("scanUnavailable rows remain reachable by keyboard", func(t *testing.T) {
		m := model{
			path:   "/fixture",
			width:  80,
			height: 24,
			entries: []dirEntry{
				{Name: "top", Path: "/fixture/top", Size: 4096, IsDir: true, State: scanComplete},
				{Name: "locked", Path: "/fixture/locked", Size: 0, IsDir: true, State: scanUnavailable},
				{Name: "bottom", Path: "/fixture/bottom", Size: 1024, IsDir: true, State: scanComplete},
			},
		}

		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
		m = updated.(model)
		if m.selected != 1 {
			t.Fatalf("down from top landed on %d, want 1 (scanUnavailable)", m.selected)
		}
		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyDown})
		m = updated.(model)
		if m.selected != 2 {
			t.Fatalf("down from unavailable landed on %d, want 2", m.selected)
		}
		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyUp})
		m = updated.(model)
		if m.selected != 1 {
			t.Fatalf("up from bottom landed on %d, want 1 (scanUnavailable)", m.selected)
		}
	})
}

func TestOverviewSelectionAvoidsHiddenRowsAndEnterIgnoresThem(t *testing.T) {
	pub0 := newScanPublication(context.Background(), func() {})
	pub1 := newScanPublication(context.Background(), func() {})
	uvPath := "/Users/test/.cache/uv"
	homePath := "/Users/test"

	m := model{
		path:       "/",
		isOverview: true,
		width:      80,
		height:     24,
		entries: []dirEntry{
			{Name: "uv Cache", Path: uvPath, Size: -1, IsDir: true},
			{Name: "Home", Path: homePath, Size: -1, IsDir: true},
		},
		overviewScanningSet: map[string]*scanPublication{
			uvPath:   pub0,
			homePath: pub1,
		},
	}

	updated, _ := m.Update(overviewSizeMsg{
		publication: pub0,
		Path:        uvPath,
		Index:       0,
		Size:        0,
	})
	m = updated.(model)
	if m.selected != 1 {
		t.Fatalf("overview selection remained on hidden row 0, got %d, want 1", m.selected)
	}

	allHidden := model{
		path:       "/",
		isOverview: true,
		width:      80,
		height:     24,
		entries: []dirEntry{
			{Name: "uv Cache", Path: uvPath, Size: 0, IsDir: true, State: scanComplete},
		},
	}
	entered, cmd := allHidden.updateKey(tea.KeyPressMsg{Code: tea.KeyEnter})
	got := entered.(model)
	if cmd != nil || !got.inOverviewMode() || got.path != "/" {
		t.Fatalf("enter opened hidden overview row: cmd=%t overview=%t path=%s", cmd != nil, got.inOverviewMode(), got.path)
	}
}

func TestDirectoryViewShowsHintsOnMediumWidth(t *testing.T) {
	oldTime := time.Now().Add(-400 * 24 * time.Hour)
	for _, width := range []int{90, 100} {
		m := model{
			path:      "/Users/test/project",
			width:     width,
			height:    24,
			totalSize: 2000,
			scanState: scanComplete,
			entries: []dirEntry{
				{Name: "node_modules", Path: "/Users/test/project/node_modules", Size: 1000, IsDir: true, State: scanComplete},
				{Name: "very-long-archive-directory-name-for-layout-check", Path: "/Users/test/project/archive", Size: 1000, IsDir: true, LastAccess: oldTime, State: scanComplete},
			},
		}
		out := m.View().Content
		if !strings.Contains(out, "🧹") {
			t.Fatalf("width=%d missing cleanable hint 🧹:\n%s", width, out)
		}
		if !strings.Contains(out, ">1yr") {
			t.Fatalf("width=%d missing unused hint >1yr:\n%s", width, out)
		}
		for line := range strings.SplitSeq(out, "\n") {
			if w := displayWidth(line); w > width {
				t.Fatalf("width=%d line exceeds width (%d > %d): %q", width, w, width, line)
			}
		}
	}
}
