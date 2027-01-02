package main

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

// rescanTree scans a folder whose size order is the reverse of its name order:
// row i holds dir-<count-1-i>.
func rescanTree(t *testing.T, count int) model {
	t.Helper()
	root := t.TempDir()
	for i := range count {
		dir := filepath.Join(root, fmt.Sprintf("dir-%02d", i))
		if err := os.Mkdir(dir, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "data"), make([]byte, 8192*(i+1)), 0600); err != nil {
			t.Fatal(err)
		}
	}
	m := newModel(root, false)
	m.width, m.height = 120, 24
	return completeListing(t, m)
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
	return completeListing(t, updated.(model))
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
			m = completeListing(t, m)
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
		if err := os.WriteFile(path, make([]byte, 8192), 0600); err != nil {
			t.Fatal(err)
		}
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
	start := m.scanCmd(m.path)().(liveScanStartMsg)
	if start.err != nil {
		t.Fatal(start.err)
	}
	updated, _ = m.Update(start)
	m = updated.(model)
	var result scanResult
	for event := range start.events {
		if event.kind == liveScanComplete {
			result = event.result
		}
	}
	start.cancel()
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
	m := model{path: overviewPath, isOverview: true, width: 120, height: 40, selected: 1, entries: []dirEntry{
		{Name: "Home", Path: `C:\Users\t`, Size: 100e9, IsDir: true},
		{Name: "Program Files", Path: `C:\Program Files`, Size: 20e9, IsDir: true},
		{Name: "Windows", Path: `C:\Windows`, Size: -1, IsDir: true},
		{Name: "Cache", Path: `C:\Cache`, Size: 50e9, IsDir: true},
	}}
	publication := newScanPublication(t.Context(), nil)
	m.overviewScanningSet = map[string]*scanPublication{`C:\Windows`: publication}

	updated, _ := m.Update(overviewSizeMsg{Path: `C:\Windows`, Size: 50e9, publication: publication})
	m = updated.(model)
	if m.entries[1].Path != `C:\Cache` || m.entries[2].Path != `C:\Windows` {
		t.Fatalf("rows were not sorted: %#v", m.entries)
	}
	if got := m.selectedEntryPath(); got != `C:\Program Files` {
		t.Fatalf("the last size moved the cursor from Program Files to %s", got)
	}
}

func TestGoBackToOverviewKeepsSizesMeasuredMeanwhile(t *testing.T) {
	m := newModel(overviewPath, true)
	m.entries = []dirEntry{
		{Name: "Opened", Path: "/fixture/opened", Size: -1, IsDir: true},
		{Name: "Measured", Path: "/fixture/measured", Size: -1, IsDir: true},
		{Name: "Pending", Path: "/fixture/pending", Size: -1, IsDir: true},
	}
	m.scheduleOverviewScans()
	t.Cleanup(func() { m.cancelOverviewScans(nil) })
	publication := m.overviewScanningSet["/fixture/measured"]
	m.history = []historyEntry{{Path: overviewPath, IsOverview: true, Entries: slices.Clone(m.entries)}}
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

func TestGoBackToOverviewSortsAndTotalsWhenTheLastSizeArrivedMeanwhile(t *testing.T) {
	m := newModel(overviewPath, true)
	m.isOverview, m.path = false, "/fixture/small"
	m.overviewScanning = true
	m.overviewSizeCache = map[string]int64{"/fixture/large": 8192}
	m.history = []historyEntry{{Path: overviewPath, IsOverview: true, TotalSize: 4096, Entries: []dirEntry{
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
			root := t.TempDir()
			m := newModel(overviewPath, true)
			m.isOverview, m.path = false, root
			m.overviewSizeCache = map[string]int64{root: 4096}
			m.history = []historyEntry{{Path: overviewPath, IsOverview: true, Entries: []dirEntry{
				{Name: "Refreshed", Path: root, Size: sizeWhenOpened, IsDir: true},
			}}}

			updated, _ := m.Update(keyRunes("r"))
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
