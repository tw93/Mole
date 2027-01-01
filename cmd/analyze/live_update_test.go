//go:build darwin

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func liveUpdateFixture(n int) model {
	m := model{path: "/fixture", width: 120, height: 24, scanning: true, autoSortLiveEntries: true, liveSortMode: liveSortFreezeOnMove}
	m.cache = make(map[string]historyEntry)
	for i := range n {
		name := fmt.Sprintf("child-%05d", i)
		m.entriesAll = append(m.entriesAll, dirEntry{Name: name, Path: filepath.Join(m.path, name), Size: -1, IsDir: true})
	}
	m.entries = m.entriesAll
	return m
}

func TestLiveUpdatesSortOnceAtTick(t *testing.T) {
	m := liveUpdateFixture(3)
	first, second, last := m.entriesAll[0], m.entriesAll[1], m.entriesAll[2]
	last.Size = 30
	m.applyLiveChildProgress(last)
	last.Size = 40
	m.applyLiveChildUpdate(last, scanResult{})
	second.Size = 20
	m.applyLiveChildUpdate(second, scanResult{})
	if m.entries[0].Path != first.Path {
		t.Fatal("an individual child event reordered the view before the display tick")
	}
	if m.totalSize != 60 {
		t.Fatalf("progress and completion counted bytes twice: %d", m.totalSize)
	}
	next, _ := m.Update(tickMsg(time.Now()))
	m = next.(model)
	if m.entries[0].Path != last.Path || m.entries[1].Path != second.Path || m.entries[0].Size != 40 {
		t.Fatalf("tick did not publish the latest sorted rows: %+v", m.entries)
	}
	// The next event must address the same path after sorting changed row indexes.
	first.Size = 80
	m.applyLiveChildUpdate(first, scanResult{})
	next, _ = m.Update(tickMsg(time.Now()))
	m = next.(model)
	if m.entries[0].Path != first.Path || m.totalSize != 140 {
		t.Fatalf("post-sort update changed the wrong row: %+v, total=%d", m.entries, m.totalSize)
	}
}

func TestLiveUpdateTickKeepsFilteredSelection(t *testing.T) {
	for _, continuous := range []bool{false, true} {
		t.Run(fmt.Sprintf("continuous=%t", continuous), func(t *testing.T) {
			m := liveUpdateFixture(3)
			m.entryFilter = "child-0000"
			m.applyEntryFilter()
			m.selected = 1
			selected := m.selectedEntryPath()
			m.autoSortLiveEntries = continuous
			m.liveSortMode = liveSortContinuous
			entry := m.entriesAll[2]
			entry.Size = 99
			m.applyLiveChildUpdate(entry, scanResult{})
			next, _ := m.Update(tickMsg(time.Now()))
			m = next.(model)
			if m.selectedEntryPath() != selected {
				t.Fatalf("tick moved the filtered cursor from %s to %s", selected, m.selectedEntryPath())
			}
			found := false
			for _, got := range m.entries {
				if got.Path == entry.Path && got.Size == 99 {
					found = true
				}
			}
			if !found {
				t.Fatal("filtered progress did not refresh at the tick")
			}
		})
	}
}

func TestLiveScanBatchesReadyChildren(t *testing.T) {
	m := liveUpdateFixture(33)
	events := make(chan liveScanEventMsg, len(m.entries))
	m.liveScanID, m.liveScanEvents = 2, events
	m.liveScanningPaths = make(map[string]bool)
	for _, entry := range m.entries {
		m.liveScanningPaths[entry.Path] = true
		entry.Size = 5
		events <- liveScanEventMsg{
			id: m.liveScanID, path: m.path, kind: liveScanChildDone, entry: entry,
			result: scanResult{TotalFiles: 1, TotalSize: entry.Size},
		}
	}

	// A late event from a previous scan of this path must leave the new queue alone.
	_, cmd := m.Update(liveScanEventMsg{id: 1, path: m.path, kind: liveScanChildDone})
	if cmd != nil || len(events) != 33 {
		t.Fatalf("stale event: waiting=%t, %d queued", cmd != nil, len(events))
	}

	next, cmd := m.Update(<-events)
	m = next.(model)
	if cmd == nil || len(events) != 1 || m.totalFiles != 32 || m.totalSize != 160 {
		t.Fatalf("first batch: %d queued, %d files, %d bytes", len(events), m.totalFiles, m.totalSize)
	}
	if len(m.cache) != 32 || len(m.liveScanningPaths) != 1 {
		t.Fatalf("first batch: %d cached, %d still scanning", len(m.cache), len(m.liveScanningPaths))
	}
	next, cmd = m.Update(cmd())
	m = next.(model)
	if cmd == nil || m.totalFiles != 33 || m.totalSize != 165 || len(m.cache) != 33 || len(m.liveScanningPaths) != 0 {
		t.Fatalf("last child: waiting=%t, %d files, %d bytes, %d cached, %d still scanning",
			cmd != nil, m.totalFiles, m.totalSize, len(m.cache), len(m.liveScanningPaths))
	}
}

func TestLiveScanBatchFinishesAfterChild(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	m := liveUpdateFixture(1)
	events := make(chan liveScanEventMsg, 1)
	m.liveScanID, m.liveScanEvents = 1, events
	child := m.entries[0]
	child.Size = 5
	// The final totals also include a file directly in the scanned directory.
	file := dirEntry{Name: "file", Path: filepath.Join(m.path, "file"), Size: 2}
	result := scanResult{
		Entries: []dirEntry{child, file}, TotalSize: 7, TotalFiles: 2,
		State: scanPartial, transientFailure: true, // Keep this fixture in memory.
	}
	events <- liveScanEventMsg{id: 1, path: m.path, kind: liveScanComplete, result: result}
	next, cmd := m.Update(liveScanEventMsg{
		id: 1, path: m.path, kind: liveScanChildDone, entry: child,
		result: scanResult{TotalSize: 5, TotalFiles: 1},
	})
	m = next.(model)
	defer m.cancelBackgroundCacheWrites(nil)
	if cmd != nil || m.scanning || m.liveScanEvents != nil || m.liveEntriesDirty || m.scanState != scanPartial {
		t.Fatalf("completion: waiting=%t, scanning=%t, stream=%t, dirty=%t, state=%v",
			cmd != nil, m.scanning, m.liveScanEvents != nil, m.liveEntriesDirty, m.scanState)
	}
	if m.cache[child.Path].TotalSize != 5 || m.totalSize != result.TotalSize || m.totalFiles != result.TotalFiles {
		t.Fatalf("completion: child size %d, %d bytes, %d files", m.cache[child.Path].TotalSize, m.totalSize, m.totalFiles)
	}
}

func TestLiveScanBatchStopsAtFailure(t *testing.T) {
	m := liveUpdateFixture(2)
	events := make(chan liveScanEventMsg, 2)
	m.liveScanID, m.liveScanEvents = 1, events
	a, b := m.entries[0], m.entries[1]
	a.State, a.Size = scanUnavailable, 0
	events <- liveScanEventMsg{id: 1, path: m.path, kind: liveScanFailed, entry: a, err: os.ErrPermission}
	b.Size = 3
	events <- liveScanEventMsg{id: 1, path: m.path, kind: liveScanChildDone, entry: b}
	close(events)

	a.State, a.Size = scanComplete, 5
	next, cmd := m.Update(liveScanEventMsg{id: 1, path: m.path, kind: liveScanChildProgress, entry: a})
	m = next.(model)
	if cmd == nil || len(events) != 1 || m.totalSize != 0 || m.scanState != scanPartial || !strings.Contains(m.status, "Scan failed") {
		t.Fatalf("failure after progress: %q, %d bytes, %d queued", m.status, m.totalSize, len(events))
	}
	next, cmd = m.Update(cmd())
	m = next.(model)
	if cmd != nil || m.totalSize != 3 || m.scanState != scanPartial {
		t.Fatalf("closed stream: waiting=%t, %d bytes, state=%v", cmd != nil, m.totalSize, m.scanState)
	}
}

func BenchmarkLiveChildUpdates(b *testing.B) {
	for _, n := range []int{1000, 5000, 10000} {
		b.Run(fmt.Sprint(n), func(b *testing.B) {
			for b.Loop() {
				b.StopTimer()
				m := liveUpdateFixture(n)
				entries := append([]dirEntry(nil), m.entriesAll...)
				b.StartTimer()
				for _, entry := range entries {
					entry.Size = 1
					m.applyLiveChildUpdate(entry, scanResult{})
				}
				m.Update(tickMsg(time.Now()))
			}
		})
	}
}
