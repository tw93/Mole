//go:build darwin

package main

import (
	"errors"
	"path/filepath"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// No test may change the real clipboard of the person who runs the suite.
func stubClipboard(t *testing.T, err error) *[]string {
	t.Helper()
	var copied []string
	original := copyToClipboard
	copyToClipboard = func(text string) error {
		copied = append(copied, text)
		return err
	}
	t.Cleanup(func() { copyToClipboard = original })
	return &copied
}

func pressCopy(t *testing.T, m model) model {
	t.Helper()
	next, cmd := m.Update(tea.KeyPressMsg{Code: 'c', Text: "c"})
	if cmd == nil {
		return next.(model)
	}
	next, _ = next.(model).Update(cmd())
	return next.(model)
}

func copyTestModel(t *testing.T) model {
	t.Helper()
	m := newModel(t.TempDir(), false)
	m.scanning = false
	m.entries = []dirEntry{
		{Name: "first", Path: filepath.Join(m.path, "first"), Size: 3, IsDir: true},
		{Name: "second", Path: filepath.Join(m.path, "second"), Size: 2},
		{Name: "third", Path: filepath.Join(m.path, "third"), Size: 1},
	}
	m.largeFiles = []fileEntry{
		{Name: "big", Path: filepath.Join(m.path, "first", "big"), Size: 3},
		{Name: "small", Path: filepath.Join(m.path, "first", "small"), Size: 1},
	}
	return m
}

func TestCopyKeyCopiesHighlightedPath(t *testing.T) {
	copied := stubClipboard(t, nil)
	m := copyTestModel(t)
	m.selected = 1

	got := pressCopy(t, m)

	want := filepath.Join(m.path, "second")
	if len(*copied) != 1 || (*copied)[0] != want {
		t.Fatalf("clipboard = %q, want one copy of %q", *copied, want)
	}
	if got.status != "Copied path of second" || got.copyNotice != "Copied" {
		t.Fatalf("status = %q, notice = %q", got.status, got.copyNotice)
	}
}

func TestCopyKeyCopiesSelectedPathsInDisplayOrder(t *testing.T) {
	copied := stubClipboard(t, nil)
	m := copyTestModel(t)
	m.selected = 1
	m.multiSelected = map[string]bool{
		filepath.Join(m.path, "third"): true,
		filepath.Join(m.path, "first"): true,
		// A selection with no visible row must not reach the clipboard.
		filepath.Join(m.path, "gone"): true,
	}

	got := pressCopy(t, m)

	want := filepath.Join(m.path, "first") + "\n" + filepath.Join(m.path, "third")
	if len(*copied) != 1 || (*copied)[0] != want {
		t.Fatalf("clipboard = %q, want %q", *copied, want)
	}
	if got.status != "Copied 2 paths" {
		t.Fatalf("status = %q", got.status)
	}
	if len(got.multiSelected) != 3 {
		t.Fatalf("copy changed the selection: %v", got.multiSelected)
	}
}

func TestCopyKeyUsesLargeFilesList(t *testing.T) {
	copied := stubClipboard(t, nil)
	m := copyTestModel(t)
	m.showLargeFiles = true
	m.largeSelected = 1

	pressCopy(t, m)
	m.largeMultiSelected = map[string]bool{m.largeFiles[0].Path: true}
	pressCopy(t, m)

	want := []string{m.largeFiles[1].Path, m.largeFiles[0].Path}
	if len(*copied) != 2 || (*copied)[0] != want[0] || (*copied)[1] != want[1] {
		t.Fatalf("clipboard = %q, want %q", *copied, want)
	}
}

func TestCopyKeyReportsFailure(t *testing.T) {
	stubClipboard(t, errors.New("pasteboard unavailable"))

	got := pressCopy(t, copyTestModel(t))

	if got.status != "Copy failed: pasteboard unavailable" || got.copyNotice != "Copy failed" {
		t.Fatalf("status = %q, notice = %q", got.status, got.copyNotice)
	}
}

func TestCopyKeyDoesNothingWithoutVisibleTarget(t *testing.T) {
	copied := stubClipboard(t, nil)

	empty := copyTestModel(t)
	empty.entries = nil
	deleting := copyTestModel(t)
	deleting.deleting = true
	confirming := copyTestModel(t)
	confirming.deleteConfirm = true
	filtering := copyTestModel(t)
	filtering.entryFiltering = true

	for name, m := range map[string]model{"empty": empty, "deleting": deleting, "confirming": confirming, "filtering": filtering} {
		if _, cmd := m.Update(tea.KeyPressMsg{Code: 'c', Text: "c"}); cmd != nil {
			t.Fatalf("%s: copy key dispatched a command", name)
		}
	}
	if len(*copied) != 0 {
		t.Fatalf("clipboard = %q, want no copy", *copied)
	}
}

func TestCopyResultDoesNotReplaceDeleteStatus(t *testing.T) {
	m := copyTestModel(t)
	m.deleting = true
	m.status = "Moving first to Trash..."

	next, _ := m.Update(clipboardResultMsg{seq: m.copySeq, paths: []string{filepath.Join(m.path, "second")}})

	if got := next.(model); got.status != "Moving first to Trash..." || got.copyNotice != "" {
		t.Fatalf("status = %q, notice = %q", got.status, got.copyNotice)
	}
}

func TestCopyHintDropsFirstOnNarrowTerminals(t *testing.T) {
	m := copyTestModel(t)
	m.height = 24

	m.width = 140
	if wide := ansi.Strip(m.View().Content); !strings.Contains(wide, "C Copy") {
		t.Fatalf("expected the copy hint on a wide terminal:\n%s", wide)
	}

	hints := []footerHint{{"↑↓←→", 0}, {"O Open", 3}, {"P Preview", 2}, {"C Copy", 1}, {"F File", 1}, {"Q Quit", 0}}
	full := fitFooterHints(0, hints)
	narrow := fitFooterHints(displayWidth(full)-1, hints)
	if strings.Contains(narrow, "C Copy") || !strings.Contains(narrow, "F File") {
		t.Fatalf("expected only the copy hint to drop first, got %q", narrow)
	}

	m.width = 80
	if narrowView := ansi.Strip(m.View().Content); strings.Contains(narrowView, "C Copy") {
		t.Fatalf("expected no copy hint at 80 columns:\n%s", narrowView)
	}
}

func TestCopyConfirmationShowsAtEveryWidthUntilNextKey(t *testing.T) {
	stubClipboard(t, nil)
	m := copyTestModel(t)
	m.width = 80
	m.height = 24
	m.multiSelected = map[string]bool{m.entries[0].Path: true, m.entries[1].Path: true}

	m = pressCopy(t, m)
	view := ansi.Strip(m.View().Content)
	if !strings.Contains(view, "| Copied |") {
		t.Fatalf("expected the copy confirmation at 80 columns:\n%s", view)
	}
	for i, line := range strings.Split(view, "\n") {
		if w := displayWidth(line); w > 80 {
			t.Fatalf("line %d is %d columns (> 80): %q", i+1, w, line)
		}
	}

	next, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	if view := ansi.Strip(next.(model).View().Content); strings.Contains(view, "Copied") {
		t.Fatalf("expected the next key to clear the copy confirmation:\n%s", view)
	}
}

func TestCopyResultAfterLaterKeyIsDropped(t *testing.T) {
	stubClipboard(t, nil)
	m := copyTestModel(t)

	next, cmd := m.Update(tea.KeyPressMsg{Code: 'c', Text: "c"})
	if cmd == nil {
		t.Fatal("copy key dispatched no command")
	}
	result := cmd()
	next, _ = next.(model).Update(tea.KeyPressMsg{Code: tea.KeyDown})
	status := next.(model).status
	next, _ = next.(model).Update(result)

	if got := next.(model); got.copyNotice != "" || got.status != status {
		t.Fatalf("late copy result changed the view: notice = %q, status = %q", got.copyNotice, got.status)
	}
}

func TestCopyNoticeNeverWrapsTheFullestFooter(t *testing.T) {
	for _, failed := range []bool{false, true} {
		for _, selected := range []int{0, 2, 12, 120} {
			var err error
			if failed {
				err = errors.New("pasteboard unavailable")
			}
			stubClipboard(t, err)
			m := copyTestModel(t)
			m.width = 80
			m.height = 24
			m.entries = nil
			m.multiSelected = map[string]bool{}
			for i := range max(selected, 3) {
				entry := dirEntry{Name: "row", Path: filepath.Join(m.path, "row", string(rune('a'+i%26)), strings.Repeat("x", i/26)), Size: 1}
				m.entries = append(m.entries, entry)
				if i < selected {
					m.multiSelected[entry.Path] = true
				}
			}
			m.largeFiles = make([]fileEntry, 20)

			m = pressCopy(t, m)
			if m.copyNotice == "" {
				t.Fatalf("failed=%v selected=%d: no copy notice", failed, selected)
			}
			if w := displayWidth(m.footerLine()); w > 80 {
				t.Fatalf("failed=%v selected=%d: footer is %d columns: %q", failed, selected, w, m.footerLine())
			}
			if !failed && !strings.Contains(m.footerLine(), "Copied") {
				t.Fatalf("selected=%d: confirmation dropped at 80 columns: %q", selected, m.footerLine())
			}
		}
	}
}
