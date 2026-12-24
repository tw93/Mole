//go:build darwin

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestFilteredInsightOverviewSizeSurvivesFullBrowse(t *testing.T) {
	for _, source := range []string{"live browse", "cached browse", "shortened disk cache"} {
		t.Run(source, func(t *testing.T) {
			home := scanHome(t)
			t.Setenv("HOME", home)
			resetOverviewSnapshotForTest()
			t.Cleanup(resetOverviewSnapshotForTest)

			backup := filepath.Join(home, "Library", "Application Support", "MobileSync", "Backup")
			cloud := filepath.Join(backup, "CloudStorage")
			if err := os.MkdirAll(cloud, 0o755); err != nil {
				t.Fatal(err)
			}
			localFiles, cloudBytes := 1, 512*1024
			if source == "shortened disk cache" {
				localFiles, cloudBytes = maxEntries, 8*1024
			}
			for i := range localFiles {
				writeFileWithSize(t, filepath.Join(backup, fmt.Sprintf("local-%d.bin", i)), 32*1024)
			}
			writeFileWithSize(t, filepath.Join(cloud, "remote.bin"), cloudBytes)

			insights := createInsightEntries()
			if len(insights) != 1 || insights[0].Path != backup {
				t.Fatalf("expected iOS Backups overview row, got %v", insights)
			}
			overviewSize := func() int64 {
				out := performOverviewScanForJSONWithEntries("/", insights, insights)
				if len(out.Entries) != 1 || out.Entries[0].ScanStatus != scanComplete {
					t.Fatalf("expected a complete overview measurement, got %v", out.Entries)
				}
				return out.Entries[0].Size
			}
			want := overviewSize()
			if want <= 0 {
				t.Fatalf("cold overview size = %d", want)
			}

			m := newModel(backup, false)
			m.overviewSizeCache[backup] = want
			if source == "shortened disk cache" {
				full, err := scanPathConcurrentWithOptions(context.Background(), backup, m.filesScanned, m.dirsScanned, m.bytesScanned, m.currentPath, false, maxEntries)
				if err != nil || full.State != scanComplete || full.TotalSize <= want {
					t.Fatalf("expected full browse to include the cloud bytes, got %d (%s, %v), overview %d", full.TotalSize, full.State, err, want)
				}
				for _, entry := range full.Entries {
					if entry.Path == cloud {
						t.Fatal("CloudStorage must be absent from the bounded listing")
					}
				}
				removeOverviewSnapshots(backup)
				if err := saveCacheToDiskWithOptions(newScanPublication(context.Background(), nil), backup, full, true); err != nil {
					t.Fatal(err)
				}
				t.Logf("cold overview = %d, shortened browse cache = %d", want, full.TotalSize)
				if got := overviewSize(); got != want {
					t.Fatalf("JSON overview reused the shortened browse total: got %d, want %d", got, want)
				}
				return
			}

			start := m.scanFreshCmd(backup)().(liveScanStartMsg)
			defer cancelAndDrainLiveScan(start)
			full := drainLiveScanToResultMsg(t, start)
			if full.err != nil || full.result.State != scanComplete || full.result.TotalSize <= want {
				t.Fatalf("expected full browse to include the cloud bytes, got %d (%s, %v), overview %d", full.result.TotalSize, full.result.State, full.err, want)
			}
			t.Logf("cold overview = %d, full browse = %d", want, full.result.TotalSize)
			if source == "live browse" {
				updated, _ := m.Update(start)
				m = updated.(model)
				updated, _ = m.Update(liveScanEventMsg{id: start.id, path: backup, kind: liveScanComplete, result: full.result})
				m = updated.(model)
			} else {
				if err := saveCacheToDisk(backup, full.result); err != nil {
					t.Fatal(err)
				}
				cached, ok := m.scanCmd(backup)().(scanResultMsg)
				if !ok || cached.stale || cached.result.TotalSize != full.result.TotalSize {
					t.Fatalf("expected a current full-browse cache hit, got %+v", cached)
				}
				updated, _ := m.Update(cached)
				m = updated.(model)
			}
			defer m.cancelBackgroundCacheWrites(nil)
			if got := m.overviewSizeCache[backup]; got != want {
				t.Fatalf("TUI overview reused the browse total: got %d, want %d", got, want)
			}
		})
	}
}

func TestOverviewSurvivesInterruptedScan(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	path := filepath.Join(home, "project")
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	want := map[string]int64{path: 123, filepath.Join(home, "other"): 456}
	for key, size := range want {
		if err := storeOverviewSize(key, size); err != nil {
			t.Fatal(err)
		}
	}
	for _, scenario := range []string{"start failure", "result failure", "child failure then cancel"} {
		t.Run(scenario, func(t *testing.T) {
			m := newModel(path, false)
			defer func() { m.cancelLiveScan(); m.cancelBackgroundCacheWrites(nil) }()
			m.overviewSizeCache = maps.Clone(want)
			m.scanning = true
			id, publication := m.newLiveScanRequest()
			m.liveScanEvents = make(chan liveScanEventMsg)
			late := scanResult{State: scanComplete, TotalSize: 999}
			check := func() {
				t.Helper()
				if !maps.Equal(m.overviewSizeCache, want) {
					t.Fatalf("overview = %v, want %v", m.overviewSizeCache, want)
				}
			}
			// Only the event loop owns the model. A worker may still try
			// to publish after its context is canceled.
			done := make(chan error, 1)
			go func() {
				<-publication.ctx.Done()
				done <- publication.commit(func() error { return storeOverviewSize(path, late.TotalSize) })
			}()
			switch scenario {
			case "start failure":
				next, _ := m.Update(liveScanStartMsg{id: id, path: path, err: os.ErrPermission})
				m = next.(model)
			case "result failure":
				next, _ := m.Update(scanResultMsg{id: id, path: path, result: late, err: os.ErrPermission})
				m = next.(model)
			case "child failure then cancel":
				child := dirEntry{Path: filepath.Join(path, "child"), State: scanUnavailable}
				m.liveScanningPaths = map[string]bool{child.Path: true}
				next, wait := m.Update(liveScanEventMsg{id: id, path: path, kind: liveScanFailed, entry: child, err: os.ErrPermission})
				m = next.(model)
				if wait == nil || m.liveScanningPaths[child.Path] || m.scanState != scanPartial {
					t.Fatal("child failure was not applied")
				}
				check()
				m.cancelLiveScan()
			}
			if m.liveScanID != 0 || publication.ctx.Err() != context.Canceled {
				t.Fatal("request still active")
			}
			if scenario != "child failure then cancel" && (m.scanning || m.scanState != scanUnavailable || m.scanErr == "") {
				t.Fatal("scan failure was not applied")
			}
			check()
			next, _ := m.Update(liveScanEventMsg{id: id, path: path, kind: liveScanComplete, result: late})
			m = next.(model)
			check()
			next, _ = m.Update(scanResultMsg{id: id, path: path, result: late})
			m = next.(model)
			check()
			if err := <-done; !errors.Is(err, context.Canceled) {
				t.Fatalf("late publication = %v", err)
			}
			resetOverviewSnapshotForTest()
			for key, size := range want {
				if got, err := loadStoredOverviewSize(key); err != nil || got != size {
					t.Fatalf("stored %s = %d, %v, want %d", key, got, err, size)
				}
			}
		})
	}
}

func TestFullBrowseDoesNotOverwriteHomeAndLibraryOverviewCaches(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	docs := filepath.Join(home, "Docs")
	library := filepath.Join(home, "Library")
	cloud := filepath.Join(library, "CloudStorage")
	project := filepath.Join(home, "Project")
	for _, dir := range []string{docs, library, cloud, project} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	writeFileWithSize(t, filepath.Join(docs, "doc.bin"), 16*1024)
	writeFileWithSize(t, filepath.Join(library, "app.bin"), 32*1024)
	writeFileWithSize(t, filepath.Join(cloud, "drive.bin"), 256*1024)
	writeFileWithSize(t, filepath.Join(project, "proj.bin"), 24*1024)

	const (
		homeOverviewSize = int64(16 * 1024)
		homeFullSize     = int64(328 * 1024)
		libOverviewSize  = int64(32 * 1024)
		libFullSize      = int64(288 * 1024)
		projectSize      = int64(24 * 1024)
	)
	if err := storeOverviewSize(home, homeOverviewSize); err != nil {
		t.Fatalf("storeOverviewSize(home): %v", err)
	}
	if err := storeOverviewSize(library, libOverviewSize); err != nil {
		t.Fatalf("storeOverviewSize(library): %v", err)
	}

	assertProtected := func(t *testing.T, target string, wantOverview, fullSize int64) {
		t.Helper()

		// 1. finishLiveScan (live directory browse completion)
		m := newModel(target, false)
		m.overviewSizeCache[target] = wantOverview
		m.finishLiveScan(scanResult{
			State:      scanComplete,
			TotalSize:  fullSize,
			TotalFiles: 5,
			Entries:    []dirEntry{{Name: "item", Path: filepath.Join(target, "item"), Size: fullSize}},
		})
		m.cancelBackgroundCacheWrites(nil)

		if got := m.overviewSizeCache[target]; got != wantOverview {
			t.Fatalf("finishLiveScan(%s) overwrote overviewSizeCache = %d, want %d", target, got, wantOverview)
		}
		resetOverviewSnapshotForTest()
		if got, _, err := loadStoredOverviewMeasurement(target); err != nil || got != wantOverview {
			t.Fatalf("finishLiveScan(%s) overwrote disk overview snapshot = (%d, %v), want %d", target, got, err, wantOverview)
		}

		// 2. scanResultMsg (cached full-browse hit)
		m2 := newModel(target, false)
		m2.overviewSizeCache[target] = wantOverview
		m2.liveScanID = 42
		updated, _ := m2.Update(scanResultMsg{
			id:   42,
			path: target,
			result: scanResult{
				State:      scanComplete,
				TotalSize:  fullSize,
				TotalFiles: 5,
				Entries:    []dirEntry{{Name: "item", Path: filepath.Join(target, "item"), Size: fullSize}},
			},
		})
		gotModel := updated.(model)
		gotModel.cancelBackgroundCacheWrites(nil)

		if got := gotModel.overviewSizeCache[target]; got != wantOverview {
			t.Fatalf("scanResultMsg(%s) overwrote overviewSizeCache = %d, want %d", target, got, wantOverview)
		}
		resetOverviewSnapshotForTest()
		if got, _, err := loadStoredOverviewMeasurement(target); err != nil || got != wantOverview {
			t.Fatalf("scanResultMsg(%s) overwrote disk overview snapshot = (%d, %v), want %d", target, got, err, wantOverview)
		}
	}

	t.Run("Home", func(t *testing.T) {
		assertProtected(t, home, homeOverviewSize, homeFullSize)
	})
	t.Run("User Library", func(t *testing.T) {
		assertProtected(t, library, libOverviewSize, libFullSize)
	})
	t.Run("Ordinary directory still updates overviewSizeCache", func(t *testing.T) {
		m := newModel(project, false)
		m.finishLiveScan(scanResult{
			State:      scanComplete,
			TotalSize:  projectSize,
			TotalFiles: 1,
			Entries:    []dirEntry{{Name: "proj.bin", Path: filepath.Join(project, "proj.bin"), Size: projectSize}},
		})
		m.cancelBackgroundCacheWrites(nil)
		if got := m.overviewSizeCache[project]; got != projectSize {
			t.Fatalf("finishLiveScan(project) overviewSizeCache = %d, want %d", got, projectSize)
		}
	})
}

func TestLoadOverviewCachedMeasurementSkipsFullBrowseFallbackForHomeAndLibrary(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	docs := filepath.Join(home, "Docs")
	library := filepath.Join(home, "Library")
	cloud := filepath.Join(library, "CloudStorage")
	project := filepath.Join(home, "Project")
	for _, dir := range []string{docs, library, cloud, project} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	writeFileWithSize(t, filepath.Join(docs, "doc.bin"), 16*1024)
	writeFileWithSize(t, filepath.Join(library, "app.bin"), 32*1024)
	writeFileWithSize(t, filepath.Join(cloud, "drive.bin"), 512*1024)
	writeFileWithSize(t, filepath.Join(project, "proj.bin"), 24*1024)

	const (
		homeFullSize = int64(900 * 1024)
		libFullSize  = int64(600 * 1024)
		projectSize  = int64(24 * 1024)
	)
	if err := saveCacheToDisk(home, scanResult{State: scanComplete, TotalSize: homeFullSize, TotalFiles: 3}); err != nil {
		t.Fatalf("saveCacheToDisk(home): %v", err)
	}
	if err := saveCacheToDisk(library, scanResult{State: scanComplete, TotalSize: libFullSize, TotalFiles: 2}); err != nil {
		t.Fatalf("saveCacheToDisk(library): %v", err)
	}
	if err := saveCacheToDisk(project, scanResult{State: scanComplete, TotalSize: projectSize, TotalFiles: 1}); err != nil {
		t.Fatalf("saveCacheToDisk(project): %v", err)
	}

	// Without an overview_sizes.json entry, Home and ~/Library must NOT fall back to full-browse .cache files.
	for _, target := range []string{home, library} {
		if size, _, err := loadOverviewCachedMeasurement(target); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("loadOverviewCachedMeasurement(%s) = (%d, %v), want os.ErrNotExist", target, size, err)
		}
		if size, _, err := loadStoredOverviewMeasurement(target); err == nil {
			t.Fatalf("loadOverviewCachedMeasurement(%s) unexpectedly persisted fallback snapshot %d", target, size)
		}
	}

	// Ordinary directories keep the full-browse .cache fallback.
	if size, state, err := loadOverviewCachedMeasurement(project); err != nil || size != projectSize || state != scanComplete {
		t.Fatalf("loadOverviewCachedMeasurement(project) = (%d, %s, %v), want (%d, complete, nil)", size, state, err, projectSize)
	}

	// JSON overview measurement ignores full-browse .cache for Home and ~/Library
	// and measures excluded sizes instead.
	overviewRows := []dirEntry{
		{Name: "Home", Path: home, IsDir: true, Size: -1},
		{Name: "User Library", Path: library, IsDir: true, Size: -1},
	}
	jsonOut := performOverviewScanForJSONWithEntries("/", nil, overviewRows)
	byPath := make(map[string]int64, len(jsonOut.Entries))
	for _, entry := range jsonOut.Entries {
		byPath[entry.Path] = entry.Size
	}
	if byPath[home] <= 0 || byPath[home] >= 256*1024 {
		t.Fatalf("JSON Home overview size = %d, expected ~/Library (including CloudStorage) to be excluded", byPath[home])
	}
	if byPath[library] <= 0 || byPath[library] >= 256*1024 {
		t.Fatalf("JSON User Library overview size = %d, expected CloudStorage to be excluded", byPath[library])
	}

	// Once overview_sizes.json holds genuine overview snapshots, loadOverviewCachedMeasurement returns them.
	if size, state, err := loadOverviewCachedMeasurement(home); err != nil || size != byPath[home] || state != scanComplete {
		t.Fatalf("warm loadOverviewCachedMeasurement(home) = (%d, %s, %v), want %d", size, state, err, byPath[home])
	}
	if size, state, err := loadOverviewCachedMeasurement(library); err != nil || size != byPath[library] || state != scanComplete {
		t.Fatalf("warm loadOverviewCachedMeasurement(library) = (%d, %s, %v), want %d", size, state, err, byPath[library])
	}
}

func TestMeasureOverviewSizeIgnoresOwnAtomicTempFiles(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	docs := filepath.Join(home, "Docs")
	cacheDir := filepath.Join(home, ".cache", "mole", "analyzer")
	otherDir := t.TempDir()
	for _, dir := range []string{docs, cacheDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	writeFileWithSize(t, filepath.Join(docs, "doc.bin"), 16*1024)
	writeFileWithSize(t, filepath.Join(home, ".cache", "other.bin"), 32*1024)
	writeFileWithSize(t, filepath.Join(cacheDir, overviewCacheFile+".12345.tmp"), 512*1024)
	writeFileWithSize(t, filepath.Join(otherDir, overviewCacheFile+".12345.tmp"), 512*1024)

	ctx := context.Background()
	homeSize, err := measureOverviewSize(ctx, home)
	if err != nil {
		t.Fatalf("measureOverviewSize(home): %v", err)
	}
	// Real ~/.cache bytes and ~/Docs stay counted, while Mole's atomic temp file is excluded.
	if homeSize < 48*1024 || homeSize >= 256*1024 {
		t.Fatalf("measureOverviewSize(home) = %d, want real bytes without 512 KiB cache temp file", homeSize)
	}

	otherSize, err := measureOverviewSize(ctx, otherDir)
	if err != nil {
		t.Fatalf("measureOverviewSize(otherDir): %v", err)
	}
	if otherSize < 512*1024 {
		t.Fatalf("measureOverviewSize(otherDir) = %d, want >= 512 KiB (non-Home scan must not ignore temp name)", otherSize)
	}
}

func TestStripMoleCacheTempDuErrors(t *testing.T) {
	cacheDir := "/tmp/home/.cache/mole/analyzer"
	onlyTemp := "du: " + cacheDir + "/overview_sizes.json.123.tmp: No such file or directory\n" +
		"du: " + cacheDir + "/entry-456.tmp: No such file or directory\n"
	if _, rem, stripped := stripMoleCacheTempDuErrors([]byte(onlyTemp), cacheDir); !stripped || rem != 0 {
		t.Fatalf("expected stripped=true and 0 remaining lines for Mole cache temp ENOENTs, got stripped=%v rem=%d", stripped, rem)
	}
	withReal := onlyTemp + "du: /tmp/home/Docs/real.bin: No such file or directory\n"
	got, rem, stripped := stripMoleCacheTempDuErrors([]byte(withReal), cacheDir)
	if !stripped || rem != 1 || !strings.Contains(string(got), "Docs/real.bin") {
		t.Fatalf("expected real ENOENT kept, got stripped=%v rem=%d stderr=%q", stripped, rem, string(got))
	}
	withPerm := onlyTemp + "du: /tmp/home/Secret: Permission denied\n"
	got, rem, stripped = stripMoleCacheTempDuErrors([]byte(withPerm), cacheDir)
	if !stripped || rem != 1 || !duReportedOnlyPermissionDenials(got) {
		t.Fatalf("expected remaining permission denial classified, got stripped=%v rem=%d stderr=%q", stripped, rem, string(got))
	}
	if _, rem, stripped = stripMoleCacheTempDuErrors([]byte("\n"), cacheDir); stripped || rem != 0 {
		t.Fatalf("expected blank stderr untouched, got stripped=%v rem=%d", stripped, rem)
	}
}

func TestTrailingSlashHomeStillIsolatesOverviewMeasurementAndTotal(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home+string(os.PathSeparator))
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	docs := filepath.Join(home, "Docs")
	library := filepath.Join(home, "Library")
	for _, dir := range []string{docs, library} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	writeFileWithSize(t, filepath.Join(docs, "doc.bin"), 16*1024)
	writeFileWithSize(t, filepath.Join(library, "heavy.bin"), 512*1024)

	for _, candidate := range []string{home, home + string(os.PathSeparator), library, library + string(os.PathSeparator)} {
		if !overviewUsesFilteredMeasurement(candidate) {
			t.Fatalf("overviewUsesFilteredMeasurement(%q) = false, want true", candidate)
		}
	}

	homeSize, err := measureOverviewSize(context.Background(), home+string(os.PathSeparator))
	if err != nil {
		t.Fatalf("measureOverviewSize(home): %v", err)
	}
	if homeSize <= 0 || homeSize >= 512*1024 {
		t.Fatalf("measureOverviewSize with trailing-slash HOME = %d, expected ~/Library (512 KiB) excluded", homeSize)
	}

	total := overviewTotalSize([]dirEntry{
		{Name: "Home", Path: home + string(os.PathSeparator), Size: 100},
		{Name: "User Library", Path: library, Size: 500},
	})
	if total != 600 {
		t.Fatalf("overviewTotalSize with trailing-slash HOME = %d, want 600", total)
	}
}

func TestFullBrowseScannersSkipFilteredLibraryOverviewSnapshot(t *testing.T) {
	for _, tc := range []struct {
		name          string
		trailingSlash bool
	}{
		{name: "clean HOME", trailingSlash: false},
		{name: "trailing-slash HOME", trailingSlash: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			envHome := home
			if tc.trailingSlash {
				envHome = home + string(os.PathSeparator)
			}
			t.Setenv("HOME", envHome)
			resetOverviewSnapshotForTest()
			t.Cleanup(resetOverviewSnapshotForTest)

			docs := filepath.Join(home, "Docs")
			library := filepath.Join(home, "Library")
			cloud := filepath.Join(library, "CloudStorage")
			for _, dir := range []string{docs, library, cloud} {
				if err := os.MkdirAll(dir, 0o755); err != nil {
					t.Fatal(err)
				}
			}
			const (
				docSize   = 16 * 1024
				appSize   = 32 * 1024
				cloudSize = 512 * 1024
			)
			writeFileWithSize(t, filepath.Join(docs, "doc.bin"), docSize)
			writeFileWithSize(t, filepath.Join(library, "app.bin"), appSize)
			writeFileWithSize(t, filepath.Join(cloud, "drive.bin"), cloudSize)

			// Warm the overview snapshot for ~/Library (which intentionally excludes CloudStorage).
			libOverview, err := measureOverviewSize(context.Background(), library)
			if err != nil {
				t.Fatalf("measureOverviewSize(library): %v", err)
			}
			if libOverview <= 0 || libOverview >= cloudSize {
				t.Fatalf("overview snapshot for Library = %d, expected CloudStorage (%d) excluded", libOverview, cloudSize)
			}

			// 1. Concurrent full-browse scanner (scanner.go) must count CloudStorage.
			var filesScanned, dirsScanned, bytesScanned int64
			current := &atomic.Value{}
			current.Store("")
			ctx := context.Background()
			concurrentResult, err := scanPathConcurrentWithLimiter(
				ctx, home, &filesScanned, &dirsScanned, &bytesScanned, current,
				false, maxEntries, nil, scanCacheReuse, newScanPublication(ctx, nil),
			)
			if err != nil {
				t.Fatalf("scanPathConcurrentWithLimiter(home): %v", err)
			}
			var concurrentLibSize int64
			for _, entry := range concurrentResult.Entries {
				if entry.Path == library {
					concurrentLibSize = entry.Size
					break
				}
			}
			if concurrentLibSize < appSize+cloudSize {
				t.Fatalf("scanner.go Library row = %d, want >= %d (must not reuse filtered overview snapshot %d)",
					concurrentLibSize, appSize+cloudSize, libOverview)
			}

			// Drop any subdir .cache written by scanner.go so live_scan.go exercises the overview snapshot guard directly.
			removeCacheEntry(library)

			// 2. Live full-browse scanner (live_scan.go) must also count CloudStorage.
			var liveFiles, liveDirs, liveBytes int64
			liveCurrent := &atomic.Value{}
			liveCurrent.Store("")
			liveMsg := drainLiveScanToResultMsg(
				t,
				startLiveScanCmd(1, home, newScanPublication(ctx, nil), &liveFiles, &liveDirs, &liveBytes, liveCurrent, scanCacheReuse)().(liveScanStartMsg),
			)
			if liveMsg.err != nil {
				t.Fatalf("startLiveScanCmd(home): %v", liveMsg.err)
			}
			var liveLibSize int64
			for _, entry := range liveMsg.result.Entries {
				if entry.Path == library {
					liveLibSize = entry.Size
					break
				}
			}
			if liveLibSize < appSize+cloudSize {
				t.Fatalf("live_scan.go Library row = %d, want >= %d (must not reuse filtered overview snapshot %d)",
					liveLibSize, appSize+cloudSize, libOverview)
			}

			// Confirm the genuine filtered overview snapshot on disk was left intact.
			resetOverviewSnapshotForTest()
			if stored, _, err := loadStoredOverviewMeasurement(library); err != nil || stored != libOverview {
				t.Fatalf("stored Library overview snapshot = (%d, %v), want %d", stored, err, libOverview)
			}
		})
	}
}

func TestFullBrowseScannersSkipRenamedFilteredLibraryOverviewSnapshot(t *testing.T) {
	for _, tc := range []struct {
		name          string
		trailingSlash bool
	}{
		{name: "clean HOME", trailingSlash: false},
		{name: "trailing-slash HOME", trailingSlash: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			envHome := home
			if tc.trailingSlash {
				envHome = home + string(os.PathSeparator)
			}
			t.Setenv("HOME", envHome)
			resetOverviewSnapshotForTest()
			t.Cleanup(resetOverviewSnapshotForTest)

			library := filepath.Join(home, "Library")
			cloud := filepath.Join(library, "CloudStorage")
			if err := os.MkdirAll(cloud, 0o755); err != nil {
				t.Fatal(err)
			}
			const (
				appSize   = 32 * 1024
				cloudSize = 512 * 1024
			)
			writeFileWithSize(t, filepath.Join(library, "app.bin"), appSize)
			writeFileWithSize(t, filepath.Join(cloud, "drive.bin"), cloudSize)

			// Capture the filtered overview snapshot while CloudStorage exists,
			// then reload from disk to verify the Filtered bit round-trips.
			libOverview, err := measureOverviewSize(context.Background(), library)
			if err != nil {
				t.Fatalf("measureOverviewSize(library): %v", err)
			}
			if libOverview <= 0 || libOverview >= cloudSize {
				t.Fatalf("overview snapshot for Library = %d, expected CloudStorage (%d) excluded", libOverview, cloudSize)
			}
			resetOverviewSnapshotForTest()

			// Rename CloudStorage inside ~/Library so current directory inspection
			// no longer sees an overview-ignored name.
			if err := os.Rename(cloud, filepath.Join(library, "LocalArchive")); err != nil {
				t.Fatalf("rename CloudStorage: %v", err)
			}

			// 1. scanner.go must still reject the filtered overview snapshot.
			var filesScanned, dirsScanned, bytesScanned int64
			current := &atomic.Value{}
			current.Store("")
			ctx := context.Background()
			concurrentResult, err := scanPathConcurrentWithLimiter(
				ctx, home, &filesScanned, &dirsScanned, &bytesScanned, current,
				false, maxEntries, nil, scanCacheReuse, newScanPublication(ctx, nil),
			)
			if err != nil {
				t.Fatalf("scanPathConcurrentWithLimiter(home): %v", err)
			}
			var concurrentLibSize int64
			for _, entry := range concurrentResult.Entries {
				if entry.Path == library {
					concurrentLibSize = entry.Size
					break
				}
			}
			if concurrentLibSize < appSize+cloudSize {
				t.Fatalf("scanner.go Library row after rename = %d, want >= %d (filtered overview snapshot %d reused)",
					concurrentLibSize, appSize+cloudSize, libOverview)
			}

			// Drop subdir .cache so live_scan.go exercises the overview snapshot guard directly.
			removeCacheEntry(library)

			// 2. live_scan.go must also reject the filtered overview snapshot.
			var liveFiles, liveDirs, liveBytes int64
			liveCurrent := &atomic.Value{}
			liveCurrent.Store("")
			liveMsg := drainLiveScanToResultMsg(
				t,
				startLiveScanCmd(1, home, newScanPublication(ctx, nil), &liveFiles, &liveDirs, &liveBytes, liveCurrent, scanCacheReuse)().(liveScanStartMsg),
			)
			if liveMsg.err != nil {
				t.Fatalf("startLiveScanCmd(home): %v", liveMsg.err)
			}
			var liveLibSize int64
			for _, entry := range liveMsg.result.Entries {
				if entry.Path == library {
					liveLibSize = entry.Size
					break
				}
			}
			if liveLibSize < appSize+cloudSize {
				t.Fatalf("live_scan.go Library row after rename = %d, want >= %d (filtered overview snapshot %d reused)",
					liveLibSize, appSize+cloudSize, libOverview)
			}

			// Overview mode itself still reads the stored overview snapshot.
			if got, _, err := loadOverviewCachedMeasurement(library); err != nil || got != libOverview {
				t.Fatalf("loadOverviewCachedMeasurement(library) = (%d, %v), want %d", got, err, libOverview)
			}
		})
	}
}

func TestTrailingSlashHomeDeduplicatesHardlinkAcrossDocumentsAndLibrary(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home+string(os.PathSeparator))
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	docs := filepath.Join(home, "Documents")
	library := filepath.Join(home, "Library")
	for _, dir := range []string{docs, library} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	original := filepath.Join(docs, "shared.bin")
	linked := filepath.Join(library, "shared.bin")
	writeFileWithSize(t, original, 128*1024)
	if err := os.Link(original, linked); err != nil {
		t.Fatalf("os.Link: %v", err)
	}
	info, err := os.Stat(original)
	if err != nil {
		t.Fatalf("stat original: %v", err)
	}
	wantTotal := getActualFileSize(original, info)

	// Warm an unfiltered ~/Library overview snapshot (no CloudStorage/Mobile Documents).
	if _, err := measureOverviewSize(context.Background(), library); err != nil {
		t.Fatalf("measureOverviewSize(library): %v", err)
	}

	sumDocsAndLibrary := func(entries []dirEntry) int64 {
		var sum int64
		for _, entry := range entries {
			if entry.Path == docs || entry.Path == library {
				sum += entry.Size
			}
		}
		return sum
	}

	// 1. Concurrent full-browse scanner (scanner.go) must count the hardlink once
	// across Documents + Library (excluding ~/.cache created by the overview store).
	var filesScanned, dirsScanned, bytesScanned int64
	current := &atomic.Value{}
	current.Store("")
	ctx := context.Background()
	concurrentResult, err := scanPathConcurrentWithLimiter(
		ctx, home, &filesScanned, &dirsScanned, &bytesScanned, current,
		false, maxEntries, nil, scanCacheReuse, newScanPublication(ctx, nil),
	)
	if err != nil {
		t.Fatalf("scanPathConcurrentWithLimiter(home): %v", err)
	}
	if got := sumDocsAndLibrary(concurrentResult.Entries); got != wantTotal {
		t.Fatalf("scanner.go Documents+Library = %d, want %d (cross-dir hardlink double-counted)", got, wantTotal)
	}

	// 2. Live full-browse scanner (live_scan.go) must also count the hardlink once.
	var liveFiles, liveDirs, liveBytes int64
	liveCurrent := &atomic.Value{}
	liveCurrent.Store("")
	liveMsg := drainLiveScanToResultMsg(
		t,
		startLiveScanCmd(1, home, newScanPublication(ctx, nil), &liveFiles, &liveDirs, &liveBytes, liveCurrent, scanCacheReuse)().(liveScanStartMsg),
	)
	if liveMsg.err != nil {
		t.Fatalf("startLiveScanCmd(home): %v", liveMsg.err)
	}
	if got := sumDocsAndLibrary(liveMsg.result.Entries); got != wantTotal {
		t.Fatalf("live_scan.go Documents+Library = %d, want %d (cross-dir hardlink double-counted)", got, wantTotal)
	}
}

func TestPriorSchemaVersionOverviewSnapshotsRejected(t *testing.T) {
	const previousSchemaVersion = 17
	if cacheSchemaVersion <= previousSchemaVersion {
		t.Fatalf("cacheSchemaVersion = %d, want > %d to invalidate pre-fix overview snapshots", cacheSchemaVersion, previousSchemaVersion)
	}

	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	storePath, err := getOverviewSizeStorePath()
	if err != nil {
		t.Fatalf("getOverviewSizeStorePath: %v", err)
	}
	stale := map[string]overviewSizeSnapshot{
		home: {
			Size:          999 << 20,
			Updated:       time.Now(),
			SchemaVersion: previousSchemaVersion,
		},
	}
	data, err := json.Marshal(stale)
	if err != nil {
		t.Fatalf("marshal stale snapshot: %v", err)
	}
	if err := os.WriteFile(storePath, data, 0o644); err != nil {
		t.Fatalf("write stale snapshot: %v", err)
	}

	if size, _, err := loadStoredOverviewMeasurement(home); err == nil {
		t.Fatalf("expected schema v%d snapshot to be rejected, got size %d", previousSchemaVersion, size)
	}
}

func TestOverviewSnapshotRecoversAfterDamage(t *testing.T) {
	for name, damaged := range map[string]string{"truncated": "{", "invalid": "not JSON", "null": "null"} {
		t.Run(name, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			t.Setenv("XDG_CACHE_HOME", filepath.Join(home, "cache"))
			resetOverviewSnapshotForTest()
			t.Cleanup(resetOverviewSnapshotForTest)
			if err := storeOverviewSize(home, 4096); err != nil {
				t.Fatal(err)
			}
			store, err := getOverviewSizeStorePath()
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(store, []byte(damaged), 0600); err != nil {
				t.Fatal(err)
			}
			if size, _, err := loadStoredOverviewMeasurement(home); err == nil || size != 0 {
				t.Fatalf("damaged store returned %d, %v", size, err)
			}
			if raw, err := os.ReadFile(store); err != nil || string(raw) != damaged {
				t.Fatalf("reader changed the store: %q, %v", raw, err)
			}
			if err := storeOverviewSize(home, 8192); err != nil {
				t.Fatal(err)
			}
			resetOverviewSnapshotForTest()
			if size, state, err := loadStoredOverviewMeasurement(home); err != nil || state != scanComplete || size != 8192 {
				t.Fatalf("reloaded snapshot: %d, %v, %v", size, state, err)
			}
		})
	}
}

func TestLibraryOverviewWithCloudStorageSymlink(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	library := filepath.Join(home, "Library")
	if err := os.Mkdir(library, 0700); err != nil {
		t.Fatal(err)
	}
	target := t.TempDir()
	const cloudSize = 512 << 10
	writeFileWithSize(t, filepath.Join(target, "drive.bin"), cloudSize)
	writeFileWithSize(t, filepath.Join(library, "app.bin"), 32<<10)
	if err := os.Symlink(target, filepath.Join(library, "CloudStorage")); err != nil {
		t.Fatal(err)
	}
	size, err := measureOverviewSize(context.Background(), library)
	if err != nil || size <= 0 || size >= cloudSize {
		t.Fatalf("Library measurement = %d, %v", size, err)
	}

	// A symlink need not appear in the directory ignore list. A full result
	// without the ignored-directory flag must still respect the Library key.
	m := newModel(library, false)
	m.overviewSizeCache[library] = size
	m.liveScanID = 1
	updated, _ := m.Update(scanResultMsg{id: 1, path: library, result: scanResult{State: scanComplete, TotalSize: cloudSize}})
	got := updated.(model)
	got.cancelBackgroundCacheWrites(nil)
	if got.totalSize != cloudSize || got.overviewSizeCache[library] != size {
		t.Fatalf("browse = %d, overview = %d, want %d and %d", got.totalSize, got.overviewSizeCache[library], cloudSize, size)
	}
	resetOverviewSnapshotForTest()
	if disk, err := loadStoredOverviewSize(library); err != nil || disk != size {
		t.Fatalf("stored Library = %d, %v, want %d", disk, err, size)
	}
}
