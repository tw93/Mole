package main

import (
	"fmt"
	"path/filepath"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

func TestResizeKeepsSelectedFileOnScreen(t *testing.T) {
	for _, top := range []bool{false, true} {
		t.Run(fmt.Sprintf("top=%v", top), func(t *testing.T) {
			m := model{path: t.TempDir(), width: 100, height: 30, showLargeFiles: top}
			for i := 0; i < 40; i++ {
				name := fmt.Sprintf("fixture-%02d.bin", i)
				path := filepath.Join(m.path, name)
				size := int64((40 - i) * 1024)
				m.entries = append(m.entries, dirEntry{Name: name, Path: path, Size: size})
				m.largeFiles = append(m.largeFiles, fileEntry{Name: name, Path: path, Size: size})
				m.totalSize += size
			}
			m.entriesAll = m.entries
			m.largeFilesAll = m.largeFiles
			for i := 0; i < 18; i++ {
				next, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDown})
				m = next.(model)
			}
			const selected = "fixture-18.bin"
			if !strings.Contains(m.View().Content, selected) {
				t.Fatal("initial row missing")
			}
			for _, h := range []int{12, 30} {
				next, _ := m.Update(tea.WindowSizeMsg{Width: 100, Height: h})
				m = next.(model)
				visible := strings.Contains(m.View().Content, selected)
				next, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyBackspace})
				after := next.(model)
				if cmd != nil || !after.deleteConfirm || after.deleteTarget == nil || after.deleteTarget.Name != selected {
					t.Fatal("unexpected target or dispatched command")
				}
				t.Logf("height=%d visible=%v confirm=%v target=%s", h, visible, after.deleteConfirm, after.deleteTarget.Name)
				if !visible {
					t.Error("selected file scrolled out of view")
				}
			}
		})
	}
}

func TestDeleteConfirmationFitsShortTerminal(t *testing.T) {
	for _, tc := range []struct {
		top, multi bool
		filter     string
		width      int
	}{
		{false, false, "", 100},
		{false, true, "", 100},
		{true, false, "", 100},
		{true, true, "", 100},
		{false, false, "item", 100},
		{true, false, "item", 54}, // The prompt wraps as well as the filter taking two rows.
	} {
		t.Run(fmt.Sprintf("top=%v/multi=%v/filter=%q/width=%d", tc.top, tc.multi, tc.filter, tc.width), func(t *testing.T) {
			m := model{path: "/tmp/work", width: tc.width, height: 21, showLargeFiles: tc.top}
			n := 15
			if tc.top {
				n = 16
			}
			for i := range n {
				name := fmt.Sprintf("item-%02d", i)
				path := filepath.Join(m.path, name)
				m.entries = append(m.entries, dirEntry{Name: name, Path: path, Size: 1024})
				m.largeFiles = append(m.largeFiles, fileEntry{Name: name, Path: path, Size: 1024})
			}
			if tc.top {
				m.largeFilter, m.largeSelected = tc.filter, n-1
				if tc.multi {
					m.largeMultiSelected = map[string]bool{m.largeFiles[0].Path: true, m.largeFiles[n-1].Path: true}
				}
				m.clampLargeSelection()
			} else {
				m.entryFilter, m.selected = tc.filter, n-1
				if tc.multi {
					m.multiSelected = map[string]bool{m.entries[0].Path: true, m.entries[n-1].Path: true}
				}
				m.clampEntrySelection()
			}
			before, beforeTop := m.offset, m.largeOffset
			updated, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
			m = updated.(model)
			view := strings.TrimSuffix(ansi.Strip(m.View().Content), "\n")
			list, prompt, ok := strings.Cut(view, "Move to Trash:")
			if !ok || strings.Count(view, "\n")+1 > m.height || !strings.Contains(list, m.entries[n-1].Name) {
				t.Fatalf("selection and confirmation must fit together:\n%s", view)
			}
			if !strings.Contains(strings.Join(strings.Fields(prompt), " "), "Press Enter to confirm") {
				t.Fatalf("missing confirmation action:\n%s", view)
			}
			for _, line := range strings.Split("Move to Trash:"+prompt, "\n") {
				if ansi.StringWidth(line) > m.width {
					t.Fatalf("prompt exceeds %d cells: %s", m.width, line)
				}
			}
			updated, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
			m = updated.(model)
			if m.deleteConfirm || m.offset != before || m.largeOffset != beforeTop {
				t.Fatalf("cancel left offsets %d, %d, want %d, %d", m.offset, m.largeOffset, before, beforeTop)
			}
		})
	}
}

func TestDeleteConfirmationKeepsFilename(t *testing.T) {
	// At 50 columns the space after "project" fills the first line.
	// Clipping the next hyphen would make these two prompts identical.
	size := tea.WindowSizeMsg{Width: 50, Height: 3}
	for _, name := range []string{
		"A quite long archive for a project - 2026.zip",
		"A quite long archive for a project 2026.zip",
	} {
		entry := dirEntry{Name: name, Path: filepath.Join("/tmp/work", name), Size: 4096}
		m := model{path: "/tmp/work", width: 120, height: 18, entries: []dirEntry{entry}}
		next, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})
		next, _ = next.Update(size)
		view := ansi.Strip(next.View().Content)
		for line := range strings.SplitSeq(view, "\n") {
			if ansi.StringWidth(line) > size.Width {
				t.Errorf("confirmation for %q will be clipped: %q", name, line)
			}
		}
		prompt := strings.Join(strings.Fields(view), " ")
		if strings.Count(view, "\n") >= size.Height || !strings.Contains(prompt, "Move to Trash: "+name+",") ||
			!strings.Contains(prompt, "Press Enter to confirm | ESC cancel") {
			t.Errorf("incomplete confirmation for %q: %q", name, view)
		}
	}
}

func TestResizeDuringDeleteConfirmation(t *testing.T) {
	name := strings.Repeat("item-", 40)
	entry := dirEntry{Name: name, Path: filepath.Join("/tmp/work", name), Size: 1024}
	m := model{path: "/tmp/work", width: 54, height: 21, entries: []dirEntry{entry}}
	updated, _ := m.Update(tea.KeyPressMsg{Code: tea.KeyDelete})

	// The prompt still fits by itself, but not below a list and its footer.
	updated, _ = updated.Update(tea.WindowSizeMsg{Width: 54, Height: 9})
	view := ansi.Strip(updated.View().Content)
	if strings.Count(strings.TrimSuffix(view, "\n"), "\n") >= 9 || !strings.Contains(view, "Move to Trash:") ||
		!strings.Contains(strings.Join(strings.Fields(view), " "), "Press Enter to confirm") {
		t.Fatalf("confirmation clipped after resize:\n%s", view)
	}

	// Do not dispatch a move until the prompt can be displayed again.
	for _, size := range []tea.WindowSizeMsg{{Width: 54, Height: 3}, {Width: 20, Height: 1}, {Width: 54}, {Height: 21}, {}} {
		resized, _ := updated.Update(size)
		after, cmd := resized.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
		m = after.(model)
		if cmd != nil || m.deleting || !m.deleteConfirm {
			t.Errorf("Enter accepted a hidden prompt at %dx%d", size.Width, size.Height)
		}
		if size.Width > 0 && size.Height > 0 {
			hint := ansi.Truncate(m.View().Content, size.Width, "")
			if !strings.Contains(hint, "Resize") || !strings.Contains(hint, "Esc") {
				t.Errorf("clipped resize instruction at %dx%d: %q", size.Width, size.Height, hint)
			}
		}
	}
	updated, _ = m.Update(tea.WindowSizeMsg{Width: 100, Height: 21})
	if !strings.Contains(ansi.Strip(updated.View().Content), "Press Enter to confirm") {
		t.Fatal("confirmation did not return when the terminal grew")
	}
	updated, cmd := updated.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd == nil || !updated.(model).deleting {
		t.Fatal("Enter did not accept the visible confirmation")
	}
}
