package main

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"testing"
)

const overviewFixturePayload = 1 << 20

func TestFilteredOverviewKeepsItsSizeAfterFullBrowse(t *testing.T) {
	for _, row := range []struct {
		name     string
		path     string
		filtered string
	}{
		{name: "Home", path: ".", filtered: ".cache"},
		{name: "Go Build Cache", path: ".cache/go-build", filtered: "node_modules/.gvfs"},
	} {
		t.Run(row.name, func(t *testing.T) {
			for _, source := range []string{"live", "cached", "JSON fallback"} {
				t.Run(source, func(t *testing.T) {
					home := scanHome(t)
					t.Setenv("HOME", home)
					resetOverviewSnapshotForTest()
					t.Cleanup(resetOverviewSnapshotForTest)

					path := filepath.Join(home, row.path)
					if row.name != "Home" {
						// A direct .gvfs activates the overview's basename exclusion.
						// An ordinary browse still counts the nested one in a folded directory.
						if err := os.MkdirAll(filepath.Join(path, ".gvfs"), 0o755); err != nil {
							t.Fatal(err)
						}
					}
					writeFileWithSize(t, filepath.Join(path, "local.bin"), 16<<10)
					writeFileWithSize(t, filepath.Join(path, row.filtered, "payload.bin"), overviewFixturePayload)
					beginScanMounts(path)
					want, err := measureOverviewSize(context.Background(), path)
					if err != nil || want <= 0 || want >= overviewFixturePayload {
						t.Fatalf("cold overview = %d, %v, want a positive size without the payload", want, err)
					}

					m := newModel(path, false)
					defer m.cancelBackgroundCacheWrites(nil)
					if source == "live" {
						browse := runScanResultCmd(t, m.scanFreshCmd(path))
						if browse.err != nil || browse.result.TotalSize < overviewFixturePayload {
							t.Fatalf("live browse = %d, %v, want the payload included", browse.result.TotalSize, browse.err)
						}
						m.finishLiveScan(browse.result)
					} else {
						browse := scanOverviewFixture(t, path)
						if browse.TotalSize < overviewFixturePayload {
							t.Fatalf("full browse = %d, want the payload included", browse.TotalSize)
						}
						if err := saveCacheToDisk(path, browse); err != nil {
							t.Fatal(err)
						}
						if source == "JSON fallback" {
							// Leave only the browse cache so the overview has to choose
							// between reusing it and taking its own measurement.
							removeOverviewSnapshots(path)
							entry := dirEntry{Name: row.name, Path: path, IsDir: true, Size: -1}
							overview := performOverviewScanForJSONWithEntries("/", nil, []dirEntry{entry})
							if len(overview.Entries) != 1 || overview.Entries[0].Size != want {
								t.Fatalf("JSON overview = %+v, want %d", overview.Entries, want)
							}
							return
						}
						cached := runScanResultCmd(t, m.scanCmd(path))
						if cached.err != nil || cached.stale || cached.result.TotalSize != browse.TotalSize {
							t.Fatalf("cached browse = %d, stale %t, err %v", cached.result.TotalSize, cached.stale, cached.err)
						}
						updated, _ := m.Update(cached)
						m = updated.(model)
					}

					m.hydrateOverviewEntries()
					index := slices.IndexFunc(m.entries, func(entry dirEntry) bool { return entry.Path == path })
					if index < 0 {
						t.Fatalf("%s row missing from the overview", row.name)
					}
					if got := m.entries[index].Size; got != want {
						t.Fatalf("hydrated %s overview = %d, want %d", row.name, got, want)
					}
				})
			}
		})
	}
}

func TestFullHomeBrowseDoesNotUseFilteredCacheSnapshot(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	cacheDir := filepath.Join(home, homeCacheDirName)
	directIgnore := filepath.Join(cacheDir, ".gvfs")
	if err := os.MkdirAll(directIgnore, 0o755); err != nil {
		t.Fatal(err)
	}
	writeFileWithSize(t, filepath.Join(cacheDir, "local.bin"), 16<<10)
	writeFileWithSize(t, filepath.Join(cacheDir, "node_modules", ".gvfs", "payload.bin"), overviewFixturePayload)
	beginScanMounts(cacheDir)
	filtered, err := measureOverviewSize(context.Background(), cacheDir)
	if err != nil || filtered <= 0 || filtered >= overviewFixturePayload {
		t.Fatalf("filtered User Cache overview = %d, %v", filtered, err)
	}
	// The stored measurement excluded the nested payload. Removing the direct
	// .gvfs makes a check of today's directory entries alone insufficient.
	if err := os.Remove(directIgnore); err != nil {
		t.Fatal(err)
	}
	resetOverviewSnapshotForTest()

	m := newModel(home, false)
	live := runScanResultCmd(t, m.scanFreshCmd(home))
	if live.err != nil || live.result.TotalSize < overviewFixturePayload {
		t.Errorf("live Home browse = %d, %v, want the payload included", live.result.TotalSize, live.err)
	}
	if result := scanOverviewFixture(t, home); result.TotalSize < overviewFixturePayload {
		t.Errorf("concurrent Home browse = %d, want the payload included", result.TotalSize)
	}
}

func scanOverviewFixture(t *testing.T, path string) scanResult {
	t.Helper()
	var files, dirs, bytes int64
	var current atomic.Value
	current.Store("")
	result, err := scanPathConcurrent(context.Background(), path, &files, &dirs, &bytes, &current)
	if err != nil || result.State != scanComplete {
		t.Fatalf("full browse of %s = %s, %v", path, result.State, err)
	}
	return result
}
