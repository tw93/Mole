//go:build darwin

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// scripts/test.sh sets TMPDIR="$TEST_SYSTEM_STUB_DIR/tmp", and "tmp" is in
// foldDirs, which causes findLargeFilesWithSpotlight to skip paths beneath it.
// Prefer the non-folded parent of os.TempDir() so the Spotlight consent check
// runs inside scripts/test.sh as well as standalone go test.
func unfoldedConsentHome(t *testing.T) string {
	t.Helper()
	base := ""
	if isInFoldedDir(os.TempDir()) {
		parent := filepath.Dir(filepath.Clean(os.TempDir()))
		if !isInFoldedDir(parent) {
			base = parent
		}
	}
	home, err := os.MkdirTemp(base, "mole-analyze-home-")
	if err != nil {
		return scanHome(t)
	}
	t.Cleanup(func() {
		deadline := time.Now().Add(5 * time.Second)
		for {
			if err := os.RemoveAll(home); err == nil {
				return
			}
			if time.Now().After(deadline) {
				t.Errorf("remove test home: %v", err)
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
	})
	return home
}

func TestConsentGateClosesMediaPhotosAndContainersWithoutFullDiskAccess(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}

	home := unfoldedConsentHome(t)
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	const payloadBytes = 256 * 1024

	closedFolders := []string{
		"Music/Music",
		"Movies/TV",
		"Library/Photos",
		"Library/Caches/com.apple.Music",
		"Pictures/Photos Library.photoslibrary",
		"Pictures/照片图库.photoslibrary",
		"Movies/Old/Trip.imovielibrary",
		"Library/Containers",
		"Library/Group Containers",
	}
	openFolders := []string{
		"Music/Logic",
		"Movies/Clips",
		"Pictures/Wallpapers",
		"Library/Application Support/Example",
		"Library/Caches/Homebrew",
	}

	for _, rel := range append(slices.Clone(closedFolders), openFolders...) {
		writeFileWithSize(t, filepath.Join(home, rel, "a.bin"), payloadBytes)
	}
	writeFileWithSize(t, filepath.Join(home, "Library/Containers/com.docker.docker/Data/vms/0/Docker.raw"), payloadBytes)
	writeFileWithSize(t, filepath.Join(home, "Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/disk.img"), payloadBytes)

	externalRoot := t.TempDir()
	externalPhotos := filepath.Join(externalRoot, "Old.PhotosLibrary")
	writeFileWithSize(t, filepath.Join(externalPhotos, "originals", "a.bin"), payloadBytes)
	writeFileWithSize(t, filepath.Join(externalRoot, "OpenDocs", "b.bin"), payloadBytes)

	t.Setenv("MOLE_HAS_FDA", "0")

	// Direct scans of closed roots must fail with ErrPermission before opening them.
	for _, rel := range append(slices.Clone(closedFolders), "Library/Containers/com.docker.docker/Data") {
		target := filepath.Join(home, rel)
		var files, dirs, bytes int64
		current := &atomic.Value{}
		current.Store("")
		if _, err := scanPathConcurrentWithOptions(context.Background(), target, &files, &dirs, &bytes, current, false, 0); !errors.Is(err, fs.ErrPermission) {
			t.Fatalf("scan %s without FDA: err=%v, want fs.ErrPermission", rel, err)
		}
		if _, err := measureOverviewSize(context.Background(), target); !errors.Is(err, fs.ErrPermission) {
			t.Fatalf("overview %s without FDA: err=%v, want fs.ErrPermission", rel, err)
		}
		if _, err := getDirectoryLogicalSizeWithExclude(context.Background(), target, "", nil); !errors.Is(err, fs.ErrPermission) {
			t.Fatalf("logical walk %s without FDA: err=%v, want fs.ErrPermission", rel, err)
		}
	}
	if _, err := measureOverviewSize(context.Background(), externalPhotos); !errors.Is(err, fs.ErrPermission) {
		t.Fatalf("external .PhotosLibrary without FDA: err=%v, want fs.ErrPermission", err)
	}

	// Parent scans keep open siblings readable while leaving closed libraries unopened.
	for _, tc := range []struct {
		parent      string
		maxExpected int64
	}{
		{"Music", 2 * payloadBytes},
		{"Movies", 2 * payloadBytes},
		{"Pictures", 2 * payloadBytes},
	} {
		parentPath := filepath.Join(home, tc.parent)
		var files, dirs, bytes int64
		current := &atomic.Value{}
		current.Store("")
		res, err := scanPathConcurrentWithOptions(context.Background(), parentPath, &files, &dirs, &bytes, current, false, 0)
		if err != nil {
			t.Fatalf("scan %s: %v", tc.parent, err)
		}
		if res.State != scanPartial {
			t.Fatalf("scan %s state = %s, want partial when closed library is skipped", tc.parent, res.State)
		}
		if res.TotalSize < payloadBytes || res.TotalSize >= tc.maxExpected {
			t.Fatalf("scan %s total = %d, want [%d, %d)", tc.parent, res.TotalSize, payloadBytes, tc.maxExpected)
		}

		duBytes, _ := measureOverviewSize(context.Background(), parentPath)
		if duBytes < payloadBytes || duBytes >= tc.maxExpected {
			t.Fatalf("du overview %s = %d, want [%d, %d)", tc.parent, duBytes, payloadBytes, tc.maxExpected)
		}

		walkBytes, walkErr := getDirectoryLogicalSizeWithExclude(context.Background(), parentPath, "", nil)
		if !errors.Is(walkErr, fs.ErrPermission) {
			t.Fatalf("logical walk %s err = %v, want fs.ErrPermission", tc.parent, walkErr)
		}
		if walkBytes < payloadBytes || walkBytes >= tc.maxExpected {
			t.Fatalf("logical walk %s = %d, want [%d, %d)", tc.parent, walkBytes, payloadBytes, tc.maxExpected)
		}
	}

	// Home overview (excluding Library) counts Music/Logic, Movies/Clips, and Pictures/Wallpapers
	// while leaving Music/Music, Movies/TV, *.photoslibrary, and *.imovielibrary closed.
	homeSize, _ := measureOverviewSize(context.Background(), home)
	if homeSize < 3*payloadBytes || homeSize >= 4*payloadBytes {
		t.Fatalf("Home overview without FDA = %d, want [%d, %d) (3 open siblings only)", homeSize, 3*payloadBytes, 4*payloadBytes)
	}

	// User Library overview and folded Caches walk count Example + Homebrew while leaving
	// Photos, Caches/com.apple.Music, Containers, and Group Containers closed.
	libraryPath := filepath.Join(home, "Library")
	libDuSize, err := measureOverviewSize(context.Background(), libraryPath)
	if !errors.Is(err, fs.ErrPermission) {
		t.Fatalf("Library overview without FDA: err=%v, want fs.ErrPermission for the closed folders", err)
	}
	if libDuSize < 2*payloadBytes || libDuSize >= 3*payloadBytes {
		t.Fatalf("Library overview without FDA = %d, want [%d, %d) (Example + Homebrew only)", libDuSize, 2*payloadBytes, 3*payloadBytes)
	}

	var lFiles, lDirs, lBytes int64
	lCur := &atomic.Value{}
	lCur.Store("")
	libWalk, err := scanPathConcurrentWithOptions(context.Background(), libraryPath, &lFiles, &lDirs, &lBytes, lCur, false, 0)
	if err != nil {
		t.Fatalf("Library walk without FDA: %v", err)
	}
	if libWalk.State != scanPartial {
		t.Fatalf("Library walk without FDA state = %s, want partial", libWalk.State)
	}
	if libWalk.TotalSize < 2*payloadBytes || libWalk.TotalSize >= 3*payloadBytes {
		t.Fatalf("Library walk without FDA = %d, want [%d, %d)", libWalk.TotalSize, 2*payloadBytes, 3*payloadBytes)
	}

	// External root scan skips Old.PhotosLibrary and counts OpenDocs.
	extDu, err := measureOverviewSize(context.Background(), externalRoot)
	if err != nil {
		t.Fatalf("external overview without FDA: %v", err)
	}
	if extDu < payloadBytes || extDu >= 2*payloadBytes {
		t.Fatalf("external overview without FDA = %d, want [%d, %d)", extDu, payloadBytes, 2*payloadBytes)
	}

	// Spotlight large-file results inside closed folders are skipped before Lstat.
	if !isInFoldedDir(home) {
		origSpotlight := spotlightQueryRunner
		t.Cleanup(func() { spotlightQueryRunner = origSpotlight })
		closedMediaFile := filepath.Join(home, "Music/Music/a.bin")
		openMediaFile := filepath.Join(home, "Music/Logic/a.bin")
		spotlightQueryRunner = func(context.Context, string, string) ([]byte, error) {
			return []byte(closedMediaFile + "\x00" + openMediaFile + "\x00"), nil
		}
		matches, err := findLargeFilesWithSpotlight(context.Background(), home, 1, nil)
		if err != nil {
			t.Fatalf("findLargeFilesWithSpotlight: %v", err)
		}
		if len(matches) != 1 || matches[0].Path != openMediaFile {
			t.Fatalf("Spotlight without FDA returned %+v, want only %s", matches, openMediaFile)
		}
	}

	// Insights do not probe Containers or Group Containers without FDA.
	for _, entry := range createInsightEntries() {
		if entry.Name == "Docker Data" || entry.Name == "OrbStack Data" {
			t.Fatalf("createInsightEntries without FDA probed container insight: %+v", entry)
		}
	}

	// Granting Full Disk Access opens every library and container again.
	t.Setenv("MOLE_HAS_FDA", "1")
	resetOverviewSnapshotForTest()
	musicAll, err := measureOverviewSize(context.Background(), filepath.Join(home, "Music"))
	if err != nil || musicAll < 2*payloadBytes {
		t.Fatalf("Music overview with FDA = %d, err = %v, want >= %d", musicAll, err, 2*payloadBytes)
	}
	extAll, err := measureOverviewSize(context.Background(), externalPhotos)
	if err != nil || extAll < payloadBytes {
		t.Fatalf("external .PhotosLibrary with FDA = %d, err = %v, want >= %d", extAll, err, payloadBytes)
	}
}

func TestConsentGatePathPredicatesAndNeverOpensClosedLibraries(t *testing.T) {
	home := "/Users/test"
	denied := newConsentGate(home, false)
	granted := newConsentGate(home, true)

	for _, closed := range []string{
		"/Users/test/Music/Music",
		"/Users/test/Music/Music/Media.localized",
		"/Users/test/Movies/TV",
		"/Users/test/Movies/TV/Media",
		"/Users/test/Library/Photos",
		"/Users/test/Library/Photos/Libraries",
		"/Users/test/Library/Caches/com.apple.Music",
		"/Users/test/Library/Caches/com.apple.Music/fsCachedData",
		"/Users/test/Pictures/Photos Library.photoslibrary",
		"/Users/test/Pictures/照片图库.photoslibrary/originals",
		"/Users/test/Movies/Old/Trip.imovielibrary",
		"/Volumes/Backup/Old.PhotosLibrary/originals",
		"/Users/test/Library/Containers",
		"/Users/test/Library/Containers/com.apple.Notes/Data",
		"/Users/test/Library/Group Containers",
		"/Users/test/Library/Group Containers/group.com.apple.notes",
	} {
		if !denied.isBlocked(closed) {
			t.Fatalf("denied gate left %q open", closed)
		}
		if granted.isBlocked(closed) {
			t.Fatalf("granted gate closed %q", closed)
		}
	}

	for _, open := range []string{
		"/Users/test",
		"/Users/test/Music",
		"/Users/test/Music/Logic",
		"/Users/test/Movies",
		"/Users/test/Movies/Clips",
		"/Users/test/Pictures",
		"/Users/test/Pictures/Wallpapers",
		"/Users/test/Pictures/photoslibrary.txt",
		"/Users/test/Library",
		"/Users/test/Library/Caches",
		"/Users/test/Library/Caches/Homebrew",
		"/Users/test/Documents",
		"/Users/test/Downloads",
	} {
		if denied.isBlocked(open) {
			t.Fatalf("denied gate falsely closed %q", open)
		}
	}

	for _, reaching := range []string{
		"/Users/test",
		"/Users/test/Pictures",
		"/Users/test/Music",
		"/Users/test/Movies",
		"/Users/test/Library",
		"/Users/test/Library/Caches",
	} {
		if !denied.reachesBlocked(reaching) {
			t.Fatalf("reachesBlocked(%q) = false, want true", reaching)
		}
		if granted.reachesBlocked(reaching) {
			t.Fatalf("granted reachesBlocked(%q) = true, want false", reaching)
		}
	}
	if denied.reachesBlocked("/Users/test/Documents") {
		t.Fatal("Documents must not report reachesBlocked")
	}

	// /private/var and /var spellings must match without filesystem access.
	varGate := newConsentGate("/var/folders/xx/temp-home", false)
	if !varGate.isBlocked("/private/var/folders/xx/temp-home/Music/Music") {
		t.Fatal("expected /private/var spelling to match /var home")
	}

	// Unknown grant ("unknown") must fail closed like denied (157296a6 parity).
	t.Setenv("HOME", home)
	t.Setenv("MOLE_HAS_FDA", "unknown")
	if !currentConsentGate().isBlocked("/Users/test/Library/Containers/com.example.app") {
		t.Fatal("MOLE_HAS_FDA=unknown must treat Full Disk Access as not granted")
	}

	// Unset MOLE_HAS_FDA consults fullDiskAccessProbeFn.
	origProbe := fullDiskAccessProbeFn
	t.Cleanup(func() { fullDiskAccessProbeFn = origProbe })
	t.Setenv("MOLE_HAS_FDA", "")
	fullDiskAccessProbeFn = func() bool { return false }
	consentSnapshotMu.Lock()
	consentCached = consentSnapshot{}
	consentSnapshotMu.Unlock()
	if !currentConsentGate().isBlocked("/Users/test/Movies/TV") {
		t.Fatal("unset MOLE_HAS_FDA with denied probe must block Movies/TV")
	}
	fullDiskAccessProbeFn = func() bool { return true }
	consentSnapshotMu.Lock()
	consentCached = consentSnapshot{}
	consentSnapshotMu.Unlock()
	if currentConsentGate().isBlocked("/Users/test/Movies/TV") {
		t.Fatal("unset MOLE_HAS_FDA with granted probe must open Movies/TV")
	}

	// Spy openDirFn + live TUI initial scan to verify closed directories are never opened.
	fixtureHome := scanHome(t)
	t.Setenv("HOME", fixtureHome)
	t.Setenv("MOLE_HAS_FDA", "0")
	writeFileWithSize(t, filepath.Join(fixtureHome, "Music/Music/secret.m4a"), 64*1024)
	writeFileWithSize(t, filepath.Join(fixtureHome, "Music/Logic/open.wav"), 64*1024)
	writeFileWithSize(t, filepath.Join(fixtureHome, "Pictures/Vacation.photoslibrary/img.jpg"), 64*1024)
	writeFileWithSize(t, filepath.Join(fixtureHome, "Pictures/Wallpapers/bg.png"), 64*1024)

	gate := currentConsentGate()
	origOpen := openDirFn
	t.Cleanup(func() { openDirFn = origOpen })
	openDirFn = func(p string, flags int, mode uint32) (int, error) {
		if gate.isBlocked(p) {
			t.Errorf("openDirFn called on consent-blocked path: %s", p)
		}
		return origOpen(p, flags, mode)
	}

	if _, _, err := readLiveScanInitialEntries(filepath.Join(fixtureHome, "Music/Music"), nil); !errors.Is(err, fs.ErrPermission) {
		t.Fatalf("readLiveScanInitialEntries on closed Music/Music: err=%v, want fs.ErrPermission", err)
	}
	if _, err := readScanDir(filepath.Join(fixtureHome, "Pictures/Vacation.photoslibrary")); !errors.Is(err, fs.ErrPermission) {
		t.Fatalf("readScanDir on closed .photoslibrary: err=%v, want fs.ErrPermission", err)
	}

	initial, targets, err := readLiveScanInitialEntries(filepath.Join(fixtureHome, "Music"), nil)
	if err != nil {
		t.Fatalf("readLiveScanInitialEntries(Music): %v", err)
	}
	if initial.State != scanPartial {
		t.Fatalf("initial Music state = %s, want partial", initial.State)
	}
	for _, target := range targets {
		if gate.isBlocked(target.path) {
			t.Fatalf("live scan queued consent-blocked target: %+v", target)
		}
	}
}

func TestConsentGateGuardsCleanableRenderJsonAndCachePaths(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}

	home := scanHome(t)
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)

	cargoTag := []byte(cacheDirTagSignature + "\n# This file is a cache directory tag created by cargo.\n")
	closedMusic := filepath.Join(home, "Music", "Music")
	closedPhotos := filepath.Join(home, "Pictures", "Photos Library.photoslibrary")
	openMusic := filepath.Join(home, "Music", "Logic")
	openPics := filepath.Join(home, "Pictures", "Wallpapers")

	writeFileWithSize(t, filepath.Join(closedMusic, "track.m4a"), 256*1024)
	writeFileWithSize(t, filepath.Join(closedPhotos, "originals", "img.heic"), 256*1024)
	if err := os.WriteFile(filepath.Join(closedMusic, cacheDirTagFileName), cargoTag, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(closedPhotos, cacheDirTagFileName), cargoTag, 0o644); err != nil {
		t.Fatal(err)
	}
	writeFileWithSize(t, filepath.Join(openMusic, "beat.wav"), 128*1024)
	writeFileWithSize(t, filepath.Join(openPics, "wall.png"), 128*1024)

	// Populate a v20 cache entry and overview snapshot under FDA=1 first.
	t.Setenv("MOLE_HAS_FDA", "1")
	if !isCleanableDir(closedMusic) || !isCleanableDir(closedPhotos) {
		t.Fatal("expected fixture CACHEDIR.TAG to report cleanable when FDA=1")
	}
	var f1, d1, b1 int64
	cur1 := &atomic.Value{}
	cur1.Store("")
	fdaRes, err := scanPathConcurrentWithOptions(context.Background(), closedMusic, &f1, &d1, &b1, cur1, false, 0)
	if err != nil {
		t.Fatalf("scan closedMusic with FDA=1: %v", err)
	}
	if err := saveCacheToDisk(closedMusic, fdaRes); err != nil {
		t.Fatalf("saveCacheToDisk with FDA=1: %v", err)
	}
	if err := storeOverviewSize(closedMusic, fdaRes.TotalSize); err != nil {
		t.Fatalf("storeOverviewSize with FDA=1: %v", err)
	}
	if _, err := loadCacheFromDisk(closedMusic); err != nil {
		t.Fatalf("expected warm v20 cache under FDA=1: %v", err)
	}

	// Switch to non-FDA and lock the closed folders chmod 000 + openDirFn spy.
	t.Setenv("MOLE_HAS_FDA", "0")
	gate := currentConsentGate()
	for _, dir := range []string{closedMusic, closedPhotos} {
		if err := os.Chmod(dir, 0o000); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() {
		_ = os.Chmod(closedMusic, 0o755)
		_ = os.Chmod(closedPhotos, 0o755)
	})

	origOpen := openDirFn
	t.Cleanup(func() { openDirFn = origOpen })
	openDirFn = func(p string, flags int, mode uint32) (int, error) {
		if gate.isBlocked(p) {
			t.Errorf("openDirFn called on consent-blocked path: %s", p)
		}
		return origOpen(p, flags, mode)
	}

	// 1. isCleanableDir / hasBuildToolCacheDirTag must return false before Lstat.
	if isCleanableDir(closedMusic) || hasBuildToolCacheDirTag(closedMusic) {
		t.Fatal("isCleanableDir probed CACHEDIR.TAG inside closed Music/Music without FDA")
	}
	if isCleanableDir(closedPhotos) || hasBuildToolCacheDirTag(closedPhotos) {
		t.Fatal("isCleanableDir probed CACHEDIR.TAG inside closed Photos Library without FDA")
	}

	// 2. TUI View() and --json on ~/Music and ~/Pictures must render unavailable
	// rows with Cleanable=false and zero probes into closed folders.
	for _, parent := range []string{filepath.Join(home, "Music"), filepath.Join(home, "Pictures")} {
		m := newModel(parent, false)
		m.width, m.height = 100, 30
		start := m.scanFreshCmd(parent)().(liveScanStartMsg)
		updated, _ := m.Update(start)
		m = updated.(model)
		_ = m.View()
		cancelAndDrainLiveScan(start)
		m.cancelBackgroundCacheWrites(nil)

		var buf bytes.Buffer
		if err := writeJSONResults(&buf, []string{parent}, false); err != nil {
			t.Fatalf("writeJSONResults(%s): %v", parent, err)
		}
		var out struct {
			Entries []struct {
				Path      string `json:"path"`
				Cleanable bool   `json:"cleanable"`
			} `json:"entries"`
		}
		if err := json.Unmarshal(buf.Bytes(), &out); err != nil {
			t.Fatalf("unmarshal JSON(%s): %v", parent, err)
		}
		for _, entry := range out.Entries {
			if gate.isBlocked(entry.Path) && entry.Cleanable {
				t.Fatalf("JSON marked closed library %s cleanable without FDA", entry.Path)
			}
		}
	}

	// 3. readDirectoryVersion, loadCacheFromDisk, and loadStaleCacheFromDisk
	// must refuse v20 entries written under FDA=1.
	if _, err := readDirectoryVersion(closedMusic); !errors.Is(err, fs.ErrPermission) {
		t.Fatalf("readDirectoryVersion(closedMusic) without FDA: err=%v, want fs.ErrPermission", err)
	}
	if _, err := loadCacheFromDisk(closedMusic); !errors.Is(err, fs.ErrPermission) {
		t.Fatalf("loadCacheFromDisk(closedMusic) without FDA served FDA=1 cache: err=%v", err)
	}
	if _, err := loadStaleCacheFromDisk(closedMusic); !errors.Is(err, fs.ErrPermission) {
		t.Fatalf("loadStaleCacheFromDisk(closedMusic) without FDA served FDA=1 cache: err=%v", err)
	}

	// 4. invalidateCacheTree on a closed path must skip os.ReadDir(path) while
	// still removing the path's own cache and overview snapshot files.
	cachePath, err := getCachePath(closedMusic)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(cachePath); err != nil {
		t.Fatalf("expected cache file before invalidation: %v", err)
	}
	invalidateCacheTree(closedMusic)
	if _, err := os.Stat(cachePath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("invalidateCacheTree(closedMusic) left cache file behind: %v", err)
	}
}

// Only the exact closed folders are left out of the User Library row. Folders
// that share their names elsewhere, such as a simulator's data/Containers,
// count, and du never receives a closed folder or one that contains it.
func TestUserLibraryOverviewWithoutAccessSkipsOnlyClosedFolders(t *testing.T) {
	for _, tc := range []struct {
		name     string
		fallback bool
	}{{"du", false}, {"argument-limit-fallback", true}} {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			t.Setenv("MOLE_HAS_FDA", "0")
			resetOverviewSnapshotForTest()
			t.Cleanup(resetOverviewSnapshotForTest)
			library := filepath.Join(home, "Library")

			const payload = 1024 * 1024
			for _, rel := range []string{
				"Developer/CoreSimulator/Devices/A/data/Containers/Data/app.bin",
				"Developer/CoreSimulator/Devices/A/data/Library/Photos/photo.bin",
				"Application Support/Example/Group Containers/state.bin",
				"Caches/Example/com.apple.Music/cache.bin",
				"top.bin",
			} {
				writeFileWithSize(t, filepath.Join(library, rel), payload)
			}
			// One file linked from two operands still counts once.
			if err := os.Link(filepath.Join(library, "top.bin"), filepath.Join(library, "Caches", "Example", "linked.bin")); err != nil {
				t.Fatal(err)
			}
			for _, rel := range []string{"Containers", "Group Containers", "Photos", "Caches/com.apple.Music", "Mobile Documents", "CloudStorage"} {
				writeFileWithSize(t, filepath.Join(library, rel, "closed.bin"), 8*payload)
			}

			log := filepath.Join(t.TempDir(), "operands")
			stub := filepath.Join(t.TempDir(), "du")
			script := "#!/bin/sh\nfor arg; do printf '%s\\n' \"$arg\" >> \"$MOLE_TEST_DU_OPERANDS\"; done\nexec /usr/bin/du \"$@\"\n"
			if err := os.WriteFile(stub, []byte(script), 0o755); err != nil {
				t.Fatal(err)
			}
			t.Setenv("MOLE_TEST_DU_OPERANDS", log)
			if tc.fallback {
				t.Setenv("MOLE_TEST_ENV_LIMIT", strings.Repeat("x", 2*1024*1024))
			}
			useDuStub(t, stub)

			size, err := measureOverviewSize(context.Background(), library)
			if !isPermissionFailure(err) {
				t.Fatalf("err = %v, want only a permission failure so the row reads as partial", err)
			}
			if size < 5*payload || size >= 6*payload {
				t.Fatalf("User Library = %d, want the five open files once (%d)", size, 5*payload)
			}
			if _, state, err := loadStoredOverviewMeasurement(library); err != nil || state != scanPartial {
				t.Fatalf("stored state = %s, err = %v, want partial", state, err)
			}

			operands, err := os.ReadFile(log)
			if tc.fallback {
				if err == nil {
					t.Fatalf("du ran with %q, want the argument limit to stop it", operands)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			closed := []string{"Containers", "Group Containers", "Photos", "Caches/com.apple.Music"}
			for operand := range strings.Lines(string(operands)) {
				operand = strings.TrimSuffix(operand, "\n")
				for _, rel := range closed {
					folder := filepath.Join(library, rel)
					if operand == folder || strings.HasPrefix(operand, folder+"/") || strings.HasPrefix(folder, operand+"/") {
						t.Errorf("du received %q, which is or contains the closed %s", operand, rel)
					}
				}
			}
		})
	}
}

// du cannot skip one exact path, so it refuses a folder that still contains a
// closed one instead of walking into it.
func TestRunDuTargetsRefusesParentsOfClosedFolders(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("MOLE_HAS_FDA", "0")
	library := filepath.Join(home, "Library")
	writeFileWithSize(t, filepath.Join(library, "Containers", "app", "closed.bin"), 1024*1024)
	logs := filepath.Join(library, "Logs")
	writeFileWithSize(t, filepath.Join(logs, "open.bin"), 64*1024)

	size, err := runDuTargets(context.Background(), library, []string{library, logs}, nil, duTimeout)
	if !errors.Is(err, fs.ErrPermission) || size < 64*1024 || size >= 1024*1024 {
		t.Fatalf("size = %d, err = %v, want only Logs and fs.ErrPermission", size, err)
	}
}

// du counts a link as the link, so a folder moved to another disk and linked
// back is neither walked nor mistaken for the parent of a closed one, and
// neither is a plain file with that name.
func TestLinksAndFilesNamedLikeClosedParentsCountAsThemselves(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	disk := t.TempDir()
	for _, name := range []string{"Music", "Library"} {
		writeFileWithSize(t, filepath.Join(disk, name, "CloudStorage", "open.bin"), 1024*1024)
		if err := os.Symlink(filepath.Join(disk, name), filepath.Join(home, name)); err != nil {
			t.Fatal(err)
		}
	}
	writeFileWithSize(t, filepath.Join(home, "Movies"), 64*1024)

	for _, access := range []string{"1", "0"} {
		t.Setenv("MOLE_HAS_FDA", access)
		if size, err := measureOverviewSize(context.Background(), home); err != nil || size < 64*1024 || size >= 1024*1024 {
			t.Errorf("access=%s: Home = %d, err = %v, want the Movies file alone and no failure", access, size, err)
		}
		if size, err := measureOverviewSize(context.Background(), filepath.Join(home, "Library")); err != nil || size != 0 {
			t.Errorf("access=%s: linked Library = %d, err = %v, want only the link", access, size, err)
		}
		if names := overviewIgnoreNamesForPath(filepath.Join(home, "Library")); names != nil {
			t.Errorf("access=%s: the target of a linked Library was listed: %q", access, names)
		}
	}
}

// Granting access changes no mtime, so what was measured without it must be
// measured again instead of standing until the cache expires.
func TestGrantingFullDiskAccessRemeasuresCachedSizes(t *testing.T) {
	home := scanHome(t)
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	library := filepath.Join(home, "Library")
	writeFileWithSize(t, filepath.Join(library, "Logs", "open.bin"), 64*1024)
	writeFileWithSize(t, filepath.Join(library, "Containers", "app", "closed.bin"), 1024*1024)

	liveScan := func() scanResult {
		t.Helper()
		m := newModel(library, false)
		start, ok := m.scanFreshCmd(library)().(liveScanStartMsg)
		if !ok {
			t.Fatal("live scan did not start")
		}
		return drainLiveScanToResultMsg(t, start).result
	}
	scan := func() scanResult {
		t.Helper()
		var files, dirs, bytes int64
		current := &atomic.Value{}
		current.Store("")
		result, err := scanPathConcurrentWithOptions(context.Background(), library, &files, &dirs, &bytes, current, false, 0)
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	save := func(result scanResult) {
		t.Helper()
		if err := saveCacheToDisk(library, result); err != nil {
			t.Fatal(err)
		}
	}

	t.Setenv("MOLE_HAS_FDA", "0")
	_, _ = measureOverviewSize(context.Background(), library)
	// A listing is written after its scan, when access may already be back.
	for name, closed := range map[string]scanResult{"live": liveScan(), "walk": scan()} {
		t.Setenv("MOLE_HAS_FDA", "1")
		save(closed)
		if _, err := loadCacheFromDisk(library); err == nil {
			t.Errorf("%s listing scanned without access passes for a full one", name)
		}
		t.Setenv("MOLE_HAS_FDA", "0")
	}
	if _, err := loadStoredOverviewSize(library); err != nil {
		t.Fatalf("overview size was not reused without access: %v", err)
	}
	if _, err := loadCacheFromDisk(library); err != nil {
		t.Fatalf("listing was not reused without access: %v", err)
	}

	t.Setenv("MOLE_HAS_FDA", "1")
	if size, err := loadStoredOverviewSize(library); err == nil {
		t.Errorf("overview still shows %d measured without access", size)
	}
	if entry, err := loadCacheFromDisk(library); err == nil {
		t.Errorf("listing still shows %d scanned without access", entry.TotalSize)
	}
	if _, err := loadStaleCacheFromDisk(library); err == nil {
		t.Error("first paint still uses the listing scanned without access")
	}

	// A complete listing taken without access is not reused either, or the
	// overview would store its size as measured with access.
	logs := filepath.Join(library, "Logs")
	if err := saveCacheToDisk(logs, scanResult{State: scanComplete, TotalSize: 64 * 1024, TotalFiles: 1, withoutAccess: true}); err != nil {
		t.Fatal(err)
	}
	if size, _, err := loadOverviewCachedMeasurement(logs); err == nil {
		t.Errorf("overview took %d from a listing scanned without access", size)
	}

	// The same size measured again with access replaces the old record.
	if err := storeOverviewSnapshot(logs, 64*1024, false, false, true); err != nil {
		t.Fatal(err)
	}
	if err := storeOverviewSize(logs, 64*1024); err != nil {
		t.Fatal(err)
	}
	if _, err := loadStoredOverviewSize(logs); err != nil {
		t.Errorf("an unchanged size measured with access is not reused: %v", err)
	}

	// A size measured with access stays usable whether or not access remains.
	if _, err := measureOverviewSize(context.Background(), library); err != nil {
		t.Fatal(err)
	}
	save(scan())
	for _, access := range []string{"1", "0"} {
		t.Setenv("MOLE_HAS_FDA", access)
		if size, err := loadStoredOverviewSize(library); err != nil || size < 1024*1024 {
			t.Errorf("access=%s: overview size = %d, err = %v, want the full size", access, size, err)
		}
		if entry, err := loadCacheFromDisk(library); err != nil || entry.TotalSize < 1024*1024 {
			t.Errorf("access=%s: listing err = %v, want the full scan", access, err)
		}
	}
}
