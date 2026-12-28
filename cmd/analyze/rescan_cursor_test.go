//go:build darwin

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"

	tea "charm.land/bubbletea/v2"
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

func TestRescanKeepsCursorPlacedBeforeIt(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	root := filepath.Join(home, "root")
	const count = 12
	for i := range count {
		writeFileWithSize(t, filepath.Join(root, fmt.Sprintf("dir-%02d", i), "data"), 8192*(count-i))
	}
	m := newModel(root, false)
	m.width, m.height = 120, 24
	m = rescan(t, m)
	defer m.cancelBackgroundCacheWrites(nil)
	for range 6 {
		m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyDown})
	}

	removed, next := m.selectedEntryPath(), m.entries[7].Path
	if err := os.RemoveAll(removed); err != nil {
		t.Fatal(err)
	}
	m.deleting = true
	updated, _ := m.Update(deleteProgressMsg{done: true, count: 1, path: removed})
	m = rescan(t, updated.(model))
	if got := m.selectedEntryPath(); got != next {
		t.Fatalf("after a delete and its rescan the cursor is on %s, want the next row %s", got, next)
	}
}

func TestOverviewFinalSortKeepsSelectedPath(t *testing.T) {
	m := model{path: "/", isOverview: true, width: 120, height: 40, selected: 1, entries: []dirEntry{
		{Name: "Home", Path: "/h", Size: 100e9, IsDir: true},
		{Name: "Applications", Path: "/Applications", Size: 20e9, IsDir: true},
		{Name: "System Library", Path: "/Library", Size: -1, IsDir: true},
	}}
	publication := newScanPublication(t.Context(), nil)
	m.overviewScanningSet = map[string]*scanPublication{"/Library": publication}

	updated, _ := m.Update(overviewSizeMsg{Path: "/Library", Size: 50e9, publication: publication})
	m = updated.(model)
	if m.entries[1].Path != "/Library" {
		t.Fatalf("rows were not sorted: %#v", m.entries)
	}
	if got := m.selectedEntryPath(); got != "/Applications" {
		t.Fatalf("the last size moved the cursor from /Applications to %s", got)
	}
}
