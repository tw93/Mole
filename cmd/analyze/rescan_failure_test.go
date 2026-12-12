package main

import (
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
		multiSelected:      make(map[string]bool),
		largeMultiSelected: make(map[string]bool),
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

func TestFailedRescanInvalidatesListing(t *testing.T) {
	for _, route := range []string{"r", "R", "post-delete"} {
		t.Run(route, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			t.Setenv("XDG_CACHE_HOME", filepath.Join(home, "cache"))
			dir := filepath.Join(home, "target")
			if err := os.Mkdir(dir, 0700); err != nil {
				t.Fatal(err)
			}
			for _, name := range []string{"stale.bin", "sibling.bin"} {
				if err := os.WriteFile(filepath.Join(dir, name), []byte("sample"), 0600); err != nil {
					t.Fatal(err)
				}
			}
			m := newPopulatedDirModel(dir)
			m.tickRunning = true
			if err := os.Rename(dir, dir+"-moved"); err != nil {
				t.Fatal(err)
			}
			var next tea.Model
			var cmd tea.Cmd
			if route == "post-delete" {
				next, cmd = m.Update(deleteProgressMsg{done: true, count: 1, removedPaths: []string{filepath.Join(dir, "stale.bin")}})
			} else {
				next, cmd = m.Update(tea.KeyPressMsg{Code: rune(route[0]), Text: route})
			}
			start := extractLiveScanStartMsg(t, cmd)
			if !os.IsNotExist(start.err) {
				t.Fatalf("unexpected scan failure %v", start.err)
			}
			next, _ = next.(model).Update(start)
			m = next.(model)
			_, cached := m.cache[dir]
			for _, large := range []bool{false, true} {
				view := m
				view.showLargeFiles = large
				screen := view.View().Content
				shown := strings.Contains(screen, "Scan failed:")
				stale := strings.Contains(screen, "stale.bin") || strings.Contains(screen, "sibling.bin")
				next, _ = view.Update(tea.KeyPressMsg{Code: tea.KeyBackspace})
				after := next.(model)
				t.Logf("large=%v scanErrorVisible=%v staleRow=%v cached=%v confirm=%v", large, shown, stale, cached, after.deleteConfirm)
				if !shown || stale || cached || after.deleteConfirm || after.deleteTarget != nil {
					t.Error("failed scan left inconsistent view")
				}
			}
		})
	}
}
