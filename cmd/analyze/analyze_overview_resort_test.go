//go:build darwin

package main

import "testing"

func TestOverviewSortRecoversCursorFromNewlyHiddenSlot(t *testing.T) {
	// The empty row used to precede the selected directory. Sorting moves
	// it into the cursor slot once all measurements are complete.
	m := model{path: "/", isOverview: true, selected: 1, entries: []dirEntry{
		{Path: "/empty", Size: 0, State: scanComplete, IsDir: true},
		{Path: "/home", Size: 4096, State: scanComplete, IsDir: true},
	}}
	m.sortOverviewEntriesBySize()
	if m.entries[1].Path != "/empty" || m.selectedEntryPath() != "/home" {
		t.Fatalf("after sort rows=%v selected=%d, want cursor on /home", m.entries, m.selected)
	}
}
