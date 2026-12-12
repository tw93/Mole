package main

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"syscall"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

func TestOldDownloadsOverviewCountsAllocatedBytesOfSparseFiles(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	downloads := filepath.Join(home, "Downloads")
	if err := os.Mkdir(downloads, 0o755); err != nil {
		t.Fatal(err)
	}

	sparse := filepath.Join(downloads, "partial.iso")
	if err := os.WriteFile(sparse, make([]byte, 4096), 0o644); err != nil {
		t.Fatal(err)
	}
	const logical = 64 << 20
	if err := os.Truncate(sparse, logical); err != nil {
		t.Fatal(err)
	}
	var stat syscall.Stat_t
	if err := syscall.Stat(sparse, &stat); err != nil {
		t.Fatal(err)
	}
	allocated := stat.Blocks * 512
	if allocated <= 0 || allocated >= logical {
		t.Skipf("file system did not keep the fixture sparse: %d of %d bytes allocated", allocated, logical)
	}
	t.Logf("sparse file uses %d allocated bytes for %d logical bytes", allocated, logical)

	ordinary := filepath.Join(downloads, "old.txt")
	const text = "old download"
	if err := os.WriteFile(ordinary, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	oldTime := time.Now().AddDate(0, 0, -100)
	for _, path := range []string{sparse, ordinary} {
		if err := os.Chtimes(path, oldTime, oldTime); err != nil {
			t.Fatal(err)
		}
	}
	want := allocated + int64(len(text))
	insights := []dirEntry{{Name: "Old Downloads (90d+)", Path: downloads, IsDir: true, Size: -1}}
	t.Run("JSON", func(t *testing.T) {
		result := performOverviewScanForJSONWithEntries("/", insights, insights)
		if len(result.Entries) != 1 || result.Entries[0].Size != want || result.Entries[0].ScanStatus != scanComplete {
			t.Fatalf("JSON Old Downloads row = %+v, want %d bytes (complete)", result.Entries, want)
		}
	})
	t.Run("TUI", func(t *testing.T) {
		cmd := scanOverviewPathCmd(downloads, 0, newScanPublication(context.Background(), nil))
		measured := cmd().(overviewSizeMsg)
		if measured.Err != nil || measured.Size != want {
			t.Fatalf("TUI Old Downloads size = %d bytes, %v, want %d bytes", measured.Size, measured.Err, want)
		}
	})
}

func TestOldDownloadsOverviewIgnoresWholeDirectoryCache(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	downloads := filepath.Join(home, "Downloads")
	if err := os.Mkdir(downloads, 0o755); err != nil {
		t.Fatal(err)
	}
	const oldSize, recentSize = 4096, 1 << 20
	oldPath := filepath.Join(downloads, "old.bin")
	if err := os.WriteFile(oldPath, make([]byte, oldSize), 0o644); err != nil {
		t.Fatal(err)
	}
	oldTime := time.Now().AddDate(0, 0, -100)
	if err := os.Chtimes(oldPath, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(downloads, "recent.bin"), make([]byte, recentSize), 0o644); err != nil {
		t.Fatal(err)
	}

	// Linux also lists the system stores this machine has (the journal, core
	// dumps); the case is about the Downloads row alone.
	all := createInsightEntries()
	row := slices.IndexFunc(all, func(entry dirEntry) bool { return entry.Path == downloads })
	if row < 0 || all[row].Name != "Old Downloads (90d+)" {
		t.Fatalf("expected the Old Downloads insight, got %+v", all)
	}
	insights := all[row : row+1]
	checkJSON := func(t *testing.T) {
		t.Helper()
		result := performOverviewScanForJSONWithEntries("/", insights, insights)
		if len(result.Entries) != 1 || result.Entries[0].Size != oldSize || result.Entries[0].ScanStatus != scanComplete {
			t.Errorf("JSON Old Downloads row = %+v, want %d bytes (complete)", result.Entries, oldSize)
		}
	}
	t.Run("cold JSON", checkJSON)

	whole := performDirectoryScanForJSON(downloads)
	if whole.ScanStatus != scanComplete || whole.TotalFiles != 2 || whole.TotalSize != oldSize+recentSize {
		t.Fatalf("whole Downloads folder = %d bytes, %d files (%s)", whole.TotalSize, whole.TotalFiles, whole.ScanStatus)
	}
	if err := storeOverviewSize(downloads, whole.TotalSize); err != nil {
		t.Fatal(err)
	}
	resetOverviewSnapshotForTest()
	if size, state, err := loadStoredOverviewMeasurement(downloads); err != nil || size != whole.TotalSize || state != scanComplete {
		t.Fatalf("persisted whole-folder cache = %d, %s, %v", size, state, err)
	}
	t.Run("warm JSON", checkJSON)

	for _, cached := range []struct {
		name  string
		sizes map[string]int64
	}{
		{name: "warm TUI disk cache"},
		{name: "warm TUI memory cache", sizes: map[string]int64{downloads: whole.TotalSize}},
	} {
		t.Run(cached.name, func(t *testing.T) {
			m := model{overviewSizeCache: cached.sizes}
			m.hydrateOverviewEntries()
			index := slices.IndexFunc(m.entries, func(entry dirEntry) bool { return entry.Path == downloads })
			if index < 0 {
				t.Fatal("Old Downloads row missing from the TUI")
			}
			if size := m.entries[index].Size; size != -1 {
				t.Errorf("hydrated Old Downloads size = %d, want pending", size)
			}
			measured := scanOverviewPathCmd(downloads, index, newScanPublication(context.Background(), nil))().(overviewSizeMsg)
			if measured.Err != nil || measured.Size != oldSize {
				t.Errorf("fresh TUI measurement = %d bytes, %v, want %d bytes", measured.Size, measured.Err, oldSize)
			}
		})
	}
}

func TestOverviewPrefetchSkipsOldDownloads(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	downloads := filepath.Join(home, "Downloads")
	if err := os.Mkdir(downloads, 0o755); err != nil {
		t.Fatal(err)
	}

	// Register the actual jobs without letting the workers scan system roots.
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	var m model
	m.startOverviewPrefetch(ctx)
	if m.cachePublications[home] == nil {
		t.Fatal("ordinary overview prefetch was not scheduled")
	}
	if m.cachePublications[downloads] != nil {
		t.Error("Old Downloads was scheduled for a whole-folder prefetch")
	}
}

// Going back to the overview reused nothing for Old Downloads: its measured
// 90-day size went into the whole-folder map, under a key the row never reads,
// so every return walked Downloads again.
func TestOldDownloadsSizeSurvivesReturnToOverview(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	downloads := filepath.Join(home, "Downloads")
	if err := os.Mkdir(downloads, 0o755); err != nil {
		t.Fatal(err)
	}

	const wholeSize, agedSize = int64(1 << 20), int64(4096)
	publication := newScanPublication(context.Background(), nil)
	m := model{
		isOverview:          true,
		path:                "/",
		overviewSizeCache:   map[string]int64{downloads: wholeSize},
		overviewScanningSet: map[string]*scanPublication{downloads: publication},
	}
	m.hydrateOverviewEntries()
	updated, _ := m.Update(overviewSizeMsg{publication: publication, Path: downloads, Size: agedSize})
	m = updated.(model)

	if got := m.overviewSizeCache[downloads]; got != wholeSize {
		t.Errorf("whole-folder size = %d, want %d left alone", got, wholeSize)
	}
	m.hydrateOverviewEntries()
	index := slices.IndexFunc(m.entries, func(entry dirEntry) bool { return entry.Path == downloads })
	if index < 0 {
		t.Fatal("Old Downloads row missing from the TUI")
	}
	if got := m.entries[index].Size; got != agedSize {
		t.Errorf("Old Downloads after returning = %d, want the measured %d", got, agedSize)
	}

	// A refresh measures every row again, Old Downloads included.
	updated, _ = m.updateKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'r'}})
	m = updated.(model)
	if _, ok := m.oldDownloadsSize[downloads]; ok {
		t.Error("refresh kept the old 90-day size")
	}
}

func TestOldDownloadsSizeInvalidatedByDownloadsRefresh(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	downloads := filepath.Join(home, "Downloads")
	sub := filepath.Join(downloads, "sub")
	docs := filepath.Join(home, "Documents")
	for _, dir := range []string{sub, docs} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}

	const agedSize = int64(4096)
	newModelAt := func(dir string) model {
		filesScanned := int64(0)
		dirsScanned := int64(0)
		bytesScanned := int64(0)
		return model{
			isOverview:       false,
			path:             dir,
			filesScanned:     &filesScanned,
			dirsScanned:      &dirsScanned,
			bytesScanned:     &bytesScanned,
			oldDownloadsSize: map[string]int64{downloads: agedSize},
			history: []historyEntry{
				{
					Path:       "/",
					IsOverview: true,
					Entries: []dirEntry{
						{Name: "Home", Path: home, Size: 1 << 20},
						{Name: "Old Downloads", Path: downloads, Size: agedSize},
					},
				},
			},
		}
	}

	// Refreshing an unrelated folder keeps Old Downloads cached.
	mDocs := newModelAt(docs)
	updated, _ := mDocs.updateKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'r'}})
	mDocs = updated.(model)
	if got := mDocs.oldDownloadsSize[downloads]; got != agedSize {
		t.Errorf("unrelated refresh dropped oldDownloadsSize = %d, want %d", got, agedSize)
	}
	if got := mDocs.history[0].Entries[1].Size; got != agedSize {
		t.Errorf("unrelated refresh reset overview history row = %d, want %d", got, agedSize)
	}

	// Refreshing inside Downloads invalidates both the cache and the overview
	// history row so going back remeasures the 90-day subset.
	mSub := newModelAt(sub)
	updated, _ = mSub.updateKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'r'}})
	mSub = updated.(model)
	if _, ok := mSub.oldDownloadsSize[downloads]; ok {
		t.Error("refresh inside Downloads kept stale oldDownloadsSize")
	}
	if got := mSub.history[0].Entries[1].Size; got != -1 {
		t.Errorf("refresh inside Downloads left overview history row size = %d, want -1", got)
	}
	if got := mSub.history[0].Entries[0].Size; got != 1<<20 {
		t.Errorf("refresh inside Downloads unexpectedly reset Home row = %d, want %d", got, 1<<20)
	}
}
