//go:build darwin

package main

import (
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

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
		updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeySpace})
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

func TestEnterUncachedDirClearsParentRowsAndScanFailureCannotDeleteParent(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	parentDir := t.TempDir()
	keepPath := filepath.Join(parentDir, "keep.bin")
	lockedPath := filepath.Join(parentDir, "locked")

	newParentModel := func() model {
		var filesScanned, dirsScanned, bytesScanned int64
		entries := []dirEntry{
			{Name: "locked", Path: lockedPath, Size: 512, IsDir: true},
			{Name: "keep.bin", Path: keepPath, Size: 4096, IsDir: false},
		}
		large := []fileEntry{
			{Name: "keep.bin", Path: keepPath, Size: 4096},
		}
		return model{
			width:              100,
			height:             30,
			path:               parentDir,
			isOverview:         false,
			entriesAll:         entries,
			entries:            entries,
			largeFilesAll:      large,
			largeFiles:         large,
			totalSize:          4608,
			totalFiles:         2,
			selected:           0, // locked/
			cache:              make(map[string]historyEntry),
			multiSelected:      make(map[string]bool),
			largeMultiSelected: make(map[string]bool),
			filesScanned:       &filesScanned,
			dirsScanned:        &dirsScanned,
			bytesScanned:       &bytesScanned,
		}
	}

	t.Run("liveScanStartMsg failure does not expose parent rows or allow deleting them", func(t *testing.T) {
		m := newParentModel()
		updated, _ := m.enterSelectedDir()
		m = updated.(model)

		if m.path != lockedPath {
			t.Fatalf("path = %q, want %q", m.path, lockedPath)
		}
		if len(m.entries) != 0 || len(m.entriesAll) != 0 {
			t.Fatalf("parent entries leaked into uncached child: entries=%+v entriesAll=%+v", m.entries, m.entriesAll)
		}
		if len(m.largeFiles) != 0 || len(m.largeFilesAll) != 0 {
			t.Fatalf("parent largeFiles leaked into uncached child: largeFiles=%+v", m.largeFiles)
		}
		if m.totalSize != 0 || m.totalFiles != 0 {
			t.Fatalf("parent totals leaked: totalSize=%d totalFiles=%d", m.totalSize, m.totalFiles)
		}

		updated, _ = m.Update(liveScanStartMsg{
			id:   m.liveScanID,
			path: lockedPath,
			err:  fs.ErrPermission,
		})
		m = updated.(model)

		view := m.View().Content
		if strings.Contains(view, "keep.bin") {
			t.Fatalf("parent file leaked into failed child view:\n%s", view)
		}
		if !strings.Contains(view, "Scan failed:") {
			t.Fatalf("expected scan error in view, got:\n%s", view)
		}
		if strings.Contains(view, "Empty directory") {
			t.Fatalf("failed scan must not render as Empty directory:\n%s", view)
		}

		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if m.deleteConfirm || m.deleteTarget != nil {
			t.Fatalf("Backspace after scan failure must not target parent file: confirm=%v target=%+v", m.deleteConfirm, m.deleteTarget)
		}

		// Navigating back must still restore the parent directory snapshot.
		updated, _ = m.goBack()
		m = updated.(model)
		if m.path != parentDir || len(m.entries) != 2 {
			t.Fatalf("goBack did not restore parent: path=%q entries=%d", m.path, len(m.entries))
		}
	})

	t.Run("scanResultMsg failure does not expose parent rows or allow deleting them", func(t *testing.T) {
		m := newParentModel()
		updated, _ := m.enterSelectedDir()
		m = updated.(model)

		updated, _ = m.Update(scanResultMsg{
			id:   m.liveScanID,
			path: lockedPath,
			err:  fs.ErrPermission,
		})
		m = updated.(model)

		if len(m.entries) != 0 {
			t.Fatalf("expected no entries after scanResultMsg failure, got %+v", m.entries)
		}
		view := m.View().Content
		if strings.Contains(view, "keep.bin") {
			t.Fatalf("parent file leaked into failed child view:\n%s", view)
		}
		if !strings.Contains(view, "Scan failed:") {
			t.Fatalf("expected scan error in view, got:\n%s", view)
		}

		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if m.deleteConfirm || m.deleteTarget != nil {
			t.Fatalf("Backspace after scanResultMsg failure must not enter deleteConfirm: confirm=%v target=%+v", m.deleteConfirm, m.deleteTarget)
		}
	})

	t.Run("stale cached rows are dropped when their refresh fails", func(t *testing.T) {
		m := newParentModel()
		oldPath := filepath.Join(lockedPath, "old.bin")
		m.cache[lockedPath] = historyEntry{
			Path:         lockedPath,
			Entries:      []dirEntry{{Name: "old.bin", Path: oldPath, Size: 2048}},
			TotalSize:    2048,
			TotalFiles:   1,
			NeedsRefresh: true,
		}
		updated, _ := m.enterSelectedDir()
		m = updated.(model)
		if !m.viewNeedsRefresh || len(m.entries) != 1 {
			t.Fatalf("expected cached rows shown while refresh is pending: refresh=%v entries=%+v", m.viewNeedsRefresh, m.entries)
		}

		updated, _ = m.Update(liveScanStartMsg{
			id:   m.liveScanID,
			path: lockedPath,
			err:  fs.ErrPermission,
		})
		m = updated.(model)

		view := m.View().Content
		if strings.Contains(view, "old.bin") {
			t.Fatalf("stale cached row stayed visible after its refresh failed:\n%s", view)
		}
		if !strings.Contains(view, "Scan failed:") || !strings.Contains(view, "Total: unknown") {
			t.Fatalf("expected scan error and unknown total after failed refresh, got:\n%s", view)
		}
		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if m.deleteConfirm || m.deleteTarget != nil {
			t.Fatalf("Backspace must not target a stale cached row after its refresh failed: confirm=%v target=%+v", m.deleteConfirm, m.deleteTarget)
		}
	})

	t.Run("real unreadable child directory shows scan failure and blocks Backspace", func(t *testing.T) {
		if err := os.WriteFile(keepPath, []byte("keep-me"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(lockedPath, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(lockedPath, 0o000); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Chmod(lockedPath, 0o700) })
		if _, err := os.ReadDir(lockedPath); err == nil {
			t.Skip("current user can read 000 directory")
		}

		m := newParentModel()
		updated, cmd := m.enterSelectedDir()
		m = updated.(model)
		if cmd == nil {
			t.Fatal("expected scan command for uncached child")
		}
		var startMsg tea.Msg
		if batch, ok := cmd().(tea.BatchMsg); ok {
			for _, sub := range batch {
				if sub == nil {
					continue
				}
				msg := sub()
				if _, isStart := msg.(liveScanStartMsg); isStart {
					startMsg = msg
					break
				}
			}
		}
		if startMsg == nil {
			t.Fatal("expected liveScanStartMsg from enterSelectedDir command batch")
		}

		updated, _ = m.Update(startMsg)
		m = updated.(model)
		if m.scanning {
			t.Fatal("expected scanning to stop after unreadable child failure")
		}
		view := m.View().Content
		if strings.Contains(view, "keep.bin") {
			t.Fatalf("parent file leaked into real unreadable child view:\n%s", view)
		}
		if !strings.Contains(view, "Scan failed:") {
			t.Fatalf("expected Scan failed in view, got:\n%s", view)
		}
		if !strings.Contains(view, "Total: unknown") {
			t.Fatalf("expected unknown total after failed scan, got:\n%s", view)
		}
		// The renderer clips each line at the terminal width, so the reason
		// after the long path must wrap instead of running off the edge.
		var visible strings.Builder
		for line := range strings.SplitSeq(view, "\n") {
			if w := ansi.StringWidth(line); w > m.width {
				t.Fatalf("line is %d cells wide in a %d-cell terminal and will be clipped: %q", w, m.width, ansi.Strip(line))
			}
			visible.WriteString(ansi.Strip(line))
		}
		if screen := strings.Join(strings.Fields(visible.String()), ""); !strings.Contains(screen, "permissiondenied") {
			t.Fatalf("scan failure reason is not on screen:\n%s", view)
		}

		updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
		m = updated.(model)
		if m.deleteConfirm || m.deleteTarget != nil {
			t.Fatalf("Backspace must not target parent entry after real scan failure: confirm=%v target=%+v", m.deleteConfirm, m.deleteTarget)
		}
	})
}
