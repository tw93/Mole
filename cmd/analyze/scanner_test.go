//go:build darwin

package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/charmbracelet/x/ansi"
)

func writeFileWithSize(t testing.TB, path string, size int) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", path, err)
	}
	content := make([]byte, size)
	if err := os.WriteFile(path, content, 0o644); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func TestMergeSpotlightMatchesKeepsBothSourcesWithinLimit(t *testing.T) {
	walked := fileEntry{Path: "/movie", Size: 2 << 20}
	indexed := fileEntry{Path: "/other", Size: 150 << 20}
	got := mergeSpotlightMatches([]fileEntry{walked}, []fileEntry{indexed})
	if !reflect.DeepEqual(got, []fileEntry{indexed, walked}) {
		t.Fatalf("equal-length results lost a file: %+v", got)
	}
	// The walk can return a cached size from before the file grew.
	fresh := fileEntry{Path: walked.Path, Size: 200 << 20}
	got = mergeSpotlightMatches([]fileEntry{walked}, []fileEntry{indexed, fresh})
	if !reflect.DeepEqual(got, []fileEntry{fresh, indexed}) {
		t.Fatalf("expected the current size once, ahead of the smaller file: %+v", got)
	}

	// Spotlight returns the decomposed spelling of a composed name.
	composed := fileEntry{Name: "caf\u00e9", Path: "/caf\u00e9", Size: 2 << 20}
	decomposed := fileEntry{Name: "cafe\u0301", Path: "/cafe\u0301", Size: 150 << 20}
	got = mergeSpotlightMatches([]fileEntry{composed}, []fileEntry{decomposed})
	if want := (fileEntry{Name: composed.Name, Path: composed.Path, Size: decomposed.Size}); !reflect.DeepEqual(got, []fileEntry{want}) {
		t.Fatalf("an accented name must be listed once under its walked path: %+v", got)
	}

	var full []fileEntry
	for i := range maxLargeFiles {
		full = append(full, fileEntry{Path: fmt.Sprintf("/match-%02d", i), Size: 150 << 20})
	}
	got = mergeSpotlightMatches([]fileEntry{walked}, full)
	if !reflect.DeepEqual(got, full) {
		t.Fatalf("merged results should keep the largest %d: %+v", maxLargeFiles, got)
	}
}

func TestSpotlightPreservesFilenameBytes(t *testing.T) {
	root := t.TempDir()
	if isInFoldedDir(root) {
		t.Skipf("Spotlight ignores folded directory %s", root)
	}
	prefix := filepath.Join(root, "video")
	multiline := prefix + "\ntake.mov"
	padded := prefix + " "
	writeFileWithSize(t, prefix, 16384)
	writeFileWithSize(t, multiline, 8192)
	writeFileWithSize(t, padded, 4096)

	original := spotlightQueryRunner
	t.Cleanup(func() { spotlightQueryRunner = original })
	spotlightQueryRunner = func(context.Context, string, string) ([]byte, error) {
		// The incomplete final record also names an existing file.
		return []byte(multiline + "\x00" + padded + "\x00" + prefix), nil
	}
	got, err := findLargeFilesWithSpotlight(t.Context(), root, 1, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0].Path != multiline || got[1].Path != padded {
		t.Fatalf("got %+v, want %q and %q", got, multiline, padded)
	}
}

func TestSpotlightSkipsHardlinksAlreadyCountedByWalk(t *testing.T) {
	root := t.TempDir()
	if isInFoldedDir(root) {
		t.Skipf("Spotlight ignores folded directory %s", root)
	}
	file, link := filepath.Join(root, "file"), filepath.Join(root, "link")
	other := filepath.Join(root, "other")
	writeFileWithSize(t, file, 4096)
	writeFileWithSize(t, other, 4096)
	if err := os.Link(file, link); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(file)
	if err != nil {
		t.Fatal(err)
	}
	var seen sync.Map
	countableFileSize(file, info, &seen)
	original := spotlightQueryRunner
	t.Cleanup(func() { spotlightQueryRunner = original })
	spotlightQueryRunner = func(context.Context, string, string) ([]byte, error) {
		return []byte(link + "\x00" + other + "\x00"), nil
	}
	got, err := findLargeFilesWithSpotlight(context.Background(), root, 1, &seen)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].Path != other {
		t.Fatalf("got %+v, want only %s", got, other)
	}
}

func BenchmarkScanFullDirectoryListing(b *testing.B) {
	root := b.TempDir()
	const fileCount = 10000
	for i := range fileCount {
		writeFileWithSize(b, filepath.Join(root, fmt.Sprintf("entry-%05d.txt", i)), 1)
	}

	b.ReportAllocs()
	for b.Loop() {
		var files, dirs, bytes int64
		// Measure the filesystem listing without a Spotlight subprocess.
		result, err := scanPathConcurrentWithOptions(b.Context(), root, &files, &dirs, &bytes, nil, false, 0)
		if err != nil {
			b.Fatal(err)
		}
		if len(result.Entries) != fileCount {
			b.Fatalf("got %d entries, want %d", len(result.Entries), fileCount)
		}
	}
}

func TestGetDirectoryLogicalSizeWithExclude(t *testing.T) {
	base := t.TempDir()
	homeFile := filepath.Join(base, "fileA")
	libFile := filepath.Join(base, "Library", "fileB")
	projectLibFile := filepath.Join(base, "Projects", "Library", "fileC")

	writeFileWithSize(t, homeFile, 100)
	writeFileWithSize(t, libFile, 200)
	writeFileWithSize(t, projectLibFile, 300)

	total, err := getDirectoryLogicalSizeWithExclude(context.Background(), base, "", nil)
	if err != nil {
		t.Fatalf("getDirectoryLogicalSizeWithExclude (no exclude) error: %v", err)
	}
	if total != 600 {
		t.Fatalf("expected total 600 bytes, got %d", total)
	}

	excluding, err := getDirectoryLogicalSizeWithExclude(context.Background(), base, filepath.Join(base, "Library"), nil)
	if err != nil {
		t.Fatalf("getDirectoryLogicalSizeWithExclude (exclude Library) error: %v", err)
	}
	if excluding != 400 {
		t.Fatalf("expected 400 bytes when excluding top-level Library, got %d", excluding)
	}
}

func TestGetDirectorySizeFromDuSkippingImmediateChildDoesNotMeasureExcludedPath(t *testing.T) {
	base := t.TempDir()
	excluded := filepath.Join(base, "Library")
	included := filepath.Join(base, "Documents")
	if err := os.MkdirAll(excluded, 0o755); err != nil {
		t.Fatalf("mkdir excluded: %v", err)
	}
	if err := os.MkdirAll(included, 0o755); err != nil {
		t.Fatalf("mkdir included: %v", err)
	}

	var measured []string
	size, err := getDirectorySizeFromDuSkippingImmediateChild(context.Background(), base, excluded, func(paths ...string) (int64, error) {
		measured = append(measured, paths...)
		return 100, nil
	})
	if err != nil {
		t.Fatalf("getDirectorySizeFromDuSkippingImmediateChild: %v", err)
	}
	if size < 100 {
		t.Fatalf("expected included directory size in total, got %d", size)
	}
	if len(measured) != 1 || measured[0] != included {
		t.Fatalf("expected to measure only %s, measured %#v", included, measured)
	}
}

func TestGetDirectorySizeFromDuMeasuresUserLibraryInOneTraversal(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("MOLE_HAS_FDA", "1")
	library := filepath.Join(home, "Library")
	writeFileWithSize(t, filepath.Join(library, "Application Support", "state.dat"), 4096)
	writeFileWithSize(t, filepath.Join(library, "Caches", "cache.dat"), 8192)
	writeFileWithSize(t, filepath.Join(library, "Containers", "app", "Mobile Documents", "nested.dat"), 4*1024*1024)
	writeFileWithSize(t, filepath.Join(library, "Mobile Documents", "cloud.dat"), 4*1024*1024)
	writeFileWithSize(t, filepath.Join(library, "top.plist"), 100)

	binDir := t.TempDir()
	operandLog := filepath.Join(binDir, "du-operands")
	stub := "#!/bin/sh\n" +
		"for operand; do :; done\n" +
		"printf '%s\\n' \"$operand\" >> \"$MOLE_TEST_DU_OPERANDS\"\n" +
		"exec /usr/bin/du \"$@\"\n"
	if err := os.WriteFile(filepath.Join(binDir, "du"), []byte(stub), 0o755); err != nil {
		t.Fatalf("write du stub: %v", err)
	}
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	useDuStub(t, filepath.Join(binDir, "du"))
	t.Setenv("MOLE_TEST_DU_OPERANDS", operandLog)

	size, err := getDirectorySizeFromDuWithExcludeAndIgnores(context.Background(), library, "", overviewIgnoreNamesForPath(library), duTimeout)
	if err != nil {
		t.Fatalf("getDirectorySizeFromDuWithExcludeAndIgnores: %v", err)
	}
	if size < 4096+8192 {
		t.Fatalf("expected sibling sizes to be summed, got %d", size)
	}
	if size >= 1024*1024 {
		t.Fatalf("expected both Mobile Documents trees to be ignored, got %d", size)
	}

	data, err := os.ReadFile(operandLog)
	if err != nil {
		t.Fatalf("read du operands: %v", err)
	}
	got := strings.Split(strings.TrimSpace(string(data)), "\n")
	if len(got) != 1 || got[0] != library {
		t.Fatalf("expected one Library traversal for shared hardlink accounting, got %q", got)
	}
}

func TestOverviewDuDoesNotWaitForOtherMeasurements(t *testing.T) {
	stuckBase := t.TempDir()
	if err := os.MkdirAll(filepath.Join(stuckBase, "child"), 0o755); err != nil {
		t.Fatalf("mkdir child: %v", err)
	}
	freshBase := t.TempDir()
	if err := os.MkdirAll(filepath.Join(freshBase, "child"), 0o755); err != nil {
		t.Fatalf("mkdir child: %v", err)
	}

	// A cancelled Home refresh may still be winding down its du process.
	release := make(chan struct{})
	stuckDone := make(chan struct{})
	started := make(chan struct{})
	go func() {
		defer close(stuckDone)
		_, _ = getDirectorySizeFromDuSkippingImmediateChild(context.Background(), stuckBase, filepath.Join(stuckBase, "Library"), func(...string) (int64, error) {
			close(started)
			<-release
			return 100, nil
		})
	}()
	defer func() {
		close(release)
		<-stuckDone
	}()

	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("first measurement did not start")
	}

	// A new measurement must not queue behind the stuck one.
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	var calls atomic.Int64
	_, err := getDirectorySizeFromDuSkippingImmediateChild(ctx, freshBase, filepath.Join(freshBase, "Library"), func(...string) (int64, error) {
		calls.Add(1)
		return 100, nil
	})
	if err != nil || calls.Load() != 1 {
		t.Fatalf("a stuck measurement held this one's permits: du calls=%d err=%v", calls.Load(), err)
	}
}

func TestGetDirectorySizeFromDuWithIgnoresSkipsCloudPlaceholderTree(t *testing.T) {
	base := t.TempDir()
	writeFileWithSize(t, filepath.Join(base, "Application Support", "state.dat"), 4096)
	writeFileWithSize(t, filepath.Join(base, "Mobile Documents", "cloud.dat"), 1024*1024)

	withoutIgnore, err := getDirectorySizeFromDuWithExcludeAndIgnores(context.Background(), base, "", nil, duTimeout)
	if err != nil {
		t.Fatalf("getDirectorySizeFromDuWithExcludeAndIgnores without ignore: %v", err)
	}
	withIgnore, err := getDirectorySizeFromDuWithExcludeAndIgnores(context.Background(), base, "", []string{"Mobile Documents"}, duTimeout)
	if err != nil {
		t.Fatalf("getDirectorySizeFromDuWithExcludeAndIgnores with ignore: %v", err)
	}
	if withIgnore >= withoutIgnore {
		t.Fatalf("expected ignored Mobile Documents to reduce size, got ignored=%d without=%d", withIgnore, withoutIgnore)
	}
	if withIgnore <= 0 {
		t.Fatalf("expected non-zero size for included files, got %d", withIgnore)
	}
}

func TestDuIgnoresUseSystemDuWhenGNUDuIsFirstInPath(t *testing.T) {
	base := t.TempDir()
	writeFileWithSize(t, filepath.Join(base, "Application Support", "state.dat"), 4096)
	writeFileWithSize(t, filepath.Join(base, "Mobile Documents", "cloud.dat"), 1024*1024)

	// GNU coreutils du has no -I, so a gnubin PATH broke every ignore-aware
	// size, including the User Library overview row.
	stubDir := t.TempDir()
	stub := "#!/bin/sh\nfor arg; do [ \"$arg\" = -I ] && { echo \"du: invalid option -- 'I'\" >&2; exit 1; }; done\nexec /usr/bin/du \"$@\"\n"
	if err := os.WriteFile(filepath.Join(stubDir, "du"), []byte(stub), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", stubDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	size, err := getDirectorySizeFromDuWithExcludeAndIgnores(context.Background(), base, "", []string{"Mobile Documents"}, duTimeout)
	if err != nil {
		t.Fatalf("ignore-aware size failed with a GNU du in PATH: %v", err)
	}
	if size <= 0 || size >= 1024*1024 {
		t.Fatalf("expected the ignored tree to be skipped, got %d", size)
	}
}

func TestValidateDuIgnoreNameRejectsPathPatterns(t *testing.T) {
	for _, name := range []string{"", "../Library", "Library/Developer", "bad\x00name"} {
		if err := validateDuIgnoreName(name); err == nil {
			t.Fatalf("expected %q to be rejected", name)
		}
	}
	if err := validateDuIgnoreName("Mobile Documents"); err != nil {
		t.Fatalf("expected basename ignore to be accepted: %v", err)
	}
}

func BenchmarkGetDirectorySizeFromDuWithExcludeHomeLibrary(b *testing.B) {
	base := b.TempDir()
	libraryDir := filepath.Join(base, "Library")
	for dirIdx := range 250 {
		for fileIdx := range 20 {
			writeFileWithSize(
				b,
				filepath.Join(libraryDir, "bulk", fmt.Sprintf("dir-%03d", dirIdx), "bucket", fmt.Sprintf("file-%03d.dat", fileIdx)),
				16,
			)
		}
	}
	writeFileWithSize(b, filepath.Join(base, "Documents", "keep.dat"), 4096)

	excludePath := filepath.Join(base, "Library")
	b.ReportAllocs()
	b.ResetTimer()

	for b.Loop() {
		size, err := getDirectorySizeFromDuWithExcludeAndIgnores(context.Background(), base, excludePath, nil, duTimeout)
		if err != nil {
			b.Fatalf("getDirectorySizeFromDuWithExcludeAndIgnores: %v", err)
		}
		if size <= 0 {
			b.Fatalf("expected non-zero size, got %d", size)
		}
	}
}

// A readable root must not turn an unreadable descendant into a measured zero.
func TestScanUnreadableDescendantPreservesCoverageAndGoodCache(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}
	home := t.TempDir()
	t.Setenv("HOME", home)
	root := filepath.Join(home, "root")
	child := filepath.Join(root, "child")
	locked := filepath.Join(child, "locked")
	writeFileWithSize(t, filepath.Join(child, "readable"), 4096)
	writeFileWithSize(t, filepath.Join(locked, "hidden"), 1<<20)
	scan := func(scanRoot string) scanResult {
		t.Helper()
		var files, dirs, bytes int64
		current := &atomic.Value{}
		current.Store("")
		result, err := scanPathConcurrentWithLimiter(context.Background(), scanRoot, &files, &dirs, &bytes, current, false, 0, nil, scanCacheBypass, newScanPublication(context.Background(), nil))
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	good := scan(root)
	if good.State != scanComplete {
		t.Fatalf("initial scan state = %s", good.State)
	}
	if err := saveCacheToDisk(root, good); err != nil {
		t.Fatal(err)
	}
	if err := saveCacheToDisk(child, scan(child)); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(locked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })
	partial := scan(root)
	if partial.State != scanPartial || partial.TotalSize != 4096 || partial.TotalFiles != 1 {
		t.Fatalf("partial result lost coverage or readable bytes: %+v", partial)
	}
	if len(partial.Entries) != 1 || partial.Entries[0].State != scanPartial {
		t.Fatalf("child coverage not propagated: %+v", partial.Entries)
	}
	if partial.transientFailure {
		t.Fatal("a chmod 000 denial was classified as transient")
	}
	transient := partial
	transient.transientFailure = true
	if err := saveCacheToDisk(root, transient); err != nil {
		t.Fatal(err)
	}
	cached, err := loadCacheFromDisk(root)
	if err != nil || cached.TotalSize != good.TotalSize {
		t.Fatalf("transient partial scan replaced good cache: %+v, %v", cached, err)
	}
	// A denial-only partial is the current answer and replaces stale caches.
	if childCache, err := loadCacheFromDisk(child); err == nil && childCache.State == scanComplete {
		t.Fatalf("stale complete child cache survived a denial-only rescan: %+v", childCache)
	}
	if err := saveCacheToDisk(root, partial); err != nil {
		t.Fatal(err)
	}
	cached, err = loadCacheFromDisk(root)
	if err != nil || cached.State != scanPartial || cached.TotalSize != partial.TotalSize {
		t.Fatalf("denial-only partial was not cached as partial: %+v, %v", cached, err)
	}
	if err := os.Chmod(locked, 0o755); err != nil {
		t.Fatal(err)
	}
	recovered := scan(root)
	if recovered.State != scanComplete || recovered.TotalSize != good.TotalSize {
		t.Fatalf("recovery: %+v", recovered)
	}
}

func TestFoldedDirectoryRetainsPartialOutputAndUsesNativeWalker(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	root := filepath.Join(home, "root")
	folded := filepath.Join(root, "node_modules")
	readable := filepath.Join(folded, "pkg", "file.bin")
	locked := filepath.Join(folded, "locked")
	writeFileWithSize(t, readable, 16*1024)
	writeFileWithSize(t, filepath.Join(locked, "hidden.bin"), 8*1024)

	// Confirm the overview du still preserves partial output.
	stubDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(stubDir, "du"), []byte("#!/bin/sh\nprintf '8\\tpartial\\n'\nexit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", stubDir)
	useDuStub(t, filepath.Join(stubDir, "du"))
	size, err := getDirectorySizeFromDuWithExcludeAndIgnores(context.Background(), folded, "", nil, overviewDuTimeout)
	if size != 8192 || err == nil {
		t.Fatalf("du lost partial bytes or failure: %d, %v", size, err)
	}

	// Folded directories must bypass du completely and still retain partial bytes
	// when a nested directory is unreadable.
	if err := os.WriteFile(filepath.Join(stubDir, "du"), []byte("#!/bin/sh\necho 'unexpected du call' >&2\nexit 99\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(locked, 0o000); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })
	if _, err := os.ReadDir(locked); err == nil {
		t.Skip("root can read chmod 000 directories")
	}

	info, err := os.Lstat(readable)
	if err != nil {
		t.Fatal(err)
	}
	wantBytes := getActualFileSize(readable, info)

	var files, dirs, bytes int64
	current := &atomic.Value{}
	current.Store("")
	result, err := scanPathConcurrentWithOptions(context.Background(), root, &files, &dirs, &bytes, current, false, 0)
	if err != nil {
		t.Fatal(err)
	}
	if result.State != scanPartial || result.TotalSize != wantBytes || len(result.Entries) != 1 || result.Entries[0].State != scanPartial {
		t.Fatalf("folded native walk lost partial bytes or state: got %+v, want size %d partial", result, wantBytes)
	}
}

func TestFoldedDirectoryDeduplicatesHardlinksAndAPFSClones(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	root := filepath.Join(home, "root")
	folded := filepath.Join(root, "node_modules")
	plain := filepath.Join(root, "plain")

	// Point du at a failing stub to prove folded directories stay in-process.
	stubDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(stubDir, "du"), []byte("#!/bin/sh\nexit 99\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	useDuStub(t, filepath.Join(stubDir, "du"))

	src := filepath.Join(plain, "shared.bin")
	writeFileWithSize(t, src, 64*1024)
	if err := os.MkdirAll(folded, 0o755); err != nil {
		t.Fatal(err)
	}
	linkInFolded := filepath.Join(folded, "shared-hardlink.bin")
	if err := os.Link(src, linkInFolded); err != nil {
		t.Fatal(err)
	}
	foldedOnly := filepath.Join(folded, "internal.bin")
	writeFileWithSize(t, foldedOnly, 32*1024)
	if err := os.Link(foldedOnly, filepath.Join(folded, "internal-copy.bin")); err != nil {
		t.Fatal(err)
	}

	srcInfo, err := os.Lstat(src)
	if err != nil {
		t.Fatal(err)
	}
	foldedInfo, err := os.Lstat(foldedOnly)
	if err != nil {
		t.Fatal(err)
	}
	wantTotal := getActualFileSize(src, srcInfo) + getActualFileSize(foldedOnly, foldedInfo)

	// Also verify APFS clone dedup inside folded directories when cp -c is supported.
	cloneSrc := filepath.Join(folded, "clone-a.bin")
	cloneDst := filepath.Join(folded, "clone-b.bin")
	writeFileWithSize(t, cloneSrc, 64*1024)
	if out, cloneErr := exec.Command("/bin/cp", "-c", cloneSrc, cloneDst).CombinedOutput(); cloneErr == nil {
		cloneInfo, err := os.Lstat(cloneSrc)
		if err != nil {
			t.Fatal(err)
		}
		wantTotal += getActualFileSize(cloneSrc, cloneInfo)
	} else {
		_ = out
		_ = os.Remove(cloneSrc)
	}

	var files, dirs, bytes int64
	current := &atomic.Value{}
	current.Store("")
	result, err := scanPathConcurrentWithOptions(context.Background(), root, &files, &dirs, &bytes, current, false, 0)
	if err != nil {
		t.Fatal(err)
	}
	if result.State != scanComplete {
		t.Fatalf("expected complete scan, got %+v", result)
	}
	if result.TotalSize != wantTotal {
		t.Fatalf("folded native walk double-counted hardlinks or clones: got %d, want %d", result.TotalSize, wantTotal)
	}
	if !result.hasSharedFiles {
		t.Fatal("expected hasSharedFiles to be true for hardlinked/cloned folded directory")
	}
}

func TestFoldedDirectoryAvoidsPerFilePathAllocations(t *testing.T) {
	root := t.TempDir()
	const files = 128
	for i := range files {
		writeFileWithSize(t, filepath.Join(root, fmt.Sprintf("file%d.js", i)), 64)
	}
	entries, err := readScanDir(root)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if !entry.bulkOK {
			t.Skip("filesystem needs per-file metadata lookups")
		}
	}

	// Discount the cost of reading the names themselves. A flat walk needs
	// some fixed bookkeeping but should not build an extra path per file.
	read := testing.AllocsPerRun(5, func() {
		if _, err := readScanDir(root); err != nil {
			t.Fatal(err)
		}
	})
	walk := testing.AllocsPerRun(5, func() {
		got, err := calculateDirSizeFastResultWithLimiter(t.Context(), root, nil, nil, nil, nil, nil)
		if err != nil || got.files != files || got.size != files*64 {
			t.Fatalf("got %+v, %v, want %d files and %d bytes", got, err, files, files*64)
		}
	})
	if walk-read >= files {
		t.Fatalf("folded scan added %.0f allocations for %d files", walk-read, files)
	}
}

func TestFoldedDirectoryKeepsPathForMetadataFallback(t *testing.T) {
	root := t.TempDir()
	link := filepath.Join(root, "link")
	if err := os.Symlink("missing", link); err != nil {
		t.Fatal(err)
	}
	info, err := os.Lstat(link)
	if err != nil {
		t.Fatal(err)
	}
	// The bulk reader leaves symlink sizes to Lstat, even for broken links.
	got, err := calculateDirSizeFastResultWithLimiter(t.Context(), root, newScanLimiter(1), nil, nil, nil, nil)
	if err != nil || got.files != 0 || got.size != getActualFileSize(link, info) {
		t.Fatalf("folded scan of broken link: %+v, %v", got, err)
	}
}

func BenchmarkFoldedDirNativeWalker(b *testing.B) {
	root := b.TempDir()
	for i := range 12 {
		dir := filepath.Join(root, fmt.Sprintf("p%d", i), "node_modules")
		for j := range 10 {
			sub := filepath.Join(dir, fmt.Sprintf("pkg%d", j))
			if err := os.MkdirAll(sub, 0o755); err != nil {
				b.Fatal(err)
			}
			for k := range 40 {
				if err := os.WriteFile(filepath.Join(sub, fmt.Sprintf("f%d.js", k)), []byte("export default 1;\n"), 0o644); err != nil {
					b.Fatal(err)
				}
			}
		}
	}

	for b.Loop() {
		var files, dirs, bytes int64
		current := &atomic.Value{}
		current.Store("")
		limiter := newScanLimiter(12)
		for i := range 12 {
			dir := filepath.Join(root, fmt.Sprintf("p%d", i), "node_modules")
			if _, err := measureFoldedDirWithLimiter(context.Background(), dir, limiter, &files, &dirs, &bytes, current); err != nil {
				b.Fatal(err)
			}
		}
	}
}

func TestDuFailureKeepsDiagnosticAndPartialBytes(t *testing.T) {
	for _, tc := range []struct {
		name       string
		stdout     string
		diagnostic string
		wantSize   int64
		permission bool
	}{
		{"partial", "8", "Resource deadlock avoided", 8192, false},
		{"unavailable", "", "Resource deadlock avoided", 0, false},
		{"permission", "8", "Permission denied", 8192, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := filepath.Join(t.TempDir(), "path: with spaces")
			if err := os.Mkdir(root, 0o755); err != nil {
				t.Fatal(err)
			}
			stubDir := t.TempDir()
			script := "#!/bin/sh\nfor target do :; done\n"
			if tc.stdout != "" {
				script += "printf '" + tc.stdout + "\\t%s\\n' \"$target\"\n"
			}
			script += "printf 'du: %s: " + tc.diagnostic + "\\n' \"$target\" >&2\nexit 1\n"
			if err := os.WriteFile(filepath.Join(stubDir, "du"), []byte(script), 0o755); err != nil {
				t.Fatal(err)
			}
			t.Setenv("PATH", stubDir)
			useDuStub(t, filepath.Join(stubDir, "du"))
			size, err := getDirectorySizeFromDuWithExcludeAndIgnores(context.Background(), root, "", nil, overviewDuTimeout)
			if size != tc.wantSize || err == nil || !strings.Contains(err.Error(), tc.diagnostic) {
				t.Fatalf("du lost subtotal or diagnostic: size=%d err=%v", size, err)
			}
			if isPermissionFailure(err) != tc.permission {
				t.Fatalf("du changed permission classification: %v", err)
			}
			var exitErr *exec.ExitError
			if !errors.As(err, &exitErr) || exitErr.ExitCode() != 1 {
				t.Fatalf("du lost its process failure: %v", err)
			}
			pending := filepath.Join(root, "pending")
			m := model{
				path: "/", isOverview: true, width: 80, height: 24,
				entries: []dirEntry{
					{Name: "Xcode Simulators", Path: root, IsDir: true, Size: -1},
					{Name: "Pending", Path: pending, IsDir: true, Size: -1},
				},
				overviewScanningSet: map[string]*scanPublication{pending: {}},
			}
			updated, _ := m.Update(overviewSizeMsg{Path: root, Size: size, Err: err})
			m = updated.(model)
			wantReason := tc.diagnostic
			if tc.permission {
				wantReason = "access denied"
			}
			for _, width := range []int{60, 80, 120} {
				m.width = width
				view := m.View().Content
				foundReason := false
				for line := range strings.SplitSeq(view, "\n") {
					if strings.Contains(line, wantReason) {
						foundReason = true
						if ansi.StringWidth(line) > width {
							t.Fatalf("diagnostic overflows %d columns: %q", width, line)
						}
					}
				}
				if !foundReason || strings.Contains(view, root) {
					t.Fatalf("diagnostic was lost or path repeated at width %d: %s", width, view)
				}
			}
		})
	}
}

func TestOverviewMeasurementStoresDenialOnlyPartial(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}
	home := t.TempDir()
	t.Setenv("HOME", home)
	root := filepath.Join(home, "root")
	locked := filepath.Join(root, "locked")
	writeFileWithSize(t, filepath.Join(root, "readable"), 4096)
	writeFileWithSize(t, filepath.Join(locked, "hidden"), 1<<20)
	good, err := measureOverviewSize(context.Background(), root)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(locked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })
	partial, err := measureOverviewSize(context.Background(), root)
	if err == nil || partial < 4096 || partial >= good {
		t.Fatalf("overview must retain partial bytes and error: good=%d partial=%d err=%v", good, partial, err)
	}
	cached, state, err := loadStoredOverviewMeasurement(root)
	if err != nil || cached != partial || state != scanPartial {
		t.Fatalf("denial-only measurement was not stored as partial: %d, %s, %v", cached, state, err)
	}
	logical, err := getDirectoryLogicalSizeWithExclude(context.Background(), root, "", nil)
	if err == nil || logical != 4096 {
		t.Fatalf("fallback erased failure: %d, %v", logical, err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, err = measureOverviewSize(ctx, root)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("cancellation lost: %v", err)
	}
}

func TestUserLibraryOverviewDeduplicatesHardlinks(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	library := filepath.Join(home, "Library")
	original := filepath.Join(library, "Application Support", "payload")
	writeFileWithSize(t, original, 1024*1024)
	for _, link := range []string{filepath.Join(library, "Caches", "payload"), filepath.Join(library, "top-link")} {
		if err := os.MkdirAll(filepath.Dir(link), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.Link(original, link); err != nil {
			t.Fatal(err)
		}
	}
	out, err := exec.Command("/usr/bin/du", "-skPx", library).Output()
	if err != nil {
		t.Fatal(err)
	}
	kb, err := strconv.ParseInt(strings.Fields(string(out))[0], 10, 64)
	if err != nil {
		t.Fatal(err)
	}
	got, err := getDirectorySizeFromDuWithExcludeAndIgnores(context.Background(), library, "", nil, duTimeout)
	if err != nil {
		t.Fatal(err)
	}
	if got != kb*1024 {
		t.Fatalf("Library size = %d, single du = %d; hardlinks must count once", got, kb*1024)
	}
}

func TestHomeOverviewDeduplicatesHardlinks(t *testing.T) {
	for _, tc := range []struct {
		name     string
		link     string
		fallback bool
	}{
		{"same-child", "Documents/linked.bin", false},
		{"sibling-directories", "Projects/linked.bin", false},
		{"root-and-directory", "linked.bin", false},
		{"newlines-in-name", "Projects/linked\n999999\ttotal\n", false},
		{"argument-limit-fallback", "Projects/linked.bin", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			original := filepath.Join(home, "Documents", "original.bin")
			writeFileWithSize(t, original, 1<<20)
			// Only the immediate Library is excluded. A nested one remains
			// part of Home, so a basename-wide -I Library is not a fix.
			library := filepath.Join(home, "Library")
			writeFileWithSize(t, filepath.Join(library, "excluded.bin"), 2<<20)
			writeFileWithSize(t, filepath.Join(home, "Projects", "Library", "included.bin"), 128<<10)
			link := filepath.Join(home, tc.link)
			if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.Link(original, link); err != nil {
				t.Fatal(err)
			}
			// The excluded fixture contains only an independent file, so
			// subtracting its size from one whole-Home walk is a reference
			// that preserves cross-child links and the nested Library.
			duSize := func(path string) int64 {
				t.Helper()
				out, err := exec.Command("/usr/bin/du", "-skPx", path).Output()
				if err != nil {
					t.Fatal(err)
				}
				kb, err := strconv.ParseInt(strings.Fields(string(out))[0], 10, 64)
				if err != nil {
					t.Fatal(err)
				}
				return kb * 1024
			}
			want := duSize(home) - duSize(library)
			if tc.fallback {
				// Exceed Darwin's exec argument/environment limit without
				// creating thousands of directories. No du process can start.
				t.Setenv("MOLE_TEST_OVERSIZED_ENV", strings.Repeat("x", 1<<20))
			}
			got, err := measureOverviewSize(context.Background(), home)
			if err != nil {
				t.Fatal(err)
			}
			if got != want {
				t.Fatalf("Home size = %d, single walk minus excluded Library = %d; hardlinks must count once", got, want)
			}
		})
	}
}

func TestHomeOverviewPreservesPartialDuTotal(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires an unprivileged user")
	}
	home := t.TempDir()
	t.Setenv("HOME", home)
	writeFileWithSize(t, filepath.Join(home, "Documents", "readable"), 4096)
	locked := filepath.Join(home, "locked")
	writeFileWithSize(t, filepath.Join(locked, "unreadable"), 1<<20)
	writeFileWithSize(t, filepath.Join(home, "Library", "excluded"), 2<<20)
	if err := os.Chmod(locked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })
	size, err := measureOverviewSize(context.Background(), home)
	if !isPermissionFailure(err) || size < 4096 || size >= 1<<20 {
		t.Fatalf("Home lost its readable subtotal or denial: size=%d err=%v", size, err)
	}
	cached, state, err := loadStoredOverviewMeasurement(home)
	if err != nil || cached != size || state != scanPartial {
		t.Fatalf("Home subtotal was not stored as partial: size=%d state=%s err=%v", cached, state, err)
	}
}

func TestHomeOverviewDoesNotFollowTopLevelSymlinks(t *testing.T) {
	for _, dangling := range []bool{false, true} {
		t.Run(fmt.Sprintf("dangling=%t", dangling), func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			writeFileWithSize(t, filepath.Join(home, "Library", "excluded"), 2<<20)
			target := filepath.Join(t.TempDir(), "outside")
			if !dangling {
				writeFileWithSize(t, target, 1<<20)
			}
			link := filepath.Join(home, "link")
			if err := os.Symlink(target, link); err != nil {
				t.Fatal(err)
			}
			info, err := os.Lstat(link)
			if err != nil {
				t.Fatal(err)
			}
			got, err := measureOverviewSize(context.Background(), home)
			if err != nil || got != getActualFileSize(link, info) {
				t.Fatalf("Home followed a symlink: size=%d err=%v", got, err)
			}
		})
	}
}

func TestOverviewSkipsCloudOnlyFolderRoots(t *testing.T) {
	library := t.TempDir()
	for _, name := range []string{"Mobile Documents", "CloudStorage", "Caches"} {
		if err := os.MkdirAll(filepath.Join(library, name), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	got := overviewIgnoreNamesForPath(library)
	sort.Strings(got)
	if want := []string{"CloudStorage", "Mobile Documents"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("overviewIgnoreNamesForPath = %v, want %v", got, want)
	}
}
