//go:build darwin

package main

import (
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"
)

func TestLateScanAfterFailedNavigationAndRetry(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)
	a := filepath.Join(home, "A")
	b := filepath.Join(a, "B")
	if err := os.MkdirAll(b, 0o700); err != nil {
		t.Fatal(err)
	}
	m := newPopulatedDirModel(a)
	m.entries = []dirEntry{{Name: "B", Path: b, IsDir: true, Size: 1}}
	m.entriesAll = m.entries
	m.scanning = true
	_ = m.scanCmd(a)
	oldID := m.liveScanID
	defer func() { m.cancelLiveScan(); m.cancelBackgroundCacheWrites(nil) }()

	// Hold a completed response at the delivery boundary, even if navigation
	// cancels its producer. Only the test goroutine touches the model.
	ready := make(chan struct{})
	late := make(chan scanResultMsg)
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		msg := scanResultMsg{id: oldID, path: a, result: scanResult{
			Entries:   []dirEntry{{Name: "old.bin", Path: filepath.Join(a, "old.bin"), Size: 99}},
			TotalSize: 99, TotalFiles: 1, State: scanComplete,
		}}
		close(ready)
		select {
		case late <- msg:
		case <-stop:
		}
	}()
	<-ready
	next, cmd := m.enterSelectedDir()
	m = next.(model)
	failedID := m.liveScanID
	if cmd == nil || oldID == 0 || failedID == 0 || failedID == oldID || m.path != b {
		t.Fatal("navigation did not start a distinct scan of B")
	}
	apply := func(msg tea.Msg) {
		updated, _ := m.Update(msg)
		m = updated.(model)
	}
	apply(liveScanStartMsg{id: failedID, path: b, err: fs.ErrPermission})
	failure := m.scanErr
	if failure == "" || m.scanState != scanUnavailable || m.scanning {
		t.Fatal("B did not fail")
	}
	old := <-late
	apply(old)
	if m.path != b || m.scanErr != failure || m.scanState != scanUnavailable || m.scanning || len(m.entriesAll) != 0 || len(m.entries) != 0 || len(m.largeFilesAll) != 0 || len(m.largeFiles) != 0 || m.totalSize != 0 || m.totalFiles != 0 || strings.Contains(m.View().Content, "old.bin") {
		t.Fatal("late A result replaced the failed B view")
	}
	if _, ok := m.cache[b]; ok {
		t.Fatal("late A populated B's cache")
	}

	next, cmd = m.updateKey(tea.KeyPressMsg{Code: 'r', Text: "r"})
	m = next.(model)
	retryID := m.liveScanID
	if cmd == nil || !m.scanning || retryID == 0 || retryID == failedID {
		t.Fatal("retry did not start")
	}
	// Isolate the two guards: stale generation for B, then wrong path for the current generation.
	for _, msg := range []scanResultMsg{{id: failedID, path: b, result: old.result}, {id: retryID, path: a, result: old.result}} {
		apply(msg)
		if !m.scanning || m.liveScanID != retryID || len(m.entries) != 0 {
			t.Fatal("mismatched result interrupted retry")
		}
	}
	writeFileWithSize(t, filepath.Join(b, "fresh.bin"), 42)
	start := extractLiveScanStartMsg(t, cmd)
	if start.err != nil {
		t.Fatal(start.err)
	}
	apply(start)
	deadline := time.After(5 * time.Second)
	for m.scanning {
		select {
		case event, ok := <-start.events:
			if !ok {
				t.Fatal("retry ended without completion")
			}
			apply(event)
		case <-deadline:
			t.Fatal("retry timed out")
		}
	}
	if m.path != b || m.scanning || m.scanErr != "" || m.scanState != scanComplete || len(m.entries) != 1 || m.entries[0].Name != "fresh.bin" || m.totalSize != 42 || m.cache[b].TotalSize != 42 {
		t.Fatal("retry did not restore B's rows and cache")
	}
}
