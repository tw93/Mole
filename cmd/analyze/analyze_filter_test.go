//go:build darwin

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
)

func topFilesFixture() model {
	files := []fileEntry{
		{Name: "alpha.mp4", Path: "/tmp/p/alpha.mp4", Size: 300},
		{Name: "photo.jpg", Path: "/tmp/p/photo.jpg", Size: 200},
		{Name: "beta.mp4", Path: "/tmp/p/beta.mp4", Size: 100},
	}
	cloned := make([]fileEntry, len(files))
	copy(cloned, files)
	return model{
		path:               "/tmp/p",
		showLargeFiles:     true,
		largeFilesAll:      files,
		largeFiles:         cloned,
		largeMultiSelected: map[string]bool{},
		height:             40,
		width:              120,
	}
}

func filterKey(t *testing.T, m model, msg tea.KeyPressMsg) (model, tea.Cmd) {
	t.Helper()
	updated, cmd := m.updateKey(msg)
	got, ok := updated.(model)
	if !ok {
		t.Fatalf("expected model, got %T", updated)
	}
	return got, cmd
}

func filterRune(t *testing.T, m model, r rune) (model, tea.Cmd) {
	t.Helper()
	return filterKey(t, m, tea.KeyPressMsg{Code: r, Text: string(r)})
}

func filterType(t *testing.T, m model, s string) model {
	t.Helper()
	for _, r := range s {
		m, _ = filterRune(t, m, r)
	}
	return m
}

func TestLargeFilterNarrowsApplyAndClear(t *testing.T) {
	m := topFilesFixture()

	m, _ = filterRune(t, m, '/')
	if !m.largeFiltering {
		t.Fatalf("expected to enter filter input mode")
	}

	m = filterType(t, m, "mp4")
	if len(m.largeFiles) != 2 {
		t.Fatalf("want 2 matches for mp4, got %d", len(m.largeFiles))
	}

	// Enter applies the filter and returns to navigation, keeping the subset.
	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEnter})
	if m.largeFiltering {
		t.Fatalf("Enter should exit input mode")
	}
	if len(m.largeFiles) != 2 {
		t.Fatalf("filter should persist after Enter, got %d", len(m.largeFiles))
	}

	// Esc clears the filter and restores the full list.
	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEsc})
	if m.largeFilter != "" {
		t.Fatalf("Esc should clear the query, got %q", m.largeFilter)
	}
	if len(m.largeFiles) != 3 {
		t.Fatalf("want full list of 3 after clear, got %d", len(m.largeFiles))
	}
}

func TestLargeFilterSwallowsNavigationKeys(t *testing.T) {
	m := topFilesFixture()
	m, _ = filterRune(t, m, '/')

	// 'q' would normally quit; while filtering it must edit the query instead.
	m, cmd := filterRune(t, m, 'q')
	if cmd != nil {
		t.Fatalf("q while filtering must not emit a command (no quit)")
	}
	if m.largeFilter != "q" {
		t.Fatalf("q should append to the query, got %q", m.largeFilter)
	}
}

func TestLargeFilterBackspaceEditsQuery(t *testing.T) {
	m := topFilesFixture()
	m, _ = filterRune(t, m, '/')
	m = filterType(t, m, "mp")

	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyBackspace})
	if m.largeFilter != "m" {
		t.Fatalf("backspace should trim the query to 'm', got %q", m.largeFilter)
	}
}

func TestLargeFilterClearsMultiSelectOnQueryChange(t *testing.T) {
	m := topFilesFixture()
	m.largeMultiSelected = map[string]bool{"/tmp/p/photo.jpg": true}

	m, _ = filterRune(t, m, '/')
	m = filterType(t, m, "a")

	if len(m.largeMultiSelected) != 0 {
		t.Fatalf("changing the query should clear multi-selection, got %d", len(m.largeMultiSelected))
	}
}

func TestLargeFilterClampsSelection(t *testing.T) {
	m := topFilesFixture()
	m.largeSelected = 2 // beta.mp4 in the full list

	m, _ = filterRune(t, m, '/')
	m = filterType(t, m, "photo") // single match, full index 1

	if len(m.largeFiles) != 1 {
		t.Fatalf("want 1 match for photo, got %d", len(m.largeFiles))
	}
	if m.largeSelected != 0 {
		t.Fatalf("selection should clamp into the visible range, got %d", m.largeSelected)
	}
}

func TestLargeFilterDeleteTargetsVisibleMatch(t *testing.T) {
	m := topFilesFixture()

	m, _ = filterRune(t, m, '/')
	m = filterType(t, m, "beta") // single visible match: beta.mp4 (hidden in full list at index 2)
	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEnter})

	// backspace maps to the delete action once we are out of input mode.
	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyBackspace})
	if !m.deleteConfirm {
		t.Fatalf("expected delete confirmation to open")
	}
	if m.deleteTarget == nil || m.deleteTarget.Path != "/tmp/p/beta.mp4" {
		t.Fatalf("delete must target the visible match, got %+v", m.deleteTarget)
	}
}

func TestLargeFilterIgnoredOutsideTopView(t *testing.T) {
	m := topFilesFixture()
	m.showLargeFiles = false
	m.entries = []dirEntry{{Name: "x", Path: "/tmp/p/x", Size: 1}}

	m, _ = filterRune(t, m, '/')
	if m.largeFiltering {
		t.Fatalf("'/' should do nothing outside the Top-files view")
	}
}

func treeFixture() model {
	entries := []dirEntry{
		{Name: "apps", Path: "/tmp/p/apps", Size: 300, IsDir: true},
		{Name: "logs", Path: "/tmp/p/logs", Size: 200, IsDir: true},
		{Name: "node_modules", Path: "/tmp/p/node_modules", Size: 100, IsDir: true},
	}
	var filesScanned, dirsScanned, bytesScanned int64
	return model{
		path:          "/tmp/p",
		entriesAll:    entries,
		entries:       slices.Clone(entries),
		multiSelected: map[string]bool{},
		cache:         map[string]historyEntry{},
		filesScanned:  &filesScanned,
		dirsScanned:   &dirsScanned,
		bytesScanned:  &bytesScanned,
		height:        40,
		width:         120,
	}
}

func TestEntryFilterNarrowsApplyAndClear(t *testing.T) {
	m := treeFixture()

	m, _ = filterRune(t, m, '/')
	if !m.entryFiltering {
		t.Fatalf("expected to enter directory filter input mode")
	}

	m = filterType(t, m, "s") // apps, logs, node_modules all end in 's'
	if len(m.entries) != 3 {
		t.Fatalf("want 3 matches for s, got %d", len(m.entries))
	}
	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyBackspace})
	m = filterType(t, m, "ode") // only node_modules contains "ode"
	if len(m.entries) != 1 {
		t.Fatalf("want 1 match for ode, got %d", len(m.entries))
	}

	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEsc})
	if m.entryFilter != "" {
		t.Fatalf("Esc should clear the query, got %q", m.entryFilter)
	}
	if len(m.entries) != 3 {
		t.Fatalf("want full list of 3 after clear, got %d", len(m.entries))
	}
}

func TestFiltersMatchComposedAndDecomposedAccents(t *testing.T) {
	t.Setenv("HOME", "/Users/sam")
	for _, tc := range []struct{ name, query string }{
		{"Cafe\u0301", "CAFÉ"},
		{"Café", "CAFE\u0301"},
		{"I\u0307stanbul", "İstanbul"},
	} {
		// The simulator's display name is absent from its UUID path.
		path := filepath.Join(simulatorDevicesPath(), simulatorTestUUID)
		device := dirEntry{Name: simulatorTestUUID, Path: path, IsDir: true}
		m := model{
			entriesAll:  []dirEntry{device},
			simulators:  map[string]simulatorInfo{path: {name: tc.name}},
			entryFilter: tc.query,
		}
		m.applyEntryFilter()
		if len(m.entries) != 1 || m.entries[0] != device {
			t.Errorf("name %q, query %q: got %v, want original device", tc.name, tc.query, m.entries)
		}

		file := fileEntry{Name: "photo.jpg", Path: "/Users/sam/" + tc.name + "/photo.jpg"}
		m.largeFilesAll = []fileEntry{file, {Name: "photo.jpg", Path: "/Users/sam/Cafe/photo.jpg"}}
		m.largeFilter = "~/" + tc.query + "/"
		m.applyLargeFilter()
		if len(m.largeFiles) != 1 || m.largeFiles[0] != file {
			t.Errorf("query %q: got %v, want original path %q", m.largeFilter, m.largeFiles, file.Path)
		}
	}
}

func TestEntryFilterSwallowsNavigationKeys(t *testing.T) {
	m := treeFixture()
	m, _ = filterRune(t, m, '/')

	m, cmd := filterRune(t, m, 'q')
	if cmd != nil {
		t.Fatalf("q while filtering must not emit a command (no quit)")
	}
	if m.entryFilter != "q" {
		t.Fatalf("q should append to the query, got %q", m.entryFilter)
	}
}

func TestFilterPasteOnlyEditsTheActiveQuery(t *testing.T) {
	t.Run("directory", func(t *testing.T) {
		m := treeFixture()
		m.multiSelected["/tmp/p/apps"] = true
		m, _ = filterRune(t, m, '/')
		updated, cmd := m.Update(tea.PasteMsg{Content: "node_modules"})
		m = updated.(model)
		if cmd != nil || m.entryFilter != "node_modules" || len(m.entries) != 1 || m.entries[0].Name != "node_modules" || len(m.multiSelected) != 0 {
			t.Fatalf("paste did not edit directory query and clear selection: query %q, entries %+v, selection %v", m.entryFilter, m.entries, m.multiSelected)
		}
	})
	t.Run("top files", func(t *testing.T) {
		m := topFilesFixture()
		m.largeMultiSelected["/tmp/p/alpha.mp4"] = true
		m, _ = filterRune(t, m, '/')
		updated, cmd := m.Update(tea.PasteMsg{Content: "photo"})
		m = updated.(model)
		if cmd != nil || m.largeFilter != "photo" || len(m.largeFiles) != 1 || m.largeFiles[0].Name != "photo.jpg" || len(m.largeMultiSelected) != 0 {
			t.Fatalf("paste did not edit top files query and clear selection: query %q, files %+v, selection %v", m.largeFilter, m.largeFiles, m.largeMultiSelected)
		}
	})
	t.Run("outside a filter", func(t *testing.T) {
		m := treeFixture()
		updated, cmd := m.Update(tea.PasteMsg{Content: "q"})
		m = updated.(model)
		if cmd != nil || m.entryFilter != "" || m.largeFilter != "" {
			t.Fatalf("paste outside a filter must not quit or edit a query")
		}
	})
}

func TestEntryFilterClearsMultiSelectOnQueryChange(t *testing.T) {
	m := treeFixture()
	m.multiSelected = map[string]bool{"/tmp/p/logs": true}

	m, _ = filterRune(t, m, '/')
	m = filterType(t, m, "a")

	if len(m.multiSelected) != 0 {
		t.Fatalf("changing the query should clear multi-selection, got %d", len(m.multiSelected))
	}
}

func TestEntryFilterIgnoredInOverview(t *testing.T) {
	m := treeFixture()
	m.isOverview = true
	m.path = "/"

	m, _ = filterRune(t, m, '/')
	if m.entryFiltering {
		t.Fatalf("'/' should do nothing in overview mode")
	}
}

// The load-bearing case: filter the tree, drill into a match, then go back.
// The parent must be restored in full (not the one-row filtered view) with the
// entered directory still highlighted.
func TestEntryFilterDrillInPreservesFullParentOnBack(t *testing.T) {
	m := treeFixture()
	m.cache["/tmp/p/node_modules"] = historyEntry{
		Path:      "/tmp/p/node_modules",
		Entries:   []dirEntry{{Name: "pkg", Path: "/tmp/p/node_modules/pkg", Size: 50, IsDir: true}},
		TotalSize: 50,
	}

	m, _ = filterRune(t, m, '/')
	m = filterType(t, m, "node") // single match: node_modules (full index 2)
	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEnter})
	if len(m.entries) != 1 {
		t.Fatalf("want 1 match before drilling in, got %d", len(m.entries))
	}

	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEnter}) // drill into the match
	if m.path != "/tmp/p/node_modules" {
		t.Fatalf("expected to drill into node_modules, got %s", m.path)
	}
	if m.entryFilter != "" {
		t.Fatalf("filter must be cleared after drilling in, got %q", m.entryFilter)
	}

	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEsc}) // go back to parent
	if m.path != "/tmp/p" {
		t.Fatalf("expected to return to /tmp/p, got %s", m.path)
	}
	if len(m.entries) != 3 {
		t.Fatalf("parent must be restored with all 3 entries, got %d", len(m.entries))
	}
	if m.selected < 0 || m.selected >= len(m.entries) || m.entries[m.selected].Path != "/tmp/p/node_modules" {
		t.Fatalf("entered entry should stay highlighted, selected=%d", m.selected)
	}
}

func TestEntryFilterFindsEveryChildAfterLiveScanAndCacheReload(t *testing.T) {
	for _, fixture := range []struct {
		directories bool
		count       int
	}{{false, 40}, {true, 40}, {false, 10000}} {
		t.Run(fmt.Sprintf("directories=%t/count=%d", fixture.directories, fixture.count), func(t *testing.T) {
			home := scanHome(t)
			t.Setenv("HOME", home)
			root := filepath.Join(home, "root")
			if err := os.Mkdir(root, 0o755); err != nil {
				t.Fatal(err)
			}
			count := fixture.count
			for i := range count {
				path := filepath.Join(root, fmt.Sprintf("entry-%02d", i))
				if fixture.directories {
					if err := os.Mkdir(path, 0o755); err != nil {
						t.Fatal(err)
					}
					path = filepath.Join(path, "data")
				}
				if err := os.WriteFile(path, []byte("data"), 0o644); err != nil {
					t.Fatal(err)
				}
			}

			m := newModel(root, false)
			start := m.scanFreshCmd(root)().(liveScanStartMsg)
			defer cancelAndDrainLiveScan(start)
			updated, _ := m.Update(start)
			m = updated.(model)
			m, _ = filterRune(t, m, '/')
			name := fmt.Sprintf("entry-%02d", count-1)
			m = filterType(t, m, name)
			m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEnter})
			if len(m.entries) != 1 {
				t.Fatalf("existing child missing during scan: %+v", m.entries)
			}

			result := drainLiveScanToResultMsg(t, start)
			if result.err != nil {
				t.Fatal(result.err)
			}
			updated, _ = m.Update(liveScanEventMsg{
				id: start.id, path: root, kind: liveScanComplete, result: result.result,
			})
			m = updated.(model)
			defer m.cancelBackgroundCacheWrites(nil)
			target := filepath.Join(root, name)
			if len(m.entries) != 1 || m.entries[0].Path != target {
				t.Fatalf("existing child disappeared when scan finished: %+v", m.entries)
			}
			m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEsc})
			if len(m.entries) != count {
				t.Fatalf("want all %d children after clearing filter, got %d", count, len(m.entries))
			}

			waitForTestCondition(t, "completed listing to reach disk cache", func() bool {
				_, err := loadCacheFromDisk(root)
				return err == nil
			})
			cached, err := loadCacheFromDisk(root)
			if err != nil {
				t.Fatal(err)
			}
			if len(cached.Entries) > maxEntries || cached.TotalFiles != int64(count) {
				t.Fatalf("cache must bound rows without losing measurement totals: %+v", cached)
			}

			warm := newModel(root, false)
			msg := warm.scanCmd(root)().(scanResultMsg)
			if !msg.stale {
				t.Fatal("shortened cache must refresh before becoming a browsable listing")
			}
			updated, cmd := warm.Update(msg)
			warm = updated.(model)
			fresh := runScanResultCmd(t, cmd)
			updated, _ = warm.Update(fresh)
			warm = updated.(model)
			defer warm.cancelBackgroundCacheWrites(nil)
			warm, _ = filterRune(t, warm, '/')
			warm = filterType(t, warm, name)
			if len(warm.entries) != 1 || warm.entries[0].Path != target {
				t.Fatalf("cache reload lost an existing child: %+v", warm.entries)
			}
		})
	}
}

// Deleting with no active filter must not corrupt the backing lists. Before the
// rebuild-from-backing fix, removing from both a list and its aliased view
// shifted the shared array twice, leaving a duplicated, stale entry behind.
func TestRemovePathPreservesBackingLists(t *testing.T) {
	m := treeFixture() // entriesAll aliases entries: [apps, logs, node_modules]
	m.totalSize = 600

	m.removePathFromView("/tmp/p/logs")

	if len(m.entriesAll) != 2 {
		t.Fatalf("entriesAll should drop to 2, got %d", len(m.entriesAll))
	}
	if len(m.entries) != 2 {
		t.Fatalf("entries should drop to 2, got %d", len(m.entries))
	}
	seen := map[string]int{}
	for _, e := range m.entriesAll {
		seen[e.Path]++
	}
	if seen["/tmp/p/logs"] != 0 {
		t.Fatalf("deleted path still present in entriesAll")
	}
	for p, c := range seen {
		if c != 1 {
			t.Fatalf("entry %s duplicated %d times in entriesAll", p, c)
		}
	}
}

func TestEntryFilterViewShowsHintAndQuery(t *testing.T) {
	m := treeFixture()
	if hint := m.View().Content; !strings.Contains(hint, "/ Filter") {
		t.Fatalf("expected '/ Filter' footer hint, got:\n%s", hint)
	}

	m, _ = filterRune(t, m, '/')
	m = filterType(t, m, "node")
	view := m.View().Content
	if !strings.Contains(view, "Filter:") {
		t.Fatalf("expected active 'Filter:' line, got:\n%s", view)
	}
	if !strings.Contains(view, "No matches") && !strings.Contains(view, "node_modules") {
		t.Fatalf("expected the single match rendered, got:\n%s", view)
	}
}

func TestLargeFilterViewShowsHintAndQuery(t *testing.T) {
	m := topFilesFixture()
	if hint := m.View().Content; !strings.Contains(hint, "/ Filter") {
		t.Fatalf("expected '/ Filter' footer hint, got:\n%s", hint)
	}

	m, _ = filterRune(t, m, '/')
	m = filterType(t, m, "mp4")
	view := m.View().Content
	if !strings.Contains(view, "Filter:") {
		t.Fatalf("expected active 'Filter:' line, got:\n%s", view)
	}
	if !strings.Contains(view, "matches") {
		t.Fatalf("expected match count in filter line, got:\n%s", view)
	}
}

func TestEscClearsSelectionBeforeLeavingTopFiles(t *testing.T) {
	m := topFilesFixture()
	m.largeMultiSelected["/tmp/p/alpha.mp4"] = true

	m, cmd := filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEsc})
	if cmd != nil {
		t.Fatalf("Esc with a selection must not emit a command")
	}
	if len(m.largeMultiSelected) != 0 {
		t.Fatalf("Esc should clear the selection, got %d selected", len(m.largeMultiSelected))
	}
	if !m.showLargeFiles {
		t.Fatalf("the first Esc should stay in Top Files")
	}

	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEsc})
	if m.showLargeFiles {
		t.Fatalf("Esc with nothing selected should leave Top Files")
	}
}

func TestEscClearsSelectionBeforeFilterInDirectoryView(t *testing.T) {
	m := treeFixture()
	m = filterType(t, filterRuneModel(t, m, '/'), "ode")
	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEnter})
	m.multiSelected["/tmp/p/node_modules"] = true

	m, cmd := filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEsc})
	if cmd != nil {
		t.Fatalf("Esc with a selection must not emit a command")
	}
	if len(m.multiSelected) != 0 {
		t.Fatalf("Esc should clear the selection, got %d selected", len(m.multiSelected))
	}
	if m.entryFilter != "ode" || m.path != "/tmp/p" {
		t.Fatalf("the first Esc should keep the filter and folder, got filter %q path %q", m.entryFilter, m.path)
	}

	m, _ = filterKey(t, m, tea.KeyPressMsg{Code: tea.KeyEsc})
	if m.entryFilter != "" {
		t.Fatalf("the second Esc should clear the filter, got %q", m.entryFilter)
	}
}

func filterRuneModel(t *testing.T, m model, r rune) model {
	t.Helper()
	m, _ = filterRune(t, m, r)
	return m
}

func TestTrashConfirmationRequiresAnEnterPress(t *testing.T) {
	m := treeFixture()
	next, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
	m = next.(model)
	if cmd != nil || !m.deleteConfirm || m.deleteTarget == nil {
		t.Fatal("Delete did not open a confirmation")
	}
	target := m.deleteTarget.Path
	for _, input := range []tea.Msg{
		tea.PasteMsg{Content: "\r"},
		tea.KeyReleaseMsg{Code: tea.KeyEnter},
		tea.KeyPressMsg{Code: tea.KeyEnter, Mod: tea.ModAlt},
		tea.KeyPressMsg{Code: tea.KeyDown},
	} {
		next, cmd = m.Update(input)
		m = next.(model)
		if cmd != nil || m.deleting || !m.deleteConfirm || m.deleteTarget == nil || m.deleteTarget.Path != target || m.selected != 0 {
			t.Fatalf("%T (%v) dispatched an action or changed the pending target", input, input)
		}
	}
	// Check dispatch only. Never run the returned Trash command.
	next, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd == nil || !next.(model).deleting || next.(model).deleteConfirm {
		t.Fatal("plain Enter did not dispatch the confirmed move")
	}
}

func BenchmarkFilterSiblings(b *testing.B) {
	b.Setenv("HOME", "/Users/sam")
	for _, dir := range []string{"Photos", "Cafe\u0301"} {
		b.Run(dir, func(b *testing.B) {
			files := make([]fileEntry, 4096)
			for i := range files {
				name := fmt.Sprintf("image-%04d.jpg", i)
				files[i] = fileEntry{Name: name, Path: "/Users/sam/" + dir + "/" + name}
			}
			b.ReportAllocs()
			for b.Loop() {
				filterByQuery(files, "missing", fileEntryName, fileEntryPath)
			}
		})
	}
}

func TestFilterSiblingsMatchesDisplayedPaths(t *testing.T) {
	t.Setenv("HOME", "/Users/sam")
	files := []fileEntry{
		{Name: "home", Path: "/Users/sam"},
		{Name: "a.jpg", Path: "/Users/sam/Cafe\u0301/a.jpg"},
		{Name: "b.jpg", Path: "/Users/sam/Cafe\u0301/b.jpg"},
		{Name: "phone", Path: "/Users/sam/Devices/A1B2"},
		{Name: "c.jpg", Path: "/Users/samuel/Other/c.jpg"},
		{Name: "d.jpg", Path: "/Users/sam/Cafe\u0301/d.jpg"},
	}
	for _, query := range []string{"café", "é/a", "sam", "phone", "a1b2", "~", "jpg", "missing"} {
		var want []fileEntry
		for _, f := range files {
			if strings.Contains(filterText(f.Name), query) || strings.Contains(filterText(displayPath(f.Path)), query) {
				want = append(want, f)
			}
		}
		if got := filterByQuery(files, query, fileEntryName, fileEntryPath); !slices.Equal(got, want) {
			t.Errorf("query %q: got %v, want %v", query, got, want)
		}
	}
}
