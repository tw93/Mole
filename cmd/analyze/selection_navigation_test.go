package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

func TestFailedDirectoryScanDropsStaleRows(t *testing.T) {
	for _, tt := range []struct {
		name       string
		staleCache bool
	}{
		{name: "uncached child"},
		{name: "stale cached child", staleCache: true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			t.Setenv("XDG_CACHE_HOME", filepath.Join(home, "cache"))
			t.Setenv("XDG_DATA_HOME", filepath.Join(home, "data"))

			parent := t.TempDir()
			child := filepath.Join(parent, "child")
			keep := filepath.Join(parent, "keep.txt")
			cachedFile := filepath.Join(child, "previous.txt")
			if err := os.Mkdir(child, 0o700); err != nil {
				t.Fatal(err)
			}
			for _, path := range []string{keep, cachedFile} {
				if err := os.WriteFile(path, []byte("keep"), 0o600); err != nil {
					t.Fatal(err)
				}
			}

			m := newModel(parent, false)
			m.scanning = false
			m.tickRunning = true // The existing tick leaves just the scan command to run.
			m.entriesAll = []dirEntry{
				{Name: "keep.txt", Path: keep, Size: 4},
				{Name: "child", Path: child, Size: 4, IsDir: true},
			}
			m.entries = m.entriesAll
			m.largeFilesAll = []fileEntry{{Name: "keep.txt", Path: keep, Size: 4}}
			m.largeFiles = m.largeFilesAll
			m.totalSize, m.totalFiles, m.selected = 8, 2, 1
			if tt.staleCache {
				m.cache[child] = historyEntry{
					Path:         child,
					Entries:      []dirEntry{{Name: "previous.txt", Path: cachedFile, Size: 4}},
					LargeFiles:   []fileEntry{{Name: "previous.txt", Path: cachedFile, Size: 4}},
					TotalSize:    4,
					TotalFiles:   1,
					NeedsRefresh: true,
				}
			}

			// Move the child after the parent listing was built so the real scan
			// fails at ReadDir on both privileged and unprivileged test runners.
			if err := os.Rename(child, filepath.Join(parent, "moved-child")); err != nil {
				t.Fatal(err)
			}
			updated, scan := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
			m = updated.(model)
			if m.path != child || !m.scanning || scan == nil {
				t.Fatalf("Enter did not start the child scan: path=%q scanning=%v command=%v", m.path, m.scanning, scan != nil)
			}
			if tt.staleCache {
				if len(m.entries) != 1 || m.entries[0].Path != cachedFile || !m.viewNeedsRefresh {
					t.Fatalf("refresh did not start with the cached child listing: %v", m.entries)
				}
			} else if len(m.entries) != 0 || len(m.largeFiles) != 0 {
				t.Errorf("uncached child kept rows from the parent while starting its scan")
			}
			start, ok := scan().(liveScanStartMsg)
			if !ok || start.id != m.liveScanID || start.path != child || !os.IsNotExist(start.err) {
				t.Fatalf("expected the active child scan to fail at its missing path, got %+v", start)
			}
			t.Logf("active child scan returned %v", start.err)
			updated, cmd := m.Update(start)
			m = updated.(model)
			if m.scanning || m.liveScanID != 0 || cmd != nil || !strings.HasPrefix(m.status, "Scan failed: ") {
				t.Fatalf("scan failure did not settle: scanning=%v id=%d command=%v status=%q", m.scanning, m.liveScanID, cmd != nil, m.status)
			}
			if len(m.entriesAll)+len(m.entries)+len(m.largeFilesAll)+len(m.largeFiles) != 0 ||
				m.viewNeedsRefresh || m.totalSize != 0 || m.totalFiles != 0 || m.scanState != scanUnavailable {
				t.Errorf("scan failure kept listing data: rows=%v top=%v refresh=%v size=%d files=%d state=%v",
					m.entries, m.largeFiles, m.viewNeedsRefresh, m.totalSize, m.totalFiles, m.scanState)
			}

			for _, topFiles := range []bool{false, true} {
				view := m
				if topFiles {
					updated, _ := view.Update(tea.KeyPressMsg{Code: 't', Text: "t"})
					view = updated.(model)
					if !view.showLargeFiles {
						t.Fatal("could not switch to the Top Files view")
					}
				}
				view.width, view.height = 44, 30
				screen := strings.Join(strings.Fields(ansi.Strip(view.View().Content)), " ")
				if !strings.Contains(screen, "Scan failed:") || !strings.Contains(screen, "no such file or directory") ||
					strings.Contains(screen, "Empty directory") || strings.Contains(screen, "No large files found") {
					t.Errorf("failed scan reason missing from view (top files=%v): %s", topFiles, screen)
				}
				updated, cmd := view.Update(tea.KeyPressMsg{Code: tea.KeyBackspace})
				confirmation := updated.(model)
				if confirmation.deleteConfirm || confirmation.deleteTarget != nil || cmd != nil {
					t.Errorf("Backspace opened confirmation after the scan failure (top files=%v): %+v", topFiles, confirmation.deleteTarget)
				}
				// Inspect the transition only. Never execute a returned action.
				updated, cmd = confirmation.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
				afterEnter := updated.(model)
				if afterEnter.deleting || afterEnter.path != child || cmd != nil {
					t.Errorf("Enter scheduled an action after the scan failure (top files=%v): deleting=%v path=%q command=%v",
						topFiles, afterEnter.deleting, afterEnter.path, cmd != nil)
				}
			}

			updated, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEsc})
			back := updated.(model)
			if back.path != parent || back.scanning || cmd != nil || len(back.entries) != 2 || back.entries[back.selected].Path != child {
				t.Fatalf("Escape did not restore the parent listing: path=%q rows=%v selection=%d", back.path, back.entries, back.selected)
			}
			if strings.Contains(back.View().Content, "Scan failed:") {
				t.Error("returning to the parent kept the child scan error")
			}
			if data, err := os.ReadFile(keep); err != nil || string(data) != "keep" {
				t.Fatalf("parent file changed: data=%q err=%v", data, err)
			}
		})
	}
}

func TestGoBackClearsSelectionAndPreventsSilentChildDelete(t *testing.T) {
	root := t.TempDir()
	child := filepath.Join(root, "child")
	if err := os.MkdirAll(child, 0o755); err != nil {
		t.Fatal(err)
	}
	keepFile := filepath.Join(child, "keep.txt")
	if err := os.WriteFile(keepFile, []byte("important"), 0o644); err != nil {
		t.Fatal(err)
	}

	t.Run("goBack to parent with empty entries ignores Backspace and Enter", func(t *testing.T) {
		var filesScanned, dirsScanned, bytesScanned int64
		m := model{
			path:       child,
			entriesAll: []dirEntry{{Name: "keep.txt", Path: keepFile, Size: 9}},
			entries:    []dirEntry{{Name: "keep.txt", Path: keepFile, Size: 9}},
			largeFilesAll: []fileEntry{
				{Name: "keep.txt", Path: keepFile, Size: 9},
			},
			largeFiles: []fileEntry{
				{Name: "keep.txt", Path: keepFile, Size: 9},
			},
			multiSelected:      map[string]bool{},
			largeMultiSelected: map[string]bool{keepFile: true},
			history: []historyEntry{
				{Path: root, Entries: nil, TotalSize: 9},
			},
			filesScanned: &filesScanned,
			dirsScanned:  &dirsScanned,
			bytesScanned: &bytesScanned,
			width:        120,
			height:       40,
		}

		// Select child file with Space.
		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace, Text: " "})
		m = updated.(model)
		if !m.multiSelected[keepFile] {
			t.Fatalf("expected Space to select %s, got %v", keepFile, m.multiSelected)
		}

		// Navigate back to parent.
		updated, _ = m.goBack()
		m = updated.(model)
		if m.path != root {
			t.Fatalf("goBack() path = %q, want %q", m.path, root)
		}
		if len(m.multiSelected) != 0 || len(m.largeMultiSelected) != 0 {
			t.Fatalf("goBack() left stale selection: entries=%v large=%v", m.multiSelected, m.largeMultiSelected)
		}

		// Backspace must not enter delete confirm and Enter must not delete keep.txt.
		updated, cmd := m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if m.deleteConfirm || m.deleteTarget != nil || cmd != nil {
			t.Fatalf("Backspace after goBack entered deleteConfirm=%v target=%+v cmd=%v", m.deleteConfirm, m.deleteTarget, cmd != nil)
		}
		updated, cmd = m.updateKey(tea.KeyPressMsg{Code: tea.KeyEnter})
		m = updated.(model)
		if m.deleting || cmd != nil {
			t.Fatalf("Enter after goBack started deletion: deleting=%v cmd=%v", m.deleting, cmd != nil)
		}
		if _, err := os.Stat(keepFile); err != nil {
			t.Fatalf("child file was unexpectedly affected: %v", err)
		}
	})

	t.Run("goBack to overview clears selection and refuses delete", func(t *testing.T) {
		home := t.TempDir()
		t.Setenv("HOME", home)
		resetOverviewSnapshotForTest()
		t.Cleanup(resetOverviewSnapshotForTest)

		var filesScanned, dirsScanned, bytesScanned int64
		m := model{
			path:               child,
			entriesAll:         []dirEntry{{Name: "keep.txt", Path: keepFile, Size: 9}},
			entries:            []dirEntry{{Name: "keep.txt", Path: keepFile, Size: 9}},
			multiSelected:      map[string]bool{},
			largeMultiSelected: map[string]bool{keepFile: true},
			history: []historyEntry{
				{
					Path:       "/",
					IsOverview: true,
					Entries:    []dirEntry{{Name: "Home", Path: home, IsDir: true, Size: 100}},
					TotalSize:  100,
				},
			},
			filesScanned: &filesScanned,
			dirsScanned:  &dirsScanned,
			bytesScanned: &bytesScanned,
			width:        120,
			height:       40,
		}

		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace})
		m = updated.(model)
		if !m.multiSelected[keepFile] {
			t.Fatalf("expected Space to select %s", keepFile)
		}

		updated, _ = m.goBack()
		m = updated.(model)
		if !m.inOverviewMode() {
			t.Fatalf("expected overview mode after goBack, got path %q", m.path)
		}
		if len(m.multiSelected) != 0 || len(m.largeMultiSelected) != 0 {
			t.Fatalf("goBack() to overview left stale selection: entries=%v large=%v", m.multiSelected, m.largeMultiSelected)
		}

		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if m.deleteConfirm || m.deleteTarget != nil {
			t.Fatalf("Backspace in overview entered deleteConfirm=%v target=%+v", m.deleteConfirm, m.deleteTarget)
		}
	})

	t.Run("goBack to populated parent targets visible row not child file", func(t *testing.T) {
		var filesScanned, dirsScanned, bytesScanned int64
		parentEntries := []dirEntry{
			{Name: "child", Path: child, Size: 9, IsDir: true},
		}
		m := model{
			path:          child,
			entriesAll:    []dirEntry{{Name: "keep.txt", Path: keepFile, Size: 9}},
			entries:       []dirEntry{{Name: "keep.txt", Path: keepFile, Size: 9}},
			multiSelected: map[string]bool{},
			history: []historyEntry{
				{Path: root, Entries: parentEntries, TotalSize: 9},
			},
			filesScanned: &filesScanned,
			dirsScanned:  &dirsScanned,
			bytesScanned: &bytesScanned,
			width:        120,
			height:       40,
		}

		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace})
		m = updated.(model)
		updated, _ = m.goBack()
		m = updated.(model)
		if len(m.multiSelected) != 0 {
			t.Fatalf("goBack() left stale selection: %v", m.multiSelected)
		}

		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if !m.deleteConfirm || m.deleteTarget == nil || m.deleteTarget.Path != child {
			t.Fatalf("expected visible delete target %q, got confirm=%v target=%+v", child, m.deleteConfirm, m.deleteTarget)
		}
		if !strings.Contains(m.View().Content, "Move to Trash:") {
			t.Fatalf("expected visible Move to Trash confirmation bar, got:\n%s", m.View().Content)
		}
	})
}

func TestSwitchToOverviewModeClearsSelection(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	m := newModel(home, false)
	defer func() {
		m.cancelLiveScan()
		m.cancelOverviewScans(nil)
		m.cancelBackgroundCacheWrites(nil)
	}()
	m.scanning = false
	m.multiSelected = map[string]bool{filepath.Join(home, "a.txt"): true}
	m.largeMultiSelected = map[string]bool{filepath.Join(home, "big.bin"): true}

	_ = m.switchToOverviewMode()
	if !m.inOverviewMode() {
		t.Fatalf("expected overview mode after switchToOverviewMode, got path %q", m.path)
	}
	if len(m.multiSelected) != 0 {
		t.Fatalf("switchToOverviewMode() left multiSelected=%v", m.multiSelected)
	}
	if len(m.largeMultiSelected) != 0 {
		t.Fatalf("switchToOverviewMode() left largeMultiSelected=%v", m.largeMultiSelected)
	}
	if m.deleteConfirm || m.deleteTarget != nil {
		t.Fatalf("switchToOverviewMode() left delete state confirm=%v target=%+v", m.deleteConfirm, m.deleteTarget)
	}
}

func TestLeavingLargeFilesClearsLargeMultiSelected(t *testing.T) {
	keys := []struct {
		name string
		msg  tea.KeyPressMsg
	}{
		{name: "b", msg: tea.KeyPressMsg{Code: 'b', Text: "b"}},
		{name: "left", msg: tea.KeyPressMsg{Code: tea.KeyLeft}},
		{name: "h", msg: tea.KeyPressMsg{Code: 'h', Text: "h"}},
		{name: "t", msg: tea.KeyPressMsg{Code: 't', Text: "t"}},
	}

	for _, tc := range keys {
		t.Run(tc.name, func(t *testing.T) {
			m := topFilesFixture()
			m.entriesAll = []dirEntry{{Name: "dir", Path: "/tmp/p/dir", Size: 600, IsDir: true}}
			m.entries = m.entriesAll

			// Select a file in Top Files view with Space.
			updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace})
			m = updated.(model)
			if len(m.largeMultiSelected) != 1 {
				t.Fatalf("expected 1 selected large file, got %v", m.largeMultiSelected)
			}

			updated, _ = m.updateKey(tc.msg)
			m = updated.(model)
			if m.showLargeFiles {
				t.Fatalf("key %s did not leave Top Files view", tc.name)
			}
			if len(m.largeMultiSelected) != 0 {
				t.Fatalf("key %s left stale largeMultiSelected=%v", tc.name, m.largeMultiSelected)
			}
		})
	}
}

func TestDeleteConfirmPrunesStaleSelectionAndRequiresVisibleTarget(t *testing.T) {
	t.Run("directory view rejects stale-only multiSelected", func(t *testing.T) {
		m := treeFixture()
		stalePath := "/tmp/other/secret.txt"
		m.multiSelected = map[string]bool{stalePath: true}

		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if m.deleteConfirm || m.deleteTarget != nil {
			t.Fatalf("stale-only selection must not enter delete confirm: confirm=%v target=%+v", m.deleteConfirm, m.deleteTarget)
		}
		if len(m.multiSelected) != 0 {
			t.Fatalf("stale-only selection must be pruned, got %v", m.multiSelected)
		}
		if strings.Contains(m.View().Content, "Move to Trash:") {
			t.Fatalf("unexpected Move to Trash prompt in view:\n%s", m.View().Content)
		}

		// Pressing Enter afterward must not trigger deletion of stalePath.
		updated, cmd := m.updateKey(tea.KeyPressMsg{Code: tea.KeyEnter})
		m = updated.(model)
		if m.deleting {
			t.Fatalf("Enter after pruned stale selection unexpectedly started deletion (cmd=%v)", cmd != nil)
		}
	})

	t.Run("directory view prunes stale path and keeps visible selection", func(t *testing.T) {
		m := treeFixture()
		stalePath := "/tmp/other/secret.txt"
		visiblePath := "/tmp/p/logs"
		m.multiSelected = map[string]bool{stalePath: true, visiblePath: true}

		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if !m.deleteConfirm || m.deleteTarget == nil || m.deleteTarget.Path != visiblePath {
			t.Fatalf("expected delete confirm targeting %q, got confirm=%v target=%+v", visiblePath, m.deleteConfirm, m.deleteTarget)
		}
		if len(m.multiSelected) != 1 || !m.multiSelected[visiblePath] || m.multiSelected[stalePath] {
			t.Fatalf("expected only %q in multiSelected, got %v", visiblePath, m.multiSelected)
		}
		if !strings.Contains(m.View().Content, "Move to Trash:") {
			t.Fatalf("expected visible Move to Trash prompt, got:\n%s", m.View().Content)
		}
	})

	t.Run("large files view rejects stale-only largeMultiSelected", func(t *testing.T) {
		m := topFilesFixture()
		m.largeMultiSelected = map[string]bool{"/tmp/other/stale.mp4": true}

		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyDelete})
		m = updated.(model)
		if m.deleteConfirm || m.deleteTarget != nil {
			t.Fatalf("stale-only large selection must not enter delete confirm: confirm=%v target=%+v", m.deleteConfirm, m.deleteTarget)
		}
		if len(m.largeMultiSelected) != 0 {
			t.Fatalf("stale-only large selection must be pruned, got %v", m.largeMultiSelected)
		}

		updated, cmd := m.updateKey(tea.KeyPressMsg{Code: tea.KeyEnter})
		m = updated.(model)
		if m.deleting || cmd != nil {
			t.Fatalf("Enter after pruned large selection started deletion: deleting=%v cmd=%v", m.deleting, cmd != nil)
		}
	})

	t.Run("large files view prunes stale path and keeps visible selection", func(t *testing.T) {
		m := topFilesFixture()
		stalePath := "/tmp/other/stale.mp4"
		visiblePath := "/tmp/p/beta.mp4"
		m.largeMultiSelected = map[string]bool{stalePath: true, visiblePath: true}

		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if !m.deleteConfirm || m.deleteTarget == nil || m.deleteTarget.Path != visiblePath {
			t.Fatalf("expected delete confirm targeting %q, got confirm=%v target=%+v", visiblePath, m.deleteConfirm, m.deleteTarget)
		}
		if len(m.largeMultiSelected) != 1 || !m.largeMultiSelected[visiblePath] || m.largeMultiSelected[stalePath] {
			t.Fatalf("expected only %q in largeMultiSelected, got %v", visiblePath, m.largeMultiSelected)
		}
	})

	t.Run("confirm Enter never deletes non-visible multiSelected path", func(t *testing.T) {
		m := treeFixture()
		m.deleteConfirm = true
		m.deleteTarget = nil
		m.multiSelected = map[string]bool{"/tmp/other/secret.txt": true}

		updated, cmd := m.updateKey(tea.KeyPressMsg{Code: tea.KeyEnter})
		m = updated.(model)
		if m.deleting || cmd != nil {
			t.Fatalf("Enter in deleteConfirm must not delete non-visible path: deleting=%v cmd=%v", m.deleting, cmd != nil)
		}
		if m.status != "Nothing to move to Trash" {
			t.Fatalf("status = %q, want %q", m.status, "Nothing to move to Trash")
		}
	})
}
