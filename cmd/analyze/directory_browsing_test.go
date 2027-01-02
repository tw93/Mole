package main

import (
	"context"
	"fmt"
	"github.com/charmbracelet/x/ansi"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestLiveDirectoryListingKeepsEveryChild(t *testing.T) {
	root := t.TempDir()
	const count = 36
	for i := 0; i < count; i++ {
		if err := os.WriteFile(filepath.Join(root, fmt.Sprintf("item-%02d", i)), []byte("x"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	m := newModel(root, false)
	start := m.scanCmd(root)().(liveScanStartMsg)
	defer start.cancel()
	if len(start.entries) != count {
		t.Fatalf("initial rows=%d", len(start.entries))
	}
	next, _ := m.Update(start)
	m = next.(model)
	deadline := time.NewTimer(5 * time.Second)
	defer deadline.Stop()
	for m.scanning {
		select {
		case msg, ok := <-start.events:
			if !ok {
				t.Fatal("scan closed before completion")
			}
			next, _ = m.Update(msg)
			m = next.(model)
		case <-deadline.C:
			t.Fatal("scan did not finish")
		}
	}
	if len(m.entries) != count || len(m.cache[root].Entries) != count {
		t.Fatalf("completed listing lost children: view=%d cache=%d want=%d", len(m.entries), len(m.cache[root].Entries), count)
	}
	m.entryFilter = "item-35"
	m.applyEntryFilter()
	if len(m.entries) != 1 || m.entries[0].Path != filepath.Join(root, "item-35") {
		t.Fatalf("late child is not filterable: %+v", m.entries)
	}
}

func TestDirectoryRowsStayAlignedBeyondTwoDigitIndexes(t *testing.T) {
	m := model{path: "/fixture", width: 120, height: 8, selected: -1, totalSize: 10000}
	for i := range 10000 {
		name := fmt.Sprintf("entry-%05d", i)
		m.entries = append(m.entries, dirEntry{Name: name, Path: "/fixture/" + name, Size: 1})
	}
	for _, withHints := range []bool{false, true} {
		if withHints {
			for i := range m.entries {
				m.entries[i].LastAccess = time.Now().Add(-120 * 24 * time.Hour)
			}
		}
		for _, width := range []int{80, 120, 140} {
			m.width = width
			short := m
			short.entries = m.entries[:2]
			short.offset = 0
			rowWidth := ansi.StringWidth(rowContaining(ansi.Strip(short.View().Content), short.entries[0].Name))
			for _, offset := range []int{98, 998, 9998} {
				m.offset = offset
				view := ansi.Strip(m.View().Content)
				first := rowContaining(view, m.entries[offset].Name)
				second := rowContaining(view, m.entries[offset+1].Name)
				firstPrefix, _, firstOK := strings.Cut(first, "  |  ")
				secondPrefix, _, secondOK := strings.Cut(second, "  |  ")
				if !firstOK || !secondOK || ansi.StringWidth(firstPrefix) != ansi.StringWidth(secondPrefix) {
					t.Fatalf("row numbers shifted the columns at %d:\n%s\n%s", offset+1, first, second)
				}
				if ansi.StringWidth(first) > rowWidth || ansi.StringWidth(second) > rowWidth {
					t.Fatalf("row numbers widened the rows at %d:\n%s\n%s", offset+1, first, second)
				}
			}
		}
	}
}

func TestCompletedListingKeepsSelectedPathInViewport(t *testing.T) {
	m := liveUpdateFixture(80)
	m.scanning = false
	m.autoSortLiveEntries = false
	for i := range m.entriesAll {
		m.entriesAll[i].Size = 1
	}
	m.selected, m.offset = 79, 75
	selected := m.selectedEntryPath()
	result := scanResult{Entries: append([]dirEntry(nil), m.entriesAll...), TotalSize: 80}
	result.Entries[79].Size = 100
	sortDirEntriesBySize(result.Entries)
	m.finishLiveScan(result)
	if m.selectedEntryPath() != selected || m.offset != 0 {
		t.Fatalf("refresh hid the selected path: selected=%s offset=%d", m.selectedEntryPath(), m.offset)
	}
}

func completeListing(t *testing.T, m model) model {
	t.Helper()
	start := m.scanCmd(m.path)().(liveScanStartMsg)
	if start.err != nil {
		t.Fatal(start.err)
	}
	defer start.cancel()
	next, _ := m.Update(start)
	m = next.(model)
	deadline := time.NewTimer(5 * time.Second)
	defer deadline.Stop()
	for m.scanning {
		select {
		case event, ok := <-start.events:
			if !ok {
				t.Fatal("scan ended before completion")
			}
			next, _ = m.Update(event)
			m = next.(model)
		case <-deadline.C:
			t.Fatal("scan did not finish")
		}
	}
	return m
}

func TestDirectoryCacheRejectsReplacement(t *testing.T) {
	for _, visit := range []string{"summary", "revisit", "back", "missing"} {
		t.Run(visit, func(t *testing.T) {
			root := filepath.Join(t.TempDir(), "root")
			child := filepath.Join(root, "child")
			if err := os.MkdirAll(child, 0700); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(child, "old"), []byte("old"), 0600); err != nil {
				t.Fatal(err)
			}
			m := completeListing(t, newModel(root, false))
			target := child
			if visit != "summary" {
				next, _ := m.enterSelectedDir()
				m = completeListing(t, next.(model))
				if visit == "back" {
					target = root
				} else {
					next, _ = m.goBack()
					m = next.(model)
				}
			}
			before, err := os.Stat(target)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.Rename(target, target+".old"); err != nil {
				t.Fatal(err)
			}
			if visit != "missing" {
				if err := os.Mkdir(target, 0700); err != nil {
					t.Fatal(err)
				}
				// A replacement can have the same timestamp as the scanned folder.
				if err := os.Chtimes(target, before.ModTime(), before.ModTime()); err != nil {
					t.Fatal(err)
				}
			}
			if visit == "back" {
				next, _ := m.goBack()
				m = next.(model)
			} else {
				next, _ := m.enterSelectedDir()
				m = next.(model)
			}
			defer m.cancelLiveScan()
			_, cached := m.cache[target]
			if m.path != target || !m.scanning || m.liveScanID == 0 || cached ||
				len(m.entries)+len(m.largeFiles) != 0 || m.totalSize != 0 || m.totalFiles != 0 || m.lastTotalFiles != 0 {
				t.Fatalf("stale listing: path=%s scanning=%t cached=%t rows=%v bytes=%d previous files=%d", m.path, m.scanning, cached, m.entries, m.totalSize, m.lastTotalFiles)
			}
		})
	}
}

func TestBackRefreshesChangedDirectoryWithoutLosingSelection(t *testing.T) {
	root := t.TempDir()
	child := filepath.Join(root, "child")
	if err := os.Mkdir(child, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "larger"), []byte("larger"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(child, "file"), []byte("x"), 0600); err != nil {
		t.Fatal(err)
	}
	m := completeListing(t, newModel(root, false))
	m.selectEntryPath(child)
	next, _ := m.enterSelectedDir()
	m = next.(model)
	changed := time.Now().Add(-time.Hour)
	if err := os.Chtimes(root, changed, changed); err != nil {
		t.Fatal(err)
	}
	next, _ = m.goBack()
	m = next.(model)
	defer m.cancelLiveScan()
	if !m.scanning || m.liveScanID == 0 || len(m.entries) != 2 || m.selectedEntryPath() != child {
		t.Fatalf("back: scanning=%t rows=%v selection=%q", m.scanning, m.entries, m.selectedEntryPath())
	}
}

func TestBackAfterRefreshingChild(t *testing.T) {
	for _, visit := range []string{"back", "reenter"} {
		t.Run(visit, func(t *testing.T) {
			root := t.TempDir()
			child := filepath.Join(root, "projects", "build")
			if err := os.MkdirAll(child, 0700); err != nil {
				t.Fatal(err)
			}
			file := filepath.Join(child, "data")
			if err := os.WriteFile(file, []byte("old"), 0600); err != nil {
				t.Fatal(err)
			}
			m := completeListing(t, newModel(root, false))
			for range 2 {
				next, _ := m.enterSelectedDir()
				m = completeListing(t, next.(model))
			}

			// Growing the file leaves both parent directory mtimes unchanged.
			if err := os.WriteFile(file, make([]byte, 1<<20), 0600); err != nil {
				t.Fatal(err)
			}
			refreshing, _ := m.updateKey(keyRunes("r"))
			fresh := completeListing(t, refreshing.(model))
			if fresh.totalSize <= m.totalSize {
				t.Fatal("the refresh did not measure the larger file")
			}

			back, cmd := fresh.goBack()
			if visit == "reenter" {
				// Leave before the parent scan runs, then enter the same folder again.
				rootView, _ := back.(model).goBack()
				back, cmd = rootView.(model).enterSelectedDir()
			}
			if !back.(model).scanning || cmd == nil {
				t.Fatal("accepted the old parent size after refreshing the child")
			}
			parent := completeListing(t, back.(model))
			if parent.selectedEntryPath() != child || parent.totalSize != fresh.totalSize || parent.entries[0].Size != fresh.totalSize {
				t.Fatalf("parent total %d, rows %v, want %d", parent.totalSize, parent.entries, fresh.totalSize)
			}
		})
	}
}

func TestWarmedDirectorySummaryRefreshesBeforeBrowsing(t *testing.T) {
	root := t.TempDir()
	child := filepath.Join(root, "child")
	if err := os.Mkdir(child, 0700); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 36; i++ {
		if err := os.WriteFile(filepath.Join(child, fmt.Sprintf("item-%02d", i)), []byte("x"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	m := completeListing(t, newModel(root, false))
	cached := m.cache[child]
	if !cached.NeedsRefresh || len(cached.Entries) != maxEntries {
		t.Fatalf("recursive summary must stay bounded and refresh on entry: %+v", cached)
	}
	for i, entry := range cached.Entries {
		if want := fmt.Sprintf("item-%02d", i); entry.Name != want {
			t.Fatalf("summary row %d = %q, want %q", i, entry.Name, want)
		}
	}
	next, cmd := m.enterSelectedDir()
	m = next.(model)
	if m.path != child || !m.scanning || cmd == nil || len(m.entries) == 0 {
		t.Fatal("entry reused a partial summary as a complete listing")
	}
	// Replace the queued request to exercise pre-dispatch cancellation too.
	m = completeListing(t, m)
	if len(m.entries) != 36 {
		t.Fatalf("child listing kept only %d rows", len(m.entries))
	}
	for i, entry := range cached.Entries {
		if m.entries[i].Path != entry.Path {
			t.Fatalf("refresh changed row %d from %q to %q", i, entry.Name, m.entries[i].Name)
		}
	}
	next, _ = m.goBack()
	m = next.(model)
	next, cmd = m.enterSelectedDir()
	m = next.(model)
	if m.path != child || m.scanning || cmd != nil || len(m.entries) != 36 {
		t.Fatalf("revisit lost completed listing: path=%s rows=%d scanning=%t", m.path, len(m.entries), m.scanning)
	}
	m.entryFilter = "item-35"
	m.applyEntryFilter()
	if len(m.entries) != 1 || m.selectedEntryPath() != filepath.Join(child, "item-35") {
		t.Fatal("cached last child is not selectable through the filter")
	}
}

// #1710: Analyze once stopped a directory walk three levels deep and skipped
// every folder whose name starts with a dot, so C:\ read 101 GB of 830 GB.
// Both sizing paths must count a file six levels down inside hidden folders:
// the folded walk (.venv) and the listing's own recursion (.config).
func TestDirectorySizesCountDeepAndHiddenDirs(t *testing.T) {
	root := t.TempDir()
	content := []byte("deep file")
	for _, hidden := range []string{".venv", ".config"} {
		deep := filepath.Join(root, hidden, "a", "b", "c", "d", "e")
		if err := os.MkdirAll(deep, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(deep, "deep.txt"), content, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(root, "top.txt"), content, 0o644); err != nil {
		t.Fatal(err)
	}
	one := int64(len(content))

	size, err := calculateDirSizeFast(context.Background(), root, nil, nil, nil, nil, nil)
	if err != nil || size != 3*one {
		t.Fatalf("calculateDirSizeFast = %d, %v; want %d", size, err, 3*one)
	}

	result, err := scanPathConcurrent(context.Background(), root, nil, new(int64), new(int64), new(int64), nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.TotalSize != 3*one {
		t.Fatalf("scan total = %d, want %d", result.TotalSize, 3*one)
	}
	for _, hidden := range []string{".venv", ".config"} {
		found := false
		for _, entry := range result.Entries {
			if entry.Name == hidden {
				found = true
				if !entry.IsDir || entry.Size != one {
					t.Fatalf("%s row = %+v, want a directory of %d bytes", hidden, entry, one)
				}
			}
		}
		if !found {
			t.Fatalf("%s is missing from the listing: %+v", hidden, result.Entries)
		}
	}
}
