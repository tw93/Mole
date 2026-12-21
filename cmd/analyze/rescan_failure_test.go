//go:build darwin

package main

import (
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	tea "charm.land/bubbletea/v2"
)

func extractLiveScanStartMsg(t *testing.T, cmd tea.Cmd) liveScanStartMsg {
	t.Helper()
	if cmd == nil {
		t.Fatal("expected non-nil scan command")
	}
	msg := cmd()
	if start, ok := msg.(liveScanStartMsg); ok {
		return start
	}
	if batch, ok := msg.(tea.BatchMsg); ok {
		for _, sub := range batch {
			if sub == nil {
				continue
			}
			if start, ok := sub().(liveScanStartMsg); ok {
				return start
			}
		}
	}
	t.Fatalf("expected liveScanStartMsg from command, got %T", msg)
	return liveScanStartMsg{}
}

func newPopulatedDirModel(dir string) model {
	var files, dirs, bytes int64
	var current atomic.Value
	current.Store("")

	stalePath := filepath.Join(dir, "stale.bin")
	siblingPath := filepath.Join(dir, "sibling.bin")
	entries := []dirEntry{
		{Name: "stale.bin", Path: stalePath, Size: 2048},
		{Name: "sibling.bin", Path: siblingPath, Size: 1024},
	}
	large := []fileEntry{
		{Name: "stale.bin", Path: stalePath, Size: 2048},
	}

	return model{
		path:               dir,
		width:              100,
		height:             24,
		entries:            entries,
		entriesAll:         entries,
		largeFiles:         large,
		largeFilesAll:      large,
		totalSize:          3072,
		totalFiles:         2,
		scanState:          scanComplete,
		filesScanned:       &files,
		dirsScanned:        &dirs,
		bytesScanned:       &bytes,
		currentPath:        &current,
		multiSelected:      map[string]bool{stalePath: true},
		largeMultiSelected: map[string]bool{stalePath: true},
		cache: map[string]historyEntry{
			dir: {
				Path:       dir,
				Entries:    entries,
				LargeFiles: large,
				TotalSize:  3072,
				TotalFiles: 2,
				State:      scanComplete,
			},
		},
	}
}

// Verify the initial reset, then isolate the failure handler from it.
func reselectDuringRescan(t *testing.T, m *model) {
	t.Helper()
	if !m.scanning || len(m.multiSelected) != 0 || len(m.largeMultiSelected) != 0 {
		t.Fatalf("rescan did not start with empty selections: scanning=%v entries=%v large=%v", m.scanning, m.multiSelected, m.largeMultiSelected)
	}
	m.multiSelected[filepath.Join(m.path, "stale.bin")] = true
	m.largeMultiSelected[filepath.Join(m.path, "stale.bin")] = true
}

func assertFailedRescanSafe(t *testing.T, m model) {
	t.Helper()
	if len(m.multiSelected) != 0 || len(m.largeMultiSelected) != 0 {
		t.Fatalf("stale selections: entries=%v large=%v", m.multiSelected, m.largeMultiSelected)
	}
	for _, large := range []bool{false, true} {
		m.showLargeFiles = large
		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		after := updated.(model)
		if after.deleteConfirm || after.deleteTarget != nil || after.deleting {
			t.Fatalf("Backspace armed deletion after failed rescan (large=%v)", large)
		}
	}
}

func TestManualRefreshFailureClearsStaleRowsAndCache(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)

	dir := filepath.Join(home, "target")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	stalePath := filepath.Join(dir, "stale.bin")
	if err := os.WriteFile(stalePath, make([]byte, 2048), 0o644); err != nil {
		t.Fatal(err)
	}

	t.Run("real unreadable directory", func(t *testing.T) {
		m := newPopulatedDirModel(dir)
		m.entries = m.entries[:1]
		m.entriesAll = m.entriesAll[:1]

		if err := os.Chmod(dir, 0o000); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Chmod(dir, 0o700) })
		if _, err := os.ReadDir(dir); err == nil {
			t.Skip("current user can read 000 directory")
		}

		updated, cmd := m.updateKey(tea.KeyPressMsg{Code: 'r', Text: "r"})
		m = updated.(model)
		if _, ok := m.cache[dir]; ok {
			t.Fatalf("expected manual refresh to invalidate m.cache[%q] before scan", dir)
		}

		startMsg := extractLiveScanStartMsg(t, cmd)
		reselectDuringRescan(t, &m)
		updated, _ = m.Update(startMsg)
		m = updated.(model)
		assertFailedRescanSafe(t, m)

		if m.scanning {
			t.Fatal("expected scanning to stop after failed refresh")
		}
		if len(m.entries) != 0 || len(m.entriesAll) != 0 || len(m.largeFiles) != 0 || len(m.largeFilesAll) != 0 {
			t.Fatalf("expected stale rows cleared after failed refresh, got entries=%+v large=%+v", m.entries, m.largeFiles)
		}
		if m.totalSize != 0 || m.totalFiles != 0 || m.scanState != scanUnavailable {
			t.Fatalf("expected cleared totals and scanUnavailable, got size=%d files=%d state=%v", m.totalSize, m.totalFiles, m.scanState)
		}
		if _, ok := m.cache[dir]; ok {
			t.Fatalf("expected m.cache[%q] dropped after failed refresh", dir)
		}

		view := m.View().Content
		if strings.Contains(view, "stale.bin") {
			t.Fatalf("stale row stayed visible after failed manual refresh:\n%s", view)
		}
		if !strings.Contains(view, "Scan failed:") {
			t.Fatalf("expected Scan failed in View() after manual refresh failure, got:\n%s", view)
		}
		if !strings.Contains(view, "Total: unknown") {
			t.Fatalf("expected Total: unknown in View(), got:\n%s", view)
		}
	})

	t.Run("active filter does not hide scan error on manual refresh failure", func(t *testing.T) {
		m := newPopulatedDirModel(dir)
		m.entryFilter = "stale"
		m.applyEntryFilter()

		updated, _ := m.updateKey(tea.KeyPressMsg{Code: 'R', Text: "R"})
		m = updated.(model)
		reselectDuringRescan(t, &m)
		updated, _ = m.Update(liveScanStartMsg{
			id:   m.liveScanID,
			path: dir,
			err:  fs.ErrPermission,
		})
		m = updated.(model)
		assertFailedRescanSafe(t, m)

		view := m.View().Content
		if !strings.Contains(view, "Scan failed:") {
			t.Fatalf("expected Scan failed in View() even with prior filter, got:\n%s", view)
		}
		if strings.Contains(view, "No matches for") {
			t.Fatalf("stale filter hid Scan failed error:\n%s", view)
		}
	})
}

func TestPostDeleteRescanFailureClearsStaleRows(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)
	dir := filepath.Join(home, "delete-target")

	for _, tc := range []struct {
		name    string
		failMsg func(id int64, path string) tea.Msg
	}{
		{
			name: "liveScanStartMsg error",
			failMsg: func(id int64, path string) tea.Msg {
				return liveScanStartMsg{id: id, path: path, err: fs.ErrPermission}
			},
		},
		{
			name: "scanResultMsg error",
			failMsg: func(id int64, path string) tea.Msg {
				return scanResultMsg{id: id, path: path, err: fs.ErrPermission}
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := newPopulatedDirModel(dir)
			removedPath := filepath.Join(dir, "stale.bin")

			updated, cmd := m.Update(deleteProgressMsg{
				done:         true,
				count:        1,
				removedPaths: []string{removedPath},
			})
			m = updated.(model)
			if cmd == nil || !m.scanning || m.liveScanID == 0 {
				t.Fatalf("expected post-delete rescan to start: cmd=%v scanning=%v id=%d", cmd != nil, m.scanning, m.liveScanID)
			}

			reselectDuringRescan(t, &m)
			updated, _ = m.Update(tc.failMsg(m.liveScanID, dir))
			m = updated.(model)
			assertFailedRescanSafe(t, m)

			if m.scanning {
				t.Fatal("expected scanning to stop after failed post-delete rescan")
			}
			if len(m.entries) != 0 || len(m.entriesAll) != 0 || len(m.largeFiles) != 0 || len(m.largeFilesAll) != 0 {
				t.Fatalf("expected stale rows cleared after post-delete rescan failure, got entries=%+v large=%+v", m.entries, m.largeFiles)
			}
			if m.totalSize != 0 || m.scanState != scanUnavailable {
				t.Fatalf("expected zero total and scanUnavailable, got size=%d state=%v", m.totalSize, m.scanState)
			}
			if _, ok := m.cache[dir]; ok {
				t.Fatalf("expected m.cache[%q] dropped after post-delete rescan failure", dir)
			}

			view := m.View().Content
			if strings.Contains(view, "sibling.bin") {
				t.Fatalf("remaining stale row stayed visible after post-delete rescan failure:\n%s", view)
			}
			if !strings.Contains(view, "Scan failed:") {
				t.Fatalf("expected Scan failed in View(), got:\n%s", view)
			}
		})
	}
}

func TestWindowResizeReclampsEntryAndLargeScrollOffsets(t *testing.T) {
	dir := "/tmp/resize-fixture"
	const itemCount = 40
	entries := make([]dirEntry, itemCount)
	largeFiles := make([]fileEntry, itemCount)
	for i := range itemCount {
		name := fmt.Sprintf("item-%02d.bin", i)
		p := filepath.Join(dir, name)
		size := int64(itemCount-i) * 1024
		entries[i] = dirEntry{Name: name, Path: p, Size: size}
		largeFiles[i] = fileEntry{Name: name, Path: p, Size: size}
	}

	m := model{
		path:               dir,
		width:              100,
		height:             30,
		entries:            entries,
		entriesAll:         entries,
		largeFiles:         largeFiles,
		largeFilesAll:      largeFiles,
		totalSize:          1 << 20,
		selected:           18,
		offset:             0,
		largeSelected:      18,
		largeOffset:        0,
		multiSelected:      make(map[string]bool),
		largeMultiSelected: make(map[string]bool),
	}

	// Shrink height so index 18 would fall outside [0, viewport) without re-clamping.
	updated, _ := m.Update(tea.WindowSizeMsg{Width: 100, Height: 12})
	m = updated.(model)

	entryVP := m.listViewport(false)
	if m.offset <= 0 || m.selected < m.offset || m.selected >= m.offset+entryVP {
		t.Fatalf("entry selection %d outside resized viewport [%d, %d)", m.selected, m.offset, m.offset+entryVP)
	}
	if view := m.View().Content; !strings.Contains(view, "item-18.bin") {
		t.Fatalf("selected entry missing from View() after shrink:\n%s", view)
	}

	largeVP := m.listViewport(true)
	if m.largeOffset <= 0 || m.largeSelected < m.largeOffset || m.largeSelected >= m.largeOffset+largeVP {
		t.Fatalf("large-file selection %d outside resized viewport [%d, %d)", m.largeSelected, m.largeOffset, m.largeOffset+largeVP)
	}
	m.showLargeFiles = true
	if view := m.View().Content; !strings.Contains(view, "item-18.bin") {
		t.Fatalf("selected large file missing from View() after shrink:\n%s", view)
	}

	// Grow height beyond list length so an old scroll offset clamps back down to 0.
	short := entries[:12]
	shortLarge := largeFiles[:12]
	m.showLargeFiles = false
	m.entries = short
	m.entriesAll = short
	m.largeFiles = shortLarge
	m.largeFilesAll = shortLarge
	m.selected = 11
	m.offset = 6
	m.largeSelected = 11
	m.largeOffset = 5

	updated, _ = m.Update(tea.WindowSizeMsg{Width: 100, Height: 30})
	m = updated.(model)
	if m.offset != 0 {
		t.Fatalf("expected entry offset clamped to 0 after growing terminal, got %d", m.offset)
	}
	if m.largeOffset != 0 {
		t.Fatalf("expected large-file offset clamped to 0 after growing terminal, got %d", m.largeOffset)
	}
}
