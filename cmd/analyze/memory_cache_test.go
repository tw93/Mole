//go:build darwin

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
)

func TestInMemoryCacheEvictsLRUBeyondCapAndKeepsPinnedAncestors(t *testing.T) {
	root := "/tmp/analyze-root"
	parent := filepath.Join(root, "parent")
	current := filepath.Join(parent, "current")

	m := model{
		path: current,
		history: []historyEntry{
			{Path: root},
			{Path: parent},
		},
		cache: make(map[string]historyEntry),
	}

	m.putCache(root, historyEntry{Path: root, TotalSize: 1})
	m.putCache(parent, historyEntry{Path: parent, TotalSize: 2})
	m.putCache(current, historyEntry{Path: current, TotalSize: 3})

	totalSiblings := maxInMemoryCacheEntries + 20
	for i := range totalSiblings {
		p := filepath.Join(parent, fmt.Sprintf("dir-%03d", i))
		m.putCache(p, historyEntry{Path: p, TotalSize: int64(i + 10)})
	}

	if len(m.cache) != maxInMemoryCacheEntries {
		t.Fatalf("len(m.cache) = %d, want %d", len(m.cache), maxInMemoryCacheEntries)
	}
	for _, pinned := range []string{root, parent, current} {
		if _, ok := m.cache[pinned]; !ok {
			t.Fatalf("pinned path %q was unexpectedly evicted", pinned)
		}
	}

	// The 3 pinned entries occupy 3 slots, so the oldest 23 siblings must be evicted
	// and the newest (maxInMemoryCacheEntries - 3) siblings must remain.
	evictedCount := totalSiblings - (maxInMemoryCacheEntries - 3)
	for i := range evictedCount {
		p := filepath.Join(parent, fmt.Sprintf("dir-%03d", i))
		if _, ok := m.cache[p]; ok {
			t.Fatalf("expected stale sibling %q to be evicted", p)
		}
	}
	for i := evictedCount; i < totalSiblings; i++ {
		p := filepath.Join(parent, fmt.Sprintf("dir-%03d", i))
		if _, ok := m.cache[p]; !ok {
			t.Fatalf("expected recent sibling %q to remain cached", p)
		}
	}
}

func TestInMemoryCacheGetRefreshesRecency(t *testing.T) {
	m := model{
		cache: make(map[string]historyEntry),
	}

	for i := range maxInMemoryCacheEntries {
		p := fmt.Sprintf("/tmp/lru/dir-%03d", i)
		m.putCache(p, historyEntry{Path: p, TotalSize: int64(i)})
	}

	// Touch the oldest entry so dir-001 becomes the LRU victim instead.
	oldest := "/tmp/lru/dir-000"
	if _, ok := m.getCache(oldest); !ok {
		t.Fatalf("expected %q to exist before touch", oldest)
	}

	newest := fmt.Sprintf("/tmp/lru/dir-%03d", maxInMemoryCacheEntries)
	m.putCache(newest, historyEntry{Path: newest, TotalSize: 999})

	if len(m.cache) != maxInMemoryCacheEntries {
		t.Fatalf("len(m.cache) = %d, want %d", len(m.cache), maxInMemoryCacheEntries)
	}
	if _, ok := m.cache[oldest]; !ok {
		t.Fatalf("touched entry %q should have survived eviction", oldest)
	}
	if _, ok := m.cache["/tmp/lru/dir-001"]; ok {
		t.Fatalf("untouched LRU entry dir-001 should have been evicted")
	}
	if _, ok := m.cache[newest]; !ok {
		t.Fatalf("newest entry %q should be present", newest)
	}
}

func TestInMemoryCacheKeepsAllEntriesWhenAllArePinned(t *testing.T) {
	total := maxInMemoryCacheEntries + 5
	m := model{
		path:    fmt.Sprintf("/tmp/deep/level-%03d", total-1),
		history: make([]historyEntry, 0, total-1),
		cache:   make(map[string]historyEntry),
	}
	for i := range total - 1 {
		m.history = append(m.history, historyEntry{Path: fmt.Sprintf("/tmp/deep/level-%03d", i)})
	}
	for i := range total {
		p := fmt.Sprintf("/tmp/deep/level-%03d", i)
		m.putCache(p, historyEntry{Path: p, TotalSize: int64(i)})
	}

	if len(m.cache) != total {
		t.Fatalf("len(m.cache) = %d, want all %d pinned entries kept", len(m.cache), total)
	}
}

func TestLiveChildDoneBoundsInMemoryCache(t *testing.T) {
	root := t.TempDir()
	var filesScanned, dirsScanned, bytesScanned int64
	var currentPath atomic.Value
	currentPath.Store("")

	m := model{
		path:         root,
		scanning:     true,
		cache:        make(map[string]historyEntry),
		filesScanned: &filesScanned,
		dirsScanned:  &dirsScanned,
		bytesScanned: &bytesScanned,
		currentPath:  &currentPath,
		width:        120,
		height:       40,
	}

	totalChildren := maxInMemoryCacheEntries + 30
	for i := range totalChildren {
		childPath := filepath.Join(root, fmt.Sprintf("child-%03d", i))
		entry := dirEntry{Name: fmt.Sprintf("child-%03d", i), Path: childPath, IsDir: true, Size: 1024}
		res := scanResult{
			State:      scanComplete,
			Entries:    []dirEntry{{Name: "a.bin", Path: filepath.Join(childPath, "a.bin"), Size: 1024}},
			TotalSize:  1024,
			TotalFiles: 1,
		}
		m.applyLiveChildSize(entry, true, res)
	}

	if len(m.cache) > maxInMemoryCacheEntries {
		t.Fatalf("live scan child completions grew m.cache to %d, want <= %d", len(m.cache), maxInMemoryCacheEntries)
	}
}

func TestEnterEvictedDirectoryFallsBackToScanAndResetsSelection(t *testing.T) {
	root := t.TempDir()
	target := filepath.Join(root, "target")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(target, "data.bin"), []byte("payload"), 0o644); err != nil {
		t.Fatal(err)
	}

	var filesScanned, dirsScanned, bytesScanned int64
	var currentPath atomic.Value
	currentPath.Store("")

	m := model{
		path:         root,
		entriesAll:   []dirEntry{{Name: "target", Path: target, IsDir: true, Size: 7}},
		entries:      []dirEntry{{Name: "target", Path: target, IsDir: true, Size: 7}},
		selected:     0,
		cache:        make(map[string]historyEntry),
		filesScanned: &filesScanned,
		dirsScanned:  &dirsScanned,
		bytesScanned: &bytesScanned,
		currentPath:  &currentPath,
		width:        120,
		height:       40,
	}

	// Cache target, then evict it by filling the cache with newer unrelated entries.
	m.putCache(target, historyEntry{
		Path:      target,
		State:     scanComplete,
		Entries:   []dirEntry{{Name: "data.bin", Path: filepath.Join(target, "data.bin"), Size: 7}},
		TotalSize: 7,
	})
	for i := range maxInMemoryCacheEntries + 5 {
		p := filepath.Join(root, fmt.Sprintf("other-%03d", i))
		m.putCache(p, historyEntry{Path: p, TotalSize: int64(i + 1)})
	}
	if _, ok := m.cache[target]; ok {
		t.Fatalf("expected %q to be evicted before entering", target)
	}

	updated, cmd := m.enterSelectedDir()
	next := updated.(model)
	if next.path != target {
		t.Fatalf("path = %q, want %q", next.path, target)
	}
	if !next.scanning || cmd == nil {
		t.Fatalf("entering evicted dir should start a scan (scanning=%v cmd=%v)", next.scanning, cmd != nil)
	}
	if len(next.entries) != 0 || next.selected != 0 {
		t.Fatalf("entering evicted dir should clear parent entries and selection: entries=%d selected=%d", len(next.entries), next.selected)
	}
}

func TestEvictedDirectoryReentryScansReplacement(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)
	t.Setenv("XDG_CACHE_HOME", filepath.Join(home, "cache"))
	root := filepath.Join(home, "root")
	a, b, c := filepath.Join(root, "A"), filepath.Join(root, "B"), filepath.Join(root, "C")
	if err := os.MkdirAll(b, 0700); err != nil {
		t.Fatal(err)
	}
	writeFileWithSize(t, filepath.Join(b, "before"), 4096)
	m := newModel(root, false)
	old := runScanResultCmd(t, m.scanFreshCmd(b))
	if old.err != nil || old.result.TotalFiles != 1 {
		t.Fatalf("initial scan: %+v", old)
	}
	if err := saveCacheToDisk(b, old.result); err != nil {
		t.Fatal(err)
	}
	if got, err := loadCacheFromDisk(b); err != nil || got.TotalFiles != 1 {
		t.Fatalf("warm disk cache: %v, %v", got, err)
	}

	// Leave two evictable slots without changing the production capacity.
	for i := range maxInMemoryCacheEntries - 2 {
		p := filepath.Join(home, fmt.Sprintf("pinned-%d", i))
		entry := historyEntry{Path: p}
		m.history = append(m.history, entry)
		m.putCache(p, entry)
	}
	m.putCache(a, historyEntry{Path: a})
	m.putCache(b, historyEntryFromScanResult(b, old.result, historyEntry{}, false))
	if _, ok := m.getCache(a); !ok {
		t.Fatal("A missing before touch")
	}
	m.putCache(c, historyEntry{Path: c})
	if _, ok := m.cache[b]; ok || m.cache[a].Path != a || m.cache[c].Path != c || len(m.cache) != maxInMemoryCacheEntries {
		t.Fatal("A B A C must evict only B")
	}

	before, err := os.Stat(b)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(b, filepath.Join(home, "moved")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(b, 0700); err != nil {
		t.Fatal(err)
	}
	writeFileWithSize(t, filepath.Join(b, "after"), 8192)
	if err := os.Chtimes(b, before.ModTime(), before.ModTime()); err != nil {
		t.Fatal(err)
	}
	after, err := os.Stat(b)
	if err != nil {
		t.Fatal(err)
	}
	if os.SameFile(before, after) || !before.ModTime().Equal(after.ModTime()) {
		t.Fatal("expected a new directory with the original timestamp")
	}
	m.entries = []dirEntry{{Name: "B", Path: b, IsDir: true}}
	m.entriesAll = m.entries
	updated, cmd := m.enterSelectedDir()
	next := updated.(model)
	defer next.cancelLiveScan()
	if cmd == nil || !next.scanning || next.path != b || len(next.entries) != 0 || next.lastTotalFiles != 0 {
		t.Fatal("reentry retained a listing or file count from the old directory")
	}
	got := runScanResultCmd(t, cmd)
	if got.err != nil || got.stale || got.result.State != scanComplete || len(got.result.Entries) != 1 || got.result.Entries[0].Name != "after" {
		t.Fatalf("replacement scan: %+v", got)
	}
}
