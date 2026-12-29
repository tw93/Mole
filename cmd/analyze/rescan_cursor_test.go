package main

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

// rescan plays the live scan that follows a delete or Back to its end.
func rescan(t *testing.T, m model) model {
	t.Helper()
	start := m.scanFreshCmd(m.path)().(liveScanStartMsg)
	defer cancelAndDrainLiveScan(start)
	updated, _ := m.Update(start)
	result := drainLiveScanToResultMsg(t, start)
	if result.err != nil {
		t.Fatal(result.err)
	}
	updated, _ = updated.(model).Update(liveScanEventMsg{
		id: start.id, path: m.path, kind: liveScanComplete, result: result.result,
	})
	return updated.(model)
}

// rescanTree scans a folder whose size order is the reverse of its name order:
// row i holds dir-<count-1-i>.
func rescanTree(t *testing.T, count int) model {
	t.Helper()
	home := scanHome(t)
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	root := filepath.Join(home, "root")
	for i := range count {
		writeFileWithSize(t, filepath.Join(root, fmt.Sprintf("dir-%02d", i), "data"), 8192*(i+1))
	}
	m := newModel(root, false)
	m.width, m.height = 120, 24
	m = rescan(t, m)
	t.Cleanup(func() { m.cancelBackgroundCacheWrites(nil) })
	return m
}

func removeAndRescan(t *testing.T, m model, paths ...string) model {
	t.Helper()
	for _, path := range paths {
		if err := os.RemoveAll(path); err != nil {
			t.Fatal(err)
		}
	}
	m.deleting = true
	updated, _ := m.Update(deleteProgressMsg{done: true, count: int64(len(paths)), removedPaths: paths})
	return rescan(t, updated.(model))
}

func TestRescanKeepsCursorPlacedBeforeIt(t *testing.T) {
	m := rescanTree(t, 40)
	m.selected, m.offset = 20, 12
	removed, next := m.entries[20].Path, m.entries[21].Path

	m = removeAndRescan(t, m, removed)
	if got := m.selectedEntryPath(); got != next {
		t.Fatalf("after a delete and its rescan the cursor is on %s, want the next row %s", got, next)
	}
	if m.offset != 12 {
		t.Fatalf("the list scrolled to %d under the cursor, want 12", m.offset)
	}
}

func TestRescanKeepsCursorWhenRowsAboveItAreDeleted(t *testing.T) {
	for _, tc := range []struct{ selected, want int }{{selected: 6, want: 6}, {selected: 3, want: 4}} {
		m := rescanTree(t, 12)
		m.selected = tc.selected
		removed := []string{m.entries[1].Path, m.entries[2].Path, m.entries[3].Path}
		want := m.entries[tc.want].Path

		m = removeAndRescan(t, m, removed...)
		if got := m.selectedEntryPath(); got != want {
			t.Errorf("cursor on row %d, rows 1 to 3 deleted: now on %s, want %s", tc.selected, got, want)
		}
	}
}

func TestRescanFallsBackToFirstRowWhenSelectedPathIsGone(t *testing.T) {
	for name, remove := range map[string]func(string) string{
		"emptied": func(dir string) string { return filepath.Join(dir, "data") },
		"removed": func(dir string) string { return dir },
	} {
		t.Run(name, func(t *testing.T) {
			m := rescanTree(t, 12)
			m.selected = 6
			if err := os.RemoveAll(remove(m.selectedEntryPath())); err != nil {
				t.Fatal(err)
			}
			m = rescan(t, m)
			if m.selected != 0 {
				t.Fatalf("cursor is on row %d, %s, which nobody chose", m.selected, m.selectedEntryPath())
			}
		})
	}
}

func TestRescanKeepsTopFilesCursor(t *testing.T) {
	m := rescanTree(t, 1)
	folder := filepath.Join(m.path, "dir-00")
	var files []fileEntry
	for i := range 12 {
		path := filepath.Join(folder, fmt.Sprintf("f-%02d", i))
		writeFileWithSize(t, path, 8192)
		files = append(files, fileEntry{Name: filepath.Base(path), Path: path, Size: 8192})
	}
	m.showLargeFiles = true
	m.largeFilesAll, m.largeFiles = files, slices.Clone(files)
	m.largeSelected = 6
	removed, next := []string{files[1].Path, files[6].Path}, files[7].Path
	for _, path := range removed {
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
	}
	m.deleting = true
	updated, _ := m.Update(deleteProgressMsg{done: true, count: 2, removedPaths: removed})
	m = updated.(model)
	start := m.scanFreshCmd(m.path)().(liveScanStartMsg)
	defer cancelAndDrainLiveScan(start)
	updated, _ = m.Update(start)
	m = updated.(model)
	result := drainLiveScanToResultMsg(t, start).result
	result.LargeFiles = slices.DeleteFunc(slices.Clone(files), func(file fileEntry) bool { return slices.Contains(removed, file.Path) })
	// A larger file found by the rescan pushes every row down by one.
	result.LargeFiles = slices.Insert(result.LargeFiles, 0, fileEntry{Name: "new", Path: filepath.Join(folder, "new"), Size: 16384})
	updated, _ = m.Update(liveScanEventMsg{id: start.id, path: m.path, kind: liveScanComplete, result: result})
	m = updated.(model)
	if got := m.largeFiles[m.largeSelected].Path; got != next {
		t.Fatalf("after a delete in Top files the cursor is on %s, want %s", got, next)
	}
}

func TestOverviewFinalSortKeepsSelectedPath(t *testing.T) {
	m := model{path: "/", isOverview: true, width: 120, height: 40, selected: 1, entries: []dirEntry{
		{Name: "Home", Path: "/h", Size: 100e9, IsDir: true},
		{Name: "Apps", Path: "/usr", Size: 20e9, IsDir: true},
		{Name: "System Data", Path: "/var", Size: -1, IsDir: true},
	}}
	publication := newScanPublication(t.Context(), nil)
	m.overviewScanningSet = map[string]*scanPublication{"/var": publication}

	updated, _ := m.Update(overviewSizeMsg{Path: "/var", Size: 50e9, publication: publication})
	m = updated.(model)
	if m.entries[1].Path != "/var" {
		t.Fatalf("rows were not sorted: %#v", m.entries)
	}
	if got := m.selectedEntryPath(); got != "/usr" {
		t.Fatalf("the last size moved the cursor from /usr to %s", got)
	}
}

// The overview hides a folder measured as empty, so the cursor cannot stay on it.
func TestOverviewFinalSortLeavesARowMeasuredEmpty(t *testing.T) {
	m := model{path: "/", isOverview: true, width: 120, height: 40, selected: 1, entries: []dirEntry{
		{Name: "Home", Path: "/h", Size: 100e9, IsDir: true},
		{Name: "Empty", Path: "/empty", Size: -1, IsDir: true},
		{Name: "System Data", Path: "/var", Size: 50e9, IsDir: true},
	}}
	publication := newScanPublication(t.Context(), nil)
	m.overviewScanningSet = map[string]*scanPublication{"/empty": publication}

	updated, _ := m.Update(overviewSizeMsg{Path: "/empty", publication: publication})
	m = updated.(model)
	if got := m.selectedEntryPath(); got != "/h" {
		t.Fatalf("the cursor is on %s, want the first row", got)
	}
}
