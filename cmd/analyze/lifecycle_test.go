package main

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func TestBackDropsChildSelectionBeforeDelete(t *testing.T) {
	parent := t.TempDir()
	child := filepath.Join(parent, "child")
	file := filepath.Join(child, "file")
	m := model{
		path: child, entries: []dirEntry{{Name: "file", Path: file, Size: 1}},
		history: []historyEntry{{directory: scanDirectoryInfo(parent), Path: parent, Entries: []dirEntry{{Name: "child", Path: child, IsDir: true}}}},
	}
	next, _ := m.Update(keyRunes(" "))
	next, _ = next.Update(tea.KeyMsg{Type: tea.KeyBackspace})
	next, _ = next.Update(tea.KeyMsg{Type: tea.KeyDelete})
	got := next.(model)
	if len(got.multiSelected) != 0 || !got.deleteConfirm || got.deleteTarget == nil || got.deleteTarget.Path != child {
		t.Fatalf("parent prompt: selection %v, target %v", got.multiSelected, got.deleteTarget)
	}
}

func TestTopFilesRoundTripClearsBothSelections(t *testing.T) {
	m := model{entries: []dirEntry{{Path: "dir"}}, largeFiles: []fileEntry{{Path: "file"}}}
	next, _ := m.Update(keyRunes(" "))
	next, _ = next.Update(keyRunes("t"))
	next, _ = next.Update(keyRunes(" "))
	next, _ = next.Update(tea.KeyMsg{Type: tea.KeyLeft})
	got := next.(model)
	if got.showLargeFiles || len(got.multiSelected)+len(got.largeMultiSelected) != 0 {
		t.Fatalf("selection survived view change: %v, %v", got.multiSelected, got.largeMultiSelected)
	}
}

func TestDeleteRequiresCurrentRows(t *testing.T) {
	for _, top := range []bool{false, true} {
		m := model{
			width: 80, height: 24,
			showLargeFiles: top,
			entries:        []dirEntry{{Path: "visible"}, {Path: "unknown", State: scanUnavailable}},
			largeFiles:     []fileEntry{{Path: "visible"}},
		}
		selected := map[string]bool{"hidden": true}
		if top {
			m.largeMultiSelected = selected
		} else {
			selected["unknown"] = true
			m.multiSelected = selected
		}
		next, _ := m.Update(tea.KeyMsg{Type: tea.KeyDelete})
		if next.(model).deleteConfirm {
			t.Errorf("top=%v: opened confirmation without a visible target", top)
		}
		selected["visible"] = true
		next, _ = m.Update(tea.KeyMsg{Type: tea.KeyDelete})
		got := next.(model)
		if !got.deleteConfirm || got.deleteTarget == nil || got.deleteTarget.Path != "visible" ||
			len(got.multiSelected)+len(got.largeMultiSelected) != 1 {
			t.Errorf("top=%v: prompt retained hidden rows: %v %v", top, got.multiSelected, got.largeMultiSelected)
		}
		got.entries, got.largeFiles = nil, nil
		next, cmd := got.Update(tea.KeyMsg{Type: tea.KeyEnter})
		if cmd != nil || next.(model).deleting {
			t.Errorf("top=%v: confirmation dispatched after the target disappeared", top)
		}
	}
}

func TestConfirmRequiresSameVisibleSelection(t *testing.T) {
	for _, top := range []bool{false, true} {
		m := model{
			width: 80, height: 24,
			showLargeFiles: top,
			entries:        []dirEntry{{Path: "a"}, {Path: "b"}, {Path: "c"}},
			largeFiles:     []fileEntry{{Path: "a"}, {Path: "b"}, {Path: "c"}},
		}
		selected := map[string]bool{"a": true, "c": true}
		if top {
			m.largeMultiSelected = selected
		} else {
			m.multiSelected = selected
		}
		next, _ := m.Update(tea.KeyMsg{Type: tea.KeyDelete})
		prompt := next.(model)
		if len(prompt.deletePaths) != 2 || prompt.deletePaths[0] != "a" || prompt.deletePaths[1] != "c" {
			t.Fatalf("top=%v: prompt paths %v", top, prompt.deletePaths)
		}
		// Inspect the command without executing any filesystem operation.
		next, cmd := prompt.Update(tea.KeyMsg{Type: tea.KeyEnter})
		if cmd == nil || !next.(model).deleting {
			t.Errorf("top=%v: unchanged selection did not dispatch", top)
		}
		prompt.entries, prompt.largeFiles = prompt.entries[:2], prompt.largeFiles[:2]
		next, cmd = prompt.Update(tea.KeyMsg{Type: tea.KeyEnter})
		if cmd != nil || next.(model).deleting {
			t.Errorf("top=%v: dispatched a subset after the second target vanished", top)
		}
	}
}

func TestFailedScanDropsPreviousListing(t *testing.T) {
	for _, action := range []string{"enter", "refresh", "post-delete"} {
		t.Run(action, func(t *testing.T) {
			m := newModel(t.TempDir(), false)
			m.scanning = false
			child := filepath.Join(m.path, "child")
			m.entries = []dirEntry{{Path: child, Name: "child", IsDir: true, Size: 3}}
			m.entriesAll = m.entries
			m.largeFiles = []fileEntry{{Path: filepath.Join(child, "file"), Size: 3}}
			m.largeFilesAll = m.largeFiles
			m.totalSize, m.totalFiles = 3, 1
			m.cache[m.path] = snapshotFromModel(m)
			var msg tea.Msg
			switch action {
			case "enter":
				msg = tea.KeyMsg{Type: tea.KeyEnter}
			case "refresh":
				msg = keyRunes("r")
			case "post-delete":
				msg = deleteProgressMsg{done: true, path: filepath.Join(m.path, "other"), count: 1}
			}
			next, _ := m.Update(msg)
			m = next.(model)
			if action == "enter" && len(m.entries)+len(m.largeFiles) != 0 {
				t.Error("parent rows still present under the child path")
			}
			next, _ = m.Update(liveScanStartMsg{id: m.liveScanID, path: m.path, err: errors.New("unreadable")})
			got := next.(model)
			_, cached := got.cache[got.path]
			if cached || got.scanning || got.totalSize != 0 || got.totalFiles != 0 ||
				len(got.entries)+len(got.entriesAll)+len(got.largeFiles)+len(got.largeFilesAll) != 0 {
				t.Error("failed listing retained rows, totals or cache")
			}
			if !strings.Contains(got.View(), "Scan failed") {
				t.Error("failed scan was not explained")
			}
			next, _ = got.Update(tea.KeyMsg{Type: tea.KeyDelete})
			if next.(model).deleteConfirm {
				t.Error("stale row still actionable")
			}
		})
	}
}

func TestResizeKeepsSelectionsInViewport(t *testing.T) {
	m := model{entries: make([]dirEntry, 30), largeFiles: make([]fileEntry, 30), selected: 20, largeSelected: 21}
	next, _ := m.Update(tea.WindowSizeMsg{Height: 12, Width: 80})
	got := next.(model)
	if got.selected-got.offset >= calculateViewport(12, false) || got.largeSelected-got.largeOffset >= calculateViewport(12, true) {
		t.Errorf("selection outside resized viewport: offsets %d, %d", got.offset, got.largeOffset)
	}
}

func TestDeletingIgnoresHiddenActions(t *testing.T) {
	keys := []tea.KeyMsg{{Type: tea.KeyDown}, {Type: tea.KeyDelete}, {Type: tea.KeyEnter}, {Type: tea.KeyEsc}, keyRunes("r"), keyRunes(" "), keyRunes("o")}
	for _, key := range keys {
		t.Run(key.String(), func(t *testing.T) {
			m := newModel(t.TempDir(), false)
			m.scanning = false
			m.deleting = true
			m.entries = []dirEntry{{Name: "first", Path: filepath.Join(m.path, "first"), Size: 1, IsDir: true}, {Name: "second", Path: filepath.Join(m.path, "second"), Size: 2}}
			next, cmd := m.Update(key)
			got := next.(model)
			if cmd != nil || got.path != m.path || got.selected != m.selected || got.deleteConfirm || len(got.multiSelected) != 0 || got.scanning {
				t.Fatalf("busy input changed state: key=%s path=%s selected=%d confirm=%v scanning=%v cmd=%v", key.String(), got.path, got.selected, got.deleteConfirm, got.scanning, cmd != nil)
			}
		})
	}
}

func TestDeletingKeepsQuitKeys(t *testing.T) {
	for _, key := range []tea.KeyMsg{keyRunes("q"), keyRunes("Q"), {Type: tea.KeyCtrlC}} {
		m := model{deleting: true}
		_, cmd := m.Update(key)
		if cmd == nil {
			t.Fatalf("%s did not quit", key.String())
		}
		if _, ok := cmd().(tea.QuitMsg); !ok {
			t.Fatalf("%s did not return QuitMsg", key.String())
		}
	}
}

func TestLiveSortStartsFrozenWhateverTheEnvironment(t *testing.T) {
	t.Setenv("MOLE_ANALYZE_LIVE_SORT", "continuous")
	m := newModel(t.TempDir(), false)
	if m.liveSortMode != liveSortFreezeOnMove {
		t.Fatalf("live sort mode = %v, want freeze-on-move", m.liveSortMode)
	}
}

func TestLiveScanRejectsOlderSamePathStart(t *testing.T) {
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
	m := newModel(t.TempDir(), false)
	cmd := m.scanCmd(m.path)
	next, wait := m.Update(cmd())
	m = next.(model)
	if wait == nil {
		t.Fatal("current request did not start event delivery")
	}
	next, _ = m.Update(wait())
	got := next.(model)
	if got.scanning || got.liveScanID != 0 {
		t.Fatalf("empty directory did not complete: scanning=%v id=%d", got.scanning, got.liveScanID)
	}
}
