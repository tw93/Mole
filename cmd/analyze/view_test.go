package main

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

var ansiPattern = regexp.MustCompile("\x1b\\[[0-9;]*m")

func stripANSI(s string) string { return ansiPattern.ReplaceAllString(s, "") }

func rowContaining(view, needle string) string {
	for _, line := range strings.Split(view, "\n") {
		if strings.Contains(line, needle) {
			return line
		}
	}
	return ""
}

func keyRunes(s string) tea.KeyPressMsg {
	var code rune
	for _, r := range s {
		code = r
		break
	}
	return tea.KeyPressMsg{Code: code, Text: s}
}

func TestUpdateKeyEscGoesBackFromDirectoryView(t *testing.T) {
	parent := t.TempDir()
	child := filepath.Join(parent, "child")
	m := model{
		path: child,
		history: []historyEntry{{
			directory: scanDirectoryInfo(parent), Path: parent,
			Entries: []dirEntry{{Name: "child", Path: child, Size: 1, IsDir: true}},
		}},
		entries: []dirEntry{{Name: "file.txt", Path: filepath.Join(child, "file.txt"), Size: 1}},
	}

	updated, cmd := m.updateKey(tea.KeyPressMsg{Code: tea.KeyEsc})
	if cmd != nil {
		t.Fatalf("expected no command when returning from cached history, got %v", cmd)
	}
	got := updated.(model)
	if got.path != parent {
		t.Fatalf("path after Esc = %q, want %q", got.path, parent)
	}
	if got.status == "" {
		t.Fatal("expected status to be updated after Esc navigation")
	}
}

// Backspace is Explorer's back key on Windows; Delete is the delete key.
func TestBackspaceGoesBackAndDeleteKeyConfirms(t *testing.T) {
	parent := t.TempDir()
	child := filepath.Join(parent, "child")
	file := filepath.Join(child, "file.bin")
	m := model{
		width: 80, height: 24,
		path:    child,
		history: []historyEntry{{directory: scanDirectoryInfo(parent), Path: parent, Entries: []dirEntry{{Name: "child", Path: child, Size: 1, IsDir: true}}}},
		entries: []dirEntry{{Name: "file.bin", Path: file, Size: 10}},
	}

	updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyBackspace})
	if got := updated.(model); got.path != parent || got.deleteConfirm {
		t.Fatalf("Backspace: path=%q deleteConfirm=%v, want back to %q without a prompt", got.path, got.deleteConfirm, parent)
	}

	updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyDelete})
	got := updated.(model)
	if !got.deleteConfirm || got.deleteTarget == nil || got.deleteTarget.Path != file {
		t.Fatalf("Delete: deleteConfirm=%v target=%v, want a prompt for %q", got.deleteConfirm, got.deleteTarget, file)
	}
	view := stripANSI(got.View().Content)
	if !strings.Contains(view, "Move to Recycle Bin: file.bin, 10 B  Press Enter to confirm  |  ESC cancel") {
		t.Fatalf("expected the macOS confirmation line, got:\n%s", view)
	}

	updated, _ = got.updateKey(tea.KeyPressMsg{Code: tea.KeyEsc})
	if got := updated.(model); got.deleteConfirm || got.status != "Cancelled" {
		t.Fatalf("Esc in confirmation: deleteConfirm=%v status=%q", got.deleteConfirm, got.status)
	}
}

func TestRecyclePromptFitsTerminal(t *testing.T) {
	for _, top := range []bool{false, true} {
		t.Run(fmt.Sprintf("top=%v", top), func(t *testing.T) {
			m := model{width: 80, height: 16, showLargeFiles: top}
			target := strings.Repeat("资料", 32) + "  report.zip"
			if top {
				target = strings.Repeat("a🚗💻", 23) + "report.zip"
			}
			for i := range 30 {
				name := fmt.Sprintf("report-%02d.zip", i)
				if i == 29 {
					name = target
				}
				m.entries = append(m.entries, dirEntry{Name: name, Path: name, Size: 10})
				m.largeFiles = append(m.largeFiles, fileEntry{Name: name, Path: name, Size: 10})
			}
			m.selected, m.largeSelected = len(m.entries)-1, len(m.largeFiles)-1
			m.entryFilter, m.largeFilter = "report", "report"
			m.clampEntrySelection()
			m.clampLargeSelection()
			next, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
			for _, width := range []int{80, 60, 43} {
				next, _ = next.Update(tea.WindowSizeMsg{Width: width, Height: m.height})
				view := stripANSI(next.View().Content)
				list, prompt, ok := strings.Cut(view, "Move to Recycle Bin:")
				if !ok || strings.Count(view, "\n")+1 > m.height || !strings.Contains(list, "▶") {
					t.Fatalf("prompt displaced the selection:\n%s", view)
				}
				for _, line := range strings.Split("Move to Recycle Bin:"+prompt, "\n") {
					if displayWidth(line) > width {
						t.Fatalf("prompt exceeds %d columns: %q", width, line)
					}
				}
				want := " " + target + ", 10 BPress Enter to confirm  |  ESC cancel"
				if strings.ReplaceAll(prompt, "\n", "") != want {
					t.Fatalf("incomplete prompt: %q", prompt)
				}
			}
			next, _ = next.Update(tea.KeyPressMsg{Code: tea.KeyEsc})
			if got := next.(model); got.deleteConfirm || got.offset != m.offset || got.largeOffset != m.largeOffset {
				t.Fatal("cancel changed the listing")
			}
		})
	}
}

func TestRecyclePromptAfterResize(t *testing.T) {
	m := model{
		width: 80, height: 24,
		entries:       []dirEntry{{Path: "a", Size: 10}, {Path: "b", Size: 20}},
		multiSelected: map[string]bool{"a": true, "b": true},
	}
	next, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
	for _, size := range []tea.WindowSizeMsg{{Width: 20, Height: 1}, {Width: 60}, {Height: 10}} {
		small, _ := next.Update(size)
		if size.Width > 0 && size.Height > 0 {
			hint := ansi.Truncate(small.View().Content, size.Width, "")
			if !strings.Contains(hint, "ESC") || !strings.Contains(hint, "Resize") {
				t.Errorf("clipped hint: %q", hint)
			}
		}
		after, cmd := small.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
		if cmd != nil || !after.(model).deleteConfirm || after.(model).deleting {
			t.Fatalf("Enter accepted a hidden prompt at %dx%d", size.Width, size.Height)
		}
		next = after
	}
	next, _ = next.Update(tea.WindowSizeMsg{Width: 60, Height: 2})
	view := stripANSI(next.View().Content)
	if strings.Count(view, "\n") > 1 || !strings.Contains(view, "2 items, 30 B") || !strings.Contains(view, "ESC cancel") {
		t.Fatalf("expected just the prompt, got %q", view)
	}
	// Inspect the command without running it.
	after, cmd := next.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd == nil || !after.(model).deleting {
		t.Fatal("Enter did not accept a visible prompt")
	}
}

func TestDeleteKeysIgnoredWhileScanning(t *testing.T) {
	dir := t.TempDir()
	m := model{
		path:          dir,
		scanning:      true,
		entries:       []dirEntry{{Name: "a", Path: filepath.Join(dir, "a"), Size: 1, IsDir: true}},
		multiSelected: map[string]bool{},
	}
	updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyDelete})
	got := updated.(model)
	if got.deleteConfirm {
		t.Fatal("Delete opened a confirmation while scanning")
	}
	if got.status != "Move to Recycle Bin is available after the scan finishes" {
		t.Fatalf("status = %q", got.status)
	}
}

func TestUpdateKeyCtrlCQuits(t *testing.T) {
	_, cmd := model{}.updateKey(tea.KeyPressMsg{Code: 'c', Mod: tea.ModCtrl})
	if cmd == nil {
		t.Fatal("expected quit command for Ctrl+C")
	}
	if _, ok := cmd().(tea.QuitMsg); !ok {
		t.Fatal("expected tea.QuitMsg from quit command")
	}
}

func TestDirectoryFooterMatchesMacOSWithWindowsDeleteKey(t *testing.T) {
	dir := t.TempDir()
	m := model{
		path:       dir,
		history:    []historyEntry{{Path: filepath.Dir(dir)}},
		entries:    []dirEntry{{Name: "cache", Path: filepath.Join(dir, "cache"), Size: 1, IsDir: true}},
		largeFiles: []fileEntry{{Name: "large.bin", Path: filepath.Join(dir, "large.bin"), Size: 1024}},
		totalSize:  1024,
	}

	want := "↑↓←→ | Space Select | Enter | / Filter | R Refresh | O Open | P Preview | F File | Del Recycle | T Top 1 | Esc Back | Q/Ctrl+C Quit"
	if !strings.Contains(stripANSI(m.View().Content), want) {
		t.Fatalf("expected footer %q, got:\n%s", want, stripANSI(m.View().Content))
	}
}

func TestOverviewFooterAndHeader(t *testing.T) {
	m := model{
		path:       overviewPath,
		isOverview: true,
		diskFree:   5 << 30,
		entries:    []dirEntry{{Name: "Home", Path: t.TempDir(), Size: 1, IsDir: true}},
		totalSize:  1,
	}
	view := stripANSI(m.View().Content)
	for _, want := range []string{
		"Analyze Disk  (5.0 GB free)",
		"Select a location to explore:",
		"↑↓→ | Enter | R Refresh | O Open | P Preview | F File | Esc/Q Quit",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("expected %q in overview, got:\n%s", want, view)
		}
	}

	m.diskFree = 0
	if strings.Contains(m.View().Content, "free)") {
		t.Fatalf("expected no free-space label when unknown, got:\n%s", m.View().Content)
	}
}

func TestOverviewPendingSizeUsesScanningSpinner(t *testing.T) {
	m := model{
		isOverview: true,
		path:       overviewPath,
		entries: []dirEntry{
			{Name: "Program Files", Path: t.TempDir(), Size: 16 << 30, IsDir: true},
			{Name: "Temp Files", Path: t.TempDir(), Size: -1, IsDir: true},
		},
		totalSize: 16 << 30,
	}

	view := m.View().Content
	if !strings.Contains(view, fmt.Sprintf("%s scanning", spinnerFrames[0])) {
		t.Fatalf("expected animated scanning placeholder for pending row, got:\n%s", view)
	}
	for _, icon := range []string{"📁", "📄"} {
		if strings.Contains(view, icon) {
			t.Fatalf("overview should not render emoji icon %q, got:\n%s", icon, view)
		}
	}
}

func TestViewKeepsCachedEntriesWhileRefreshing(t *testing.T) {
	dir := t.TempDir()
	m := model{
		path:             dir,
		history:          []historyEntry{{Path: filepath.Dir(dir)}},
		entries:          []dirEntry{{Name: "warmed-child", Path: filepath.Join(dir, "warmed-child"), Size: 100, IsDir: true}},
		totalSize:        100,
		scanning:         true,
		viewNeedsRefresh: true,
	}

	view := m.View().Content
	if !strings.Contains(view, "warmed-child") || !strings.Contains(view, "Showing cached results while refreshing") {
		t.Fatalf("expected cached rows and the refreshing hint, got:\n%s", view)
	}
}

func TestViewBlanksToScanOnlyWithoutWarmCache(t *testing.T) {
	dir := t.TempDir()
	m := model{
		path:      dir,
		history:   []historyEntry{{Path: filepath.Dir(dir)}},
		entries:   []dirEntry{{Name: "stale-parent-row", Path: filepath.Join(filepath.Dir(dir), "stale-parent-row"), Size: 100, IsDir: true}},
		totalSize: 100,
		scanning:  true,
	}

	view := m.View().Content
	if strings.Contains(view, "stale-parent-row") {
		t.Fatalf("expected scan-only view to hide stale entries, got:\n%s", view)
	}
	if !strings.Contains(view, "Scanning") {
		t.Fatalf("expected scan-only view to show scanning progress, got:\n%s", view)
	}
}

func TestDirectoryViewKeepsLowPercentRowsAligned(t *testing.T) {
	dir := t.TempDir()
	m := model{
		path:      dir,
		width:     120,
		height:    20,
		selected:  -1,
		totalSize: 100_000,
		entries: []dirEntry{
			{Name: "large", Path: filepath.Join(dir, "large"), Size: 47_000, IsDir: true},
			{Name: "tiny", Path: filepath.Join(dir, "tiny"), Size: 46, IsDir: true},
		},
	}

	largeRow := stripANSI(rowContaining(m.View().Content, "large"))
	tinyRow := stripANSI(rowContaining(m.View().Content, "tiny"))
	if !strings.Contains(tinyRow, "< 0.1%") {
		t.Fatalf("expected tiny row to show < 0.1%%, got:\n%s", tinyRow)
	}
	largePrefix, _, largeHasDivider := strings.Cut(largeRow, "  |  ")
	tinyPrefix, _, tinyHasDivider := strings.Cut(tinyRow, "  |  ")
	if !largeHasDivider || !tinyHasDivider {
		t.Fatalf("missing percent divider\nlarge: %q\ntiny:  %q", largeRow, tinyRow)
	}
	if displayWidth(largePrefix) != displayWidth(tinyPrefix) {
		t.Fatalf("percent divider columns differ\nlarge: %q\ntiny:  %q", largeRow, tinyRow)
	}
	if displayWidth(largeRow) != displayWidth(tinyRow) {
		t.Fatalf("row widths differ\nlarge: %q\ntiny:  %q", largeRow, tinyRow)
	}
}

// The directory row layout is the macOS one: prefix, select dot, rank, bar,
// percent, divider, icon and name, then the 10-column size field.
func TestDirectoryRowLayout(t *testing.T) {
	dir := t.TempDir()
	m := model{
		path:      dir,
		width:     85,
		height:    20,
		totalSize: 2 << 30,
		entries: []dirEntry{
			{Name: "Videos", Path: filepath.Join(dir, "Videos"), Size: 1 << 30, IsDir: true},
			{Name: "notes.iso", Path: filepath.Join(dir, "notes.iso"), Size: 1 << 30},
		},
	}
	view := stripANSI(m.View().Content)
	selected := rowContaining(view, "Videos")
	other := rowContaining(view, "notes.iso")
	wantSelected := " ▶ ○  1. " + strings.Repeat("█", barWidth) + "  50.0%  |  📁 " + padName("Videos", 24) + "    1.0 GB "
	if selected != wantSelected {
		t.Fatalf("selected row\n got %q\nwant %q", selected, wantSelected)
	}
	if !strings.HasPrefix(other, "   ○  2. ") || !strings.Contains(other, "|  📄 notes.iso") {
		t.Fatalf("unexpected second row %q", other)
	}
}

func TestSizeColumnKeepsUnitsAlignedForPartialRows(t *testing.T) {
	complete := sizeColumn(measuredSizeLabel(2*1024*1024*1024, scanComplete))
	partial := sizeColumn(measuredSizeLabel(37*1024*1024*1024, scanPartial))
	unknown := sizeColumn(measuredSizeLabel(0, scanUnavailable))
	for _, col := range []string{complete, partial, unknown} {
		if len(col) != 10 {
			t.Fatalf("size column %q is %d columns, want 10", col, len(col))
		}
	}
	if strings.Index(complete, "GB") != strings.Index(partial, "GB") {
		t.Fatalf("units drift between %q and %q", complete, partial)
	}
	if partial[9] != '+' || complete[9] != ' ' || unknown[9] != ' ' {
		t.Fatalf("partial marker not in its own last column: %q %q %q", complete, partial, unknown)
	}
}

func TestDeleteViewHidesZeroTally(t *testing.T) {
	var counter int64
	m := model{deleting: true, deleteCount: &counter}

	view := m.View().Content
	if strings.Contains(view, "0 items") {
		t.Fatalf("expected no zero tally while nothing has completed, got:\n%s", view)
	}
	if !strings.Contains(view, "Moving to Recycle Bin") {
		t.Fatalf("expected a progress line while deleting, got:\n%s", view)
	}

	atomic.StoreInt64(&counter, 2)
	if view = m.View().Content; !strings.Contains(view, "2") || !strings.Contains(view, "items") {
		t.Fatalf("expected the tally once paths completed, got:\n%s", view)
	}
}

func TestLargeFilesViewLayout(t *testing.T) {
	dir := t.TempDir()
	m := model{
		path:           dir,
		width:          85,
		showLargeFiles: true,
		largeFiles: []fileEntry{
			{Name: "disk.vhdx", Path: filepath.Join(dir, "disk.vhdx"), Size: 4 << 30},
			{Name: "setup.iso", Path: filepath.Join(dir, "setup.iso"), Size: 1 << 30},
		},
	}
	view := stripANSI(m.View().Content)
	row := rowContaining(view, "disk.vhdx")
	if !strings.HasPrefix(row, " ▶ ○  1. "+strings.Repeat("█", barWidth)+"  |  📄 ") || !strings.HasSuffix(row, "    4.0 GB") {
		t.Fatalf("unexpected large-file row %q", row)
	}
	for i, line := range strings.Split(view, "\n") {
		if displayWidth(line) > 85 {
			t.Fatalf("85-col large-files line %d overflowed: %q", i+1, line)
		}
	}
	m.width = 120
	if !strings.Contains(stripANSI(m.View().Content), "↑↓← | Space Select | / Filter | R Refresh | O Open | P Preview | F File | Del Recycle | Esc Back | Q/Ctrl+C Quit") {
		t.Fatalf("unexpected wide large-file footer:\n%s", stripANSI(m.View().Content))
	}
}

func TestUpdateKeyPagesAndKeepsScrollMargin(t *testing.T) {
	entries := make([]dirEntry, 20)
	for i := range entries {
		entries[i] = dirEntry{Size: 1}
	}
	m := model{height: 16, entries: entries, selected: 8}
	updated, _ := m.updateKey(tea.KeyPressMsg{Code: tea.KeyPgDown})
	m = updated.(model)
	if m.selected != 13 || m.offset != 6 {
		t.Fatalf("after Page Down got selected=%d offset=%d, want 13 and 6", m.selected, m.offset)
	}
	updated, _ = m.updateKey(tea.KeyPressMsg{Code: tea.KeyPgUp})
	m = updated.(model)
	if m.selected != 8 || m.offset != 6 {
		t.Fatalf("after Page Up got selected=%d offset=%d, want 8 and 6", m.selected, m.offset)
	}
}

func TestPathIsWithin(t *testing.T) {
	cases := []struct {
		path, root string
		want       bool
	}{
		{`C:\Users\me\Downloads`, overviewPath, true},
		{`C:\Users\me\Downloads`, `C:\Users\me`, true},
		{`c:\users\ME\downloads`, `C:\Users\me`, true},
		{`C:\Users\me`, `C:\Users\me`, true},
		{`C:\Users\meow`, `C:\Users\me`, false},
		{`C:\Users`, `C:\Users\me`, false},
	}
	for _, tc := range cases {
		path, root := filepath.FromSlash(strings.ReplaceAll(tc.path, `\`, "/")), tc.root
		if root != overviewPath {
			root = filepath.FromSlash(strings.ReplaceAll(root, `\`, "/"))
		}
		if got := pathIsWithin(path, root); got != tc.want {
			t.Errorf("pathIsWithin(%q, %q) = %v, want %v", path, root, got, tc.want)
		}
	}
}

func TestResolveScanTargetRouting(t *testing.T) {
	dir := t.TempDir()
	other := t.TempDir()
	cases := []struct {
		name         string
		envPath      string
		args         []string
		wantOverview bool
		wantPath     string
	}{
		{name: "no target is the overview", wantOverview: true, wantPath: overviewPath},
		{name: "explicit arg is a directory scan", args: []string{dir}, wantPath: dir},
		{name: "env target is a directory scan", envPath: dir, wantPath: dir},
		{name: "env target wins over args", envPath: dir, args: []string{other}, wantPath: dir},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			path, isOverview, err := resolveScanTarget(tc.envPath, tc.args)
			if err != nil {
				t.Fatalf("resolveScanTarget: %v", err)
			}
			if isOverview != tc.wantOverview || path != tc.wantPath {
				t.Errorf("got (%q, %v), want (%q, %v)", path, isOverview, tc.wantPath, tc.wantOverview)
			}
		})
	}

	if _, _, err := resolveScanTarget(filepath.Join(dir, "missing"), nil); err == nil {
		t.Error("expected an error for a missing path")
	}
}

func TestNavigationEnterAndBackRestoresSelection(t *testing.T) {
	root := t.TempDir()
	child := filepath.Join(root, "child")
	if err := os.Mkdir(child, 0700); err != nil {
		t.Fatal(err)
	}
	var files, dirs, bytes int64
	m := model{
		directory:     scanDirectoryInfo(root),
		path:          root,
		entries:       []dirEntry{{Name: "a", Path: filepath.Join(root, "a"), Size: 5}, {Name: "child", Path: child, Size: 3, IsDir: true}},
		selected:      1,
		cache:         map[string]historyEntry{child: {directory: scanDirectoryInfo(child), Path: child, Entries: []dirEntry{{Name: "x", Path: filepath.Join(child, "x"), Size: 3}}, TotalSize: 3}},
		filesScanned:  &files,
		dirsScanned:   &dirs,
		bytesScanned:  &bytes,
		multiSelected: map[string]bool{},
	}
	m.entriesAll = m.entries

	updated, cmd := m.updateKey(tea.KeyPressMsg{Code: tea.KeyRight})
	got := updated.(model)
	if got.path != child || got.scanning || cmd != nil {
		t.Fatalf("Right into a cached child: path=%q scanning=%v cmd=%v", got.path, got.scanning, cmd)
	}
	if got.status != "Cached view for "+displayPath(child) {
		t.Fatalf("status = %q", got.status)
	}

	updated, _ = got.updateKey(tea.KeyPressMsg{Code: tea.KeyLeft})
	got = updated.(model)
	if got.path != root || got.selected != 1 {
		t.Fatalf("Left back: path=%q selected=%d, want %q and 1", got.path, got.selected, root)
	}
}

func TestTopFilesToggleAndFilter(t *testing.T) {
	dir := t.TempDir()
	m := model{
		path: dir,
		largeFilesAll: []fileEntry{
			{Name: "alpha.iso", Path: filepath.Join(dir, "alpha.iso"), Size: 3 << 20},
			{Name: "beta.vhdx", Path: filepath.Join(dir, "beta.vhdx"), Size: 2 << 20},
		},
		largeMultiSelected: map[string]bool{},
		multiSelected:      map[string]bool{},
	}
	m.largeFiles = m.largeFilesAll

	updated, _ := m.updateKey(keyRunes("T"))
	got := updated.(model)
	if !got.showLargeFiles {
		t.Fatal("T did not open the top files view")
	}
	for _, key := range []tea.KeyPressMsg{keyRunes("/"), keyRunes("beta"), {Code: tea.KeyEnter}} {
		updated, _ = got.updateKey(key)
		got = updated.(model)
	}
	if len(got.largeFiles) != 1 || got.largeFiles[0].Name != "beta.vhdx" {
		t.Fatalf("filter result = %+v", got.largeFiles)
	}
	if got.status != `Filter "beta", 1 matches` {
		t.Fatalf("status = %q", got.status)
	}
}

func TestFiltersMatchEquivalentUnicodeNames(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	m := model{path: home}
	// Both spellings can be distinct paths. Filtering must keep each one intact.
	for _, name := range []string{"Cafe\u0301", "Café", "Cafe"} {
		dir := filepath.Join(home, name)
		m.entriesAll = append(m.entriesAll, dirEntry{Name: name, Path: dir, IsDir: true})
		m.largeFilesAll = append(m.largeFilesAll, fileEntry{Name: "photo.jpg", Path: filepath.Join(dir, "photo.jpg")})
	}
	m.entries = m.entriesAll
	m.largeFiles = m.largeFilesAll

	press := func(key tea.KeyPressMsg) {
		next, _ := m.Update(key)
		m = next.(model)
	}
	filter := func(query string) {
		press(keyRunes("/"))
		press(keyRunes(query))
		press(tea.KeyPressMsg{Code: tea.KeyEnter})
	}
	for _, query := range []string{"CAFÉ", "CAFE\u0301"} {
		filter(query)
		if len(m.entries) != 2 || m.selectedEntryPath() != filepath.Join(home, "Cafe\u0301") ||
			m.entries[1].Path != filepath.Join(home, "Café") {
			t.Errorf("directory matches for %q = %+v, selected %q", query, m.entries, m.selectedEntryPath())
		}
		press(tea.KeyPressMsg{Code: tea.KeyEsc})
	}

	press(keyRunes("T"))
	for _, query := range []string{"CAFÉ", filepath.Join("~", "CAFE\u0301", "photo")} {
		filter(query)
		if len(m.largeFiles) != 2 || m.largeFiles[0].Path != filepath.Join(home, "Cafe\u0301", "photo.jpg") ||
			m.largeFiles[1].Path != filepath.Join(home, "Café", "photo.jpg") {
			t.Errorf("Top Files matches for %q = %+v", query, m.largeFiles)
		}
		press(tea.KeyPressMsg{Code: tea.KeyEsc})
	}
}

func TestFilterPasteOnlyEditsTheActiveQuery(t *testing.T) {
	m := model{
		path:          `C:\p`,
		entriesAll:    []dirEntry{{Name: "apps", Path: `C:\p\apps`, Size: 300, IsDir: true}, {Name: "node_modules", Path: `C:\p\node_modules`, Size: 100, IsDir: true}},
		largeFilesAll: []fileEntry{{Name: "alpha.mp4", Path: `C:\p\alpha.mp4`, Size: 200}, {Name: "photo.jpg", Path: `C:\p\photo.jpg`, Size: 100}},
		multiSelected: map[string]bool{`C:\p\apps`: true},
	}
	m.entries = m.entriesAll
	m.largeFiles = m.largeFilesAll

	// Paste outside filter mode must do nothing.
	next, cmd := m.Update(tea.PasteMsg{Content: "q"})
	m = next.(model)
	if cmd != nil || !m.multiSelected[`C:\p\apps`] {
		t.Fatalf("inactive paste changed state: cmd=%v selected=%v", cmd != nil, m.multiSelected)
	}

	next, _ = m.Update(keyRunes("/"))
	next, cmd = next.Update(tea.PasteMsg{Content: "node_modules"})
	m = next.(model)
	if cmd != nil || m.entryFilter != "node_modules" || len(m.entries) != 1 || m.entries[0].Name != "node_modules" || len(m.multiSelected) != 0 {
		t.Fatalf("directory paste failed: query=%q entries=%+v selected=%v", m.entryFilter, m.entries, m.multiSelected)
	}
}

func TestRemovePathPreservesBackingLists(t *testing.T) {
	dir := t.TempDir()
	a, b := filepath.Join(dir, "a"), filepath.Join(dir, "b")
	m := model{
		entriesAll:    []dirEntry{{Name: "a", Path: a, Size: 1}, {Name: "b", Path: b, Size: 2}},
		largeFilesAll: []fileEntry{{Name: "a", Path: a, Size: 1}, {Name: "b", Path: b, Size: 2}},
		totalSize:     3,
	}
	m.entries = m.entriesAll
	m.largeFiles = m.largeFilesAll
	m.removePathFromView(a)
	if len(m.entriesAll) != 1 || m.entriesAll[0].Path != b || len(m.largeFilesAll) != 1 || m.totalSize != 2 {
		t.Fatalf("after removing a: entries=%+v large=%+v total=%d", m.entriesAll, m.largeFilesAll, m.totalSize)
	}
}

func TestDeleteProgressPartialFailureRemovesSucceededPathsAndRefreshes(t *testing.T) {
	var filesScanned, dirsScanned, bytesScanned int64
	var currentPath atomic.Value
	parent := t.TempDir()
	removed := filepath.Join(parent, "removed")
	failed := filepath.Join(parent, "failed")

	m := model{
		path:               parent,
		entries:            []dirEntry{{Path: removed, Size: 10}, {Path: failed, Size: 20}},
		entriesAll:         []dirEntry{{Path: removed, Size: 10}, {Path: failed, Size: 20}},
		totalSize:          30,
		deleting:           true,
		filesScanned:       &filesScanned,
		dirsScanned:        &dirsScanned,
		bytesScanned:       &bytesScanned,
		currentPath:        &currentPath,
		cache:              map[string]historyEntry{parent: {}},
		multiSelected:      map[string]bool{removed: true, failed: true},
		largeMultiSelected: map[string]bool{},
	}

	updated, cmd := m.Update(deleteProgressMsg{
		done:         true,
		err:          fmt.Errorf("access denied"),
		count:        1,
		removedPaths: []string{removed},
	})
	got := updated.(model)
	if len(got.entries) != 1 || got.entries[0].Path != failed || got.totalSize != 20 {
		t.Fatalf("entries=%+v total=%d, want only the failed path and 20", got.entries, got.totalSize)
	}
	if !strings.Contains(got.status, "Removed 1 items, some failed") {
		t.Fatalf("status = %q", got.status)
	}
	if !got.cache[parent].NeedsRefresh {
		t.Fatal("expected current path cache to be marked for refresh")
	}
	if cmd == nil {
		t.Fatal("expected partial success to trigger a rescan")
	}
}

func TestAnalyzeRowsFitNarrowTerminal(t *testing.T) {
	for _, width := range []int{50, 60, 79, 80, 81, 84, 85, 120} {
		for _, height := range []int{20, 40} {
			for _, mode := range []string{"directory", "overview", "large"} {
				m := model{path: "test", width: width, height: height, totalSize: 1024, entries: []dirEntry{{Name: "demo", Path: "test/demo", Size: 1024}}}
				if mode == "overview" {
					m.path = overviewPath
				}
				if mode == "large" {
					m.showLargeFiles = true
					m.largeFiles = []fileEntry{{Path: "test/demo", Size: 1024}}
				}
				row := stripANSI(rowContaining(m.View().Content, "demo"))
				if row == "" {
					t.Fatal("missing positive row")
				}
				if got := displayWidth(row); got > width {
					t.Errorf("%s %dx%d row width %d: %q", mode, width, height, got, row)
				}
			}
		}
	}
}

// A successful shell operation can recycle, permanently delete after the
// shell's prompt, or leave recycling unverified. Completion must not promise
// recoverability when the message carries only the removal count.
func TestDeleteCompletionDoesNotPromiseRecycling(t *testing.T) {
	for _, partial := range []bool{false, true} {
		for _, withPath := range []bool{false, true} {
			t.Run(fmt.Sprintf("partial=%v/path=%v", partial, withPath), func(t *testing.T) {
				var files, dirs, bytes int64
				var current atomic.Value
				parent := t.TempDir()
				target := filepath.Join(parent, "removed")
				m := model{path: parent, deleting: true, filesScanned: &files,
					dirsScanned: &dirs, bytesScanned: &bytes, currentPath: &current}
				msg := deleteProgressMsg{done: true, count: 1}
				if withPath {
					msg.removedPaths = []string{target}
				}
				if partial {
					msg.err = fmt.Errorf("access denied")
				}
				updated, _ := m.Update(msg)
				status := updated.(model).status
				if partial && !withPath {
					if !strings.HasPrefix(status, "Failed to move to Recycle Bin:") {
						t.Fatalf("failed operation status = %q", status)
					}
					return
				}
				want := "Removed 1 items"
				if partial {
					want += ", some failed: access denied"
				}
				if status != want {
					t.Fatalf("completion = %q, want %q", status, want)
				}
			})
		}
	}
}

// Siblings that share a long start must stay distinguishable on a narrow
// terminal, so a row name keeps its tail rather than only its start.
func TestNarrowRowsKeepTheTailOfLongSiblingNames(t *testing.T) {
	names := []string{
		"quarterly-financial-report-2023-final.xlsx",
		"quarterly-financial-report-2024-final.xlsx",
	}
	m := model{
		path:       filepath.Join(t.TempDir(), "docs"),
		width:      70,
		height:     30,
		scanState:  scanComplete,
		totalSize:  2048,
		largeFiles: nil,
	}
	for _, n := range names {
		m.entries = append(m.entries, dirEntry{Name: n, Path: filepath.Join(m.path, n), Size: 1024, State: scanComplete})
	}

	view := stripANSI(m.View().Content)
	for _, n := range names {
		tail := n[len(n)-14:]
		if rowContaining(view, tail) == "" {
			t.Fatalf("no row keeps the tail %q of %q in:\n%s", tail, n, view)
		}
	}
}

func TestDirectoryViewMediumWidthHintsAnd80ColumnFit(t *testing.T) {
	t.Chdir(t.TempDir())
	targetDir := "very-long-cargo-target-directory-name-for-layout-check"
	if err := os.Mkdir(targetDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(targetDir, cacheDirTagFileName), []byte(cargoCacheDirTag), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, width := range []int{80, 90, 100} {
		m := model{
			path:      "project",
			width:     width,
			height:    24,
			totalSize: 2000,
			scanState: scanComplete,
			entries: []dirEntry{
				{Name: targetDir, Path: targetDir, Size: 2000, IsDir: true, State: scanComplete},
			},
		}
		out := m.View().Content
		if width >= 90 && !strings.Contains(out, "🧹") {
			t.Fatalf("width=%d missing cleanable hint 🧹:\n%s", width, out)
		}
		for line := range strings.SplitSeq(out, "\n") {
			if w := displayWidth(line); w > width {
				t.Fatalf("width=%d line exceeds width (%d > %d): %q", width, w, width, line)
			}
		}
	}
}

func TestRefreshInsideDownloadsInvalidatesOverviewCacheAndHistory(t *testing.T) {
	home := t.TempDir()
	downloads := filepath.Join(home, "Downloads")
	sub := filepath.Join(downloads, "sub")
	docs := filepath.Join(home, "Documents")

	var files, dirs, bytes int64
	m := model{
		path:              sub,
		filesScanned:      &files,
		dirsScanned:       &dirs,
		bytesScanned:      &bytes,
		overviewSizeCache: map[string]int64{downloads: 4096, docs: 8192},
		history: []historyEntry{{
			Path:       overviewPath,
			IsOverview: true,
			Entries: []dirEntry{
				{Name: "Old Downloads (90d+)", Path: downloads, Size: 4096, IsDir: true},
				{Name: "Documents", Path: docs, Size: 8192, IsDir: true},
			},
		}},
	}

	updated, _ := m.updateKey(keyRunes("r"))
	got := updated.(model)
	if _, ok := got.overviewSizeCache[downloads]; ok {
		t.Fatal("refresh inside Downloads kept stale overviewSizeCache entry")
	}
	if got.overviewSizeCache[docs] != 8192 {
		t.Fatalf("unrelated overviewSizeCache entry changed: %d", got.overviewSizeCache[docs])
	}
	if got.history[0].Entries[0].Size != -1 {
		t.Fatalf("Old Downloads overview history row size = %d, want -1", got.history[0].Entries[0].Size)
	}
	if got.history[0].Entries[1].Size != 8192 {
		t.Fatalf("unrelated overview history row size = %d, want 8192", got.history[0].Entries[1].Size)
	}
}

func TestRecycleFailureVisibleInListing(t *testing.T) {
	for _, top := range []bool{false, true} {
		t.Run(fmt.Sprintf("top=%v", top), func(t *testing.T) {
			m := newModel(t.TempDir(), false)
			m.width, m.height = 80, 16
			m.scanning, m.deleting, m.showLargeFiles = false, true, top
			for i := range 40 {
				name := fmt.Sprintf("item-%02d", i)
				path := filepath.Join(m.path, name)
				m.entries = append(m.entries, dirEntry{Name: name, Path: path, Size: 1})
				m.largeFiles = append(m.largeFiles, fileEntry{Name: name, Path: path, Size: 1})
			}
			m.selected, m.largeSelected = len(m.entries)-1, len(m.largeFiles)-1
			m.clampEntrySelection()
			m.clampLargeSelection()

			reason := "access denied at C:\\Users\\example\\" + strings.Repeat("资料\\", 16) + "locked.txt"
			next, _ := m.Update(deleteProgressMsg{done: true, err: fmt.Errorf("%s", reason)})
			for _, width := range []int{80, 64} {
				if width != m.width {
					next, _ = next.Update(tea.WindowSizeMsg{Width: width, Height: m.height})
				}
				view := stripANSI(next.View().Content)
				lines := strings.Split(view, "\n")
				// Bubble Tea clips wide lines and drops excess rows from the top.
				for i, line := range lines {
					lines[i] = ansi.Truncate(line, width, "")
				}
				view = strings.Join(lines[max(0, len(lines)-m.height):], "\n")
				if !strings.Contains(view, "Analyze Disk") || !strings.Contains(rowContaining(view, "item-39"), "▶") {
					t.Fatalf("notice displaced the header or selected row:\n%s", view)
				}
				compact := func(s string) string { return strings.Join(strings.Fields(s), "") }
				if !strings.Contains(compact(view), compact("Failed to move to Recycle Bin: "+reason)) {
					t.Fatalf("missing refusal:\n%s", view)
				}
			}
			next, _ = next.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
			if !next.(model).deleteConfirm || strings.Contains(next.View().Content, "locked.txt") {
				t.Fatalf("previous failure shown with a new confirmation:\n%s", next.View().Content)
			}
		})
	}
}

func TestPartialRecycleNoticeSurvivesRescan(t *testing.T) {
	parent := t.TempDir()
	m := newModel(filepath.Join(parent, "child"), false)
	m.history = []historyEntry{{Path: parent}}
	m.width, m.height = 80, 24
	m.scanning, m.deleting = false, true
	removed := filepath.Join(m.path, "removed")
	kept := dirEntry{Name: "kept", Path: filepath.Join(m.path, "kept"), Size: 1}
	m.entriesAll = []dirEntry{{Path: removed, Size: 1}, kept}
	m.entries = m.entriesAll
	next, _ := m.Update(deleteProgressMsg{
		done: true, count: 1, removedPaths: []string{removed}, err: fmt.Errorf("access denied"),
	})
	got := next.(model)
	if !got.scanning || got.liveScanID == 0 {
		t.Fatal("expected a rescan")
	}
	defer got.liveScanCancel()
	if !strings.Contains(got.View().Content, "some failed: access denied") {
		t.Errorf("missing partial result during rescan:\n%s", got.View().Content)
	}
	next, _ = next.Update(liveScanStartMsg{
		id: got.liveScanID, path: got.path, entries: []dirEntry{kept}, events: make(chan liveScanEventMsg),
	})
	next, _ = next.Update(liveScanEventMsg{
		id: got.liveScanID, path: got.path, kind: liveScanComplete,
		result: scanResult{Entries: []dirEntry{kept}, TotalSize: 1},
	})
	if view := stripANSI(next.View().Content); next.(model).scanning || !strings.Contains(view, "kept") ||
		!strings.Contains(view, "Removed 1 items, some failed: access denied") {
		t.Fatalf("missing partial result after rescan:\n%s", view)
	}
	next, _ = next.Update(tea.KeyPressMsg{Code: tea.KeyBackspace})
	back := next.(model)
	defer back.cancelLiveScan()
	if back.path != parent || strings.Contains(back.View().Content, "access denied") {
		t.Fatalf("notice followed Back to the parent:\n%s", next.View().Content)
	}
}

func TestRecycleConfirmationRequiresAnEnterPress(t *testing.T) {
	m := model{
		width: 80, height: 24, path: `C:\p`,
		entries: []dirEntry{{Name: "a", Path: `C:\p\a`, Size: 10}, {Name: "b", Path: `C:\p\b`, Size: 20}},
	}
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
	// Check dispatch only; never run the returned Recycle Bin command.
	next, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd == nil || !next.(model).deleting || next.(model).deleteConfirm {
		t.Fatal("plain Enter did not dispatch the confirmed move")
	}
}
