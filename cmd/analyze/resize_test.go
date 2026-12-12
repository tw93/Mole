package main

import (
	"fmt"
	"path/filepath"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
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
