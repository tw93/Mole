package main

import (
	"container/heap"
	"context"
	"encoding/gob"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/cespare/xxhash/v2"
	"golang.org/x/sys/unix"
)

// cacheSchemaVersion is bumped whenever directory-size semantics change so
// stale on-disk cache entries are rejected instead of silently reused.
// v2: analyze deduplicates hardlinked files to match `du`.
// v3: ordinary Parallels VM storage is included instead of skipped by name.
// v4: incomplete scans are no longer authoritative directory measurements.
// v5: entries record their scan state, so a partial result lost only to
// permission denials can be cached and still reads as partial.
// v6: deletions invalidate ancestor totals and overview measurements.
// v7: Library overview totals count cross-directory hardlinks once again.
// v8: APFS clones that share every block count once, so v7 totals can be inflated.
// v9: mixed clone/hardlink groups deduplicate together; bounded lists use path ties.
// v10: shortened directory listings must refresh before they are browsed.
// v11: walks and du stop at mounts of another filesystem but follow btrfs
// subvolumes of the same one, so v10 totals can include an sshfs or overlay
// mount and miss @log or @pkg.
// v12: the old-Downloads overview total skips a share or FUSE mount that is
// itself a child of Downloads.
// v13: Home totals count a file hard-linked across its children once.
// v14: directory entries containing shared file identities are not reused.
// v15: filtered overview measurements and full directory totals stay separate.
// v16: folded measurements record the file count as well as the size.
// v17: full Home scans use directory results instead of size-only overview snapshots.
// v18: folded scans fall back to a filtered stat walk when du fails without a size.
// v19: Home fallback totals include siblings after a symlinked ~/.cache.
// v20: on an OSTree system a scan from above stays out of /sysroot, so v19
// totals of / counted the system twice.
// v21: a folder also bind-mounted at a second path inside the scan is counted
// once; v20 totals counted it at both.
const cacheSchemaVersion = 21

type overviewSizeSnapshot struct {
	Size          int64     `json:"size"`
	Partial       bool      `json:"partial,omitempty"`
	Filtered      bool      `json:"filtered,omitempty"`
	Updated       time.Time `json:"updated"`
	SchemaVersion int       `json:"schema_version"`
}

func (s overviewSizeSnapshot) scanState() scanState {
	if s.Partial {
		return scanPartial
	}
	return scanComplete
}

var (
	overviewSnapshotMu    sync.Mutex
	overviewSnapshotCache map[string]overviewSizeSnapshot
	overviewSnapshotFile  os.FileInfo
)

func snapshotFromModel(m model) historyEntry {
	return historyEntry{
		directory:     m.cache[m.path].directory,
		Path:          m.path,
		State:         m.scanState,
		Entries:       slices.Clone(m.entries),
		LargeFiles:    slices.Clone(m.largeFiles),
		TotalSize:     m.totalSize,
		TotalFiles:    m.totalFiles,
		Selected:      m.selected,
		EntryOffset:   m.offset,
		LargeSelected: m.largeSelected,
		LargeOffset:   m.largeOffset,
		NeedsRefresh:  m.viewNeedsRefresh || m.scanning || (m.scanState != scanComplete && m.scanTransient),
		IsOverview:    m.isOverview,
	}
}

func filterNonEmptyEntries(entries []dirEntry) []dirEntry {
	filtered := make([]dirEntry, 0, len(entries))
	for _, entry := range entries {
		if entry.Size > 0 || entry.State != scanComplete {
			filtered = append(filtered, entry)
		}
	}
	return filtered
}

func historyEntryFromScanResult(path string, result scanResult, previous historyEntry, needsRefresh bool) historyEntry {
	entry := historyEntry{
		directory:     result.directory,
		Path:          path,
		State:         result.State,
		Entries:       slices.Clone(result.Entries),
		LargeFiles:    slices.Clone(result.LargeFiles),
		TotalSize:     result.TotalSize,
		TotalFiles:    result.TotalFiles,
		Selected:      previous.Selected,
		EntryOffset:   previous.EntryOffset,
		LargeSelected: previous.LargeSelected,
		LargeOffset:   previous.LargeOffset,
		NeedsRefresh:  needsRefresh || !result.persistable(),
		IsOverview:    previous.IsOverview,
	}
	return entry
}

// Read and identify the same open file even if another process replaces
// the store between opening it and decoding the JSON.
func refreshOverviewSnapshotsLocked(storePath string) error {
	f, err := os.Open(storePath)
	if errors.Is(err, os.ErrNotExist) {
		overviewSnapshotCache = make(map[string]overviewSizeSnapshot)
		overviewSnapshotFile = nil
		return nil
	}
	if err != nil {
		return err
	}
	defer f.Close() //nolint:errcheck
	info, err := f.Stat()
	if err != nil {
		return err
	}
	if old := overviewSnapshotFile; old != nil && os.SameFile(old, info) &&
		old.Size() == info.Size() && old.ModTime().Equal(info.ModTime()) {
		return nil
	}
	data, err := io.ReadAll(f)
	if err != nil {
		return err
	}
	var snapshots map[string]overviewSizeSnapshot
	if err := json.Unmarshal(data, &snapshots); err != nil || snapshots == nil {
		// Treat bad data as a miss. Renaming by path here could move a newer file.
		snapshots = make(map[string]overviewSizeSnapshot)
	}
	// Drop what the loader would refuse anyway. Snapshots were only ever added,
	// so without this every directory ever browsed stayed in the file forever,
	// and each save re-serialized all of them.
	now := time.Now()
	for path, snapshot := range snapshots {
		if snapshot.SchemaVersion != cacheSchemaVersion || snapshot.Size <= 0 || !stampWithin(now, snapshot.Updated, overviewCacheTTL) {
			delete(snapshots, path)
		}
	}
	overviewSnapshotCache = snapshots
	overviewSnapshotFile = info
	return nil
}

// stampWithin reports whether a stored wall-clock stamp is inside its freshness
// window. A stamp from the future (the system clock was set back) has a
// negative age and reads as expired, so a stale answer is not kept until the
// clock catches up.
func stampWithin(now, stamp time.Time, window time.Duration) bool {
	age := now.Sub(stamp)
	return age >= 0 && age < window
}

func getOverviewSizeStorePath() (string, error) {
	cacheDir, err := getCacheDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(cacheDir, overviewCacheFile), nil
}

func loadStoredOverviewSize(path string) (int64, error) {
	size, _, err := loadStoredOverviewMeasurement(path)
	return size, err
}

func loadStoredOverviewMeasurement(path string) (int64, scanState, error) {
	snapshot, err := loadStoredOverviewSnapshot(path)
	return snapshot.Size, snapshot.scanState(), err
}

func loadStoredOverviewSnapshot(path string) (overviewSizeSnapshot, error) {
	if path == "" {
		return overviewSizeSnapshot{}, fmt.Errorf("empty path")
	}
	path = filepath.Clean(path)
	overviewSnapshotMu.Lock()
	defer overviewSnapshotMu.Unlock()
	storePath, err := getOverviewSizeStorePath()
	if err != nil {
		return overviewSizeSnapshot{}, err
	}
	if err := refreshOverviewSnapshotsLocked(storePath); err != nil {
		return overviewSizeSnapshot{}, err
	}
	if snapshot, ok := overviewSnapshotCache[path]; ok && snapshot.Size > 0 {
		if stampWithin(time.Now(), snapshot.Updated, overviewCacheTTL) {
			return snapshot, nil
		}
		return overviewSizeSnapshot{}, fmt.Errorf("snapshot expired")
	}
	return overviewSizeSnapshot{}, fmt.Errorf("snapshot not found")
}

func storeOverviewSize(path string, size int64) error {
	return storeOverviewMeasurement(path, size, false)
}

func storeOverviewMeasurement(path string, size int64, partial bool) error {
	return storeOverviewSnapshot(path, size, partial, false)
}

// Partial measurements are missing only folders the terminal cannot read.
// Filtered measurements intentionally omitted subtrees by overview policy.
func storeOverviewSnapshot(path string, size int64, partial, filtered bool) error {
	if path == "" || size <= 0 {
		return fmt.Errorf("invalid overview size")
	}
	path = filepath.Clean(path)
	return updateOverviewSnapshots(func() bool {
		// Re-measuring a directory usually returns the size already on record, and
		// every save re-serializes and rewrites the entire store. Skip the write
		// while the recorded value still stands; the timestamp is only refreshed
		// often enough to keep a live entry from aging out.
		if existing, ok := overviewSnapshotCache[path]; ok && existing.Size == size && existing.Partial == partial &&
			existing.Filtered == filtered &&
			stampWithin(time.Now(), existing.Updated, overviewCacheTTL/overviewRefreshDivisor) {
			return false
		}
		overviewSnapshotCache[path] = overviewSizeSnapshot{
			Size:          size,
			Partial:       partial,
			Filtered:      filtered,
			Updated:       time.Now(),
			SchemaVersion: cacheSchemaVersion,
		}
		evictOverviewSnapshotsLocked()
		return true
	})
}

// evictOverviewSnapshotsLocked keeps the store bounded by dropping the oldest
// snapshots once it outgrows the cap, in one pass down to the low-water mark so
// eviction does not run on every subsequent save.
func evictOverviewSnapshotsLocked() {
	if len(overviewSnapshotCache) <= overviewCacheMaxEntries ||
		overviewCacheKeepEntries >= len(overviewSnapshotCache) {
		return
	}
	type agedSnapshot struct {
		path    string
		updated time.Time
	}
	aged := make([]agedSnapshot, 0, len(overviewSnapshotCache))
	for path, snapshot := range overviewSnapshotCache {
		aged = append(aged, agedSnapshot{path: path, updated: snapshot.Updated})
	}
	slices.SortFunc(aged, func(a, b agedSnapshot) int { return a.updated.Compare(b.updated) })
	for _, entry := range aged[:len(aged)-overviewCacheKeepEntries] {
		delete(overviewSnapshotCache, entry.path)
	}
}

// Serialize the whole read-modify-write across processes. Lock a stable
// sibling because each successful save replaces the JSON file by rename.
func updateOverviewSnapshots(edit func() bool) error {
	storePath, err := getOverviewSizeStorePath()
	if err != nil {
		return err
	}
	lock, err := os.OpenFile(storePath+".lock", os.O_CREATE|os.O_RDWR|unix.O_NOFOLLOW, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close() //nolint:errcheck
	if err := unix.Flock(int(lock.Fd()), unix.LOCK_EX); err != nil {
		return err
	}
	// Readers can use the last complete snapshot while another process
	// holds the file lock. Only serialize local access once we can edit.
	overviewSnapshotMu.Lock()
	defer overviewSnapshotMu.Unlock()
	if err := refreshOverviewSnapshotsLocked(storePath); err != nil {
		return err
	}
	if !edit() {
		return nil
	}
	// A failed save must not leave the edited map marked current.
	overviewSnapshotFile = nil
	return persistOverviewSnapshotLocked(storePath)
}

func persistOverviewSnapshotLocked(storePath string) error {
	// No indentation: nothing reads this by eye, and the padding was a third of
	// a file rewritten on every save.
	data, err := json.Marshal(overviewSnapshotCache)
	if err != nil {
		return err
	}
	// A uniquely named temp file, so two analyzers running at once cannot land
	// in each other's half-written store.
	tmp, err := os.CreateTemp(filepath.Dir(storePath), overviewCacheFile+".*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	// Chmod through the handle, not the path: CreateTemp opens at 0600 and the
	// store has always been world-readable.
	if err := tmp.Chmod(0644); err != nil {
		tmp.Close() //nolint:errcheck
		_ = os.Remove(tmpPath)
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close() //nolint:errcheck
		_ = os.Remove(tmpPath)
		return err
	}
	// Keep the decoded map after our own save. A failed stat only costs
	// a reload the next time the store is read.
	info, _ := tmp.Stat()
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if err := os.Rename(tmpPath, storePath); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	overviewSnapshotFile = info
	return nil
}

func loadOverviewCachedMeasurement(path string) (int64, scanState, error) {
	if path == "" {
		return 0, scanComplete, fmt.Errorf("empty path")
	}
	// Old Downloads needs an age-filtered scan.
	if isOldDownloadsOverviewPath(path) {
		return 0, scanComplete, os.ErrNotExist
	}
	if snapshot, state, err := loadStoredOverviewMeasurement(path); err == nil {
		return snapshot, state, nil
	}
	// A full Home browse includes the separate User Cache overview row.
	if isHomeOverviewPath(path) {
		return 0, scanComplete, os.ErrNotExist
	}
	cacheEntry, err := loadCacheFromDisk(path)
	if err != nil {
		return 0, scanComplete, err
	}
	if cacheEntry.HasOverviewIgnoredChild {
		return 0, scanComplete, os.ErrNotExist
	}
	_ = storeOverviewMeasurement(path, cacheEntry.TotalSize, cacheEntry.State != scanComplete)
	return cacheEntry.TotalSize, cacheEntry.State, nil
}

// moleCacheRoot is the single definition of the shared cache location; both
// accessors below build on it so the layout is stated once.
func moleCacheRoot(home string) string {
	return filepath.Join(home, ".cache", "mole")
}

// getMoleCacheRoot is the shared `~/.cache/mole` directory. The shell side
// keeps its own state files there, so nothing may be swept from it wholesale.
func getMoleCacheRoot() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return moleCacheRoot(home), nil
}

// resolvedCacheDir memoizes the analyzer cache directory together with the HOME
// it was derived from, so a test that repoints HOME still gets a fresh answer.
type resolvedCacheDir struct {
	home string
	dir  string
	err  error
}

var cachedAnalyzerDir atomic.Pointer[resolvedCacheDir]

// getCacheDir is the analyzer-owned subdirectory. Keeping analyzer entries out
// of the shared root is what lets the legacy sweep and the entry caps operate
// on a directory whose every file the analyzer owns.
//
// The MkdirAll result is memoized because this sits on the scan hot path: every
// directory walked resolves a cache path at least once, so re-running the
// syscall per directory cost a measured 1.5us and 688B each, roughly 470ms and
// 200MB of garbage across a whole-disk scan, all to re-learn that a directory
// created moments ago still exists.
func getCacheDir() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	if resolved := cachedAnalyzerDir.Load(); resolved != nil && resolved.home == home {
		return resolved.dir, resolved.err
	}

	dir := filepath.Join(moleCacheRoot(home), analyzerCacheDirName)
	resolved := &resolvedCacheDir{home: home, dir: dir}
	if mkErr := os.MkdirAll(dir, 0755); mkErr != nil {
		resolved.dir, resolved.err = "", mkErr
	}
	cachedAnalyzerDir.Store(resolved)
	return resolved.dir, resolved.err
}

func getCachePath(path string) (string, error) {
	cacheDir, err := getCacheDir()
	if err != nil {
		return "", err
	}
	// Built by concatenation rather than filepath.Join: cacheDir is already
	// clean, and Join would re-Clean it on every directory scanned.
	hash := xxhash.Sum64String(path)
	var name strings.Builder
	name.Grow(len(cacheDir) + 23)
	name.WriteString(cacheDir)
	name.WriteByte(filepath.Separator)
	name.WriteString(strconv.FormatUint(hash, 16))
	name.WriteString(".cache")
	return name.String(), nil
}

// shouldPersistSubdirCache decides whether a scanned subtree earns a cache
// file. Memoizing a directory that holds a handful of files costs more than it
// saves: the entry occupies a whole 4KB block plus an inode, and reading it
// back is slower than the single readdir it replaces. Only subtrees expensive
// enough to rescan are persisted; see the budget comment in constants.go.
func shouldPersistSubdirCache(result scanResult) bool {
	return result.TotalFiles >= subdirCacheMinFiles || result.TotalSize >= subdirCacheMinSize
}

// removeCacheEntry drops a cache file that can never be useful again (its
// schema is gone, it failed to decode, its directory no longer exists, or it
// outlived the TTL). Expiring an entry only at load time used to leave the file
// on disk until a prune pass happened to reach it, which is how a store grows
// far past what any scan still reads.
//
// Deliberately not invalidateCache: that also drops the overview snapshot,
// which rewrites the whole JSON store under a lock. This runs per entry inside
// a scan, so it stays a single unlink.
func removeCacheEntry(path string) {
	if cachePath, err := getCachePath(path); err == nil {
		_ = os.Remove(cachePath)
	}
}

// cacheFileStat is the eviction record for one analyzer cache file.
type cacheFileStat struct {
	name    string
	modTime time.Time
	size    int64
}

// oldestFirstHeap is a min-heap by mod time, so the root is always the next
// entry to evict. Retaining the newest N through a bounded heap keeps prune's
// memory tied to the cap instead of to the directory it is pruning.
type oldestFirstHeap []cacheFileStat

func (h oldestFirstHeap) Len() int           { return len(h) }
func (h oldestFirstHeap) Less(i, j int) bool { return h[i].modTime.Before(h[j].modTime) }
func (h oldestFirstHeap) Swap(i, j int)      { h[i], h[j] = h[j], h[i] }
func (h *oldestFirstHeap) Push(x any)        { *h = append(*h, x.(cacheFileStat)) }
func (h *oldestFirstHeap) Pop() any {
	old := *h
	n := len(old)
	x := old[n-1]
	*h = old[0 : n-1]
	return x
}

func pruneAnalyzerCache() {
	// Best-effort throughout; errors are ignored so startup never blocks on
	// cache housekeeping.
	if root, err := getMoleCacheRoot(); err == nil {
		_ = sweepLegacyAnalyzerCache(root)
	}
	cacheDir, err := getCacheDir()
	if err != nil {
		return
	}
	_ = pruneAnalyzerCacheDir(cacheDir, time.Now())
}

// pruneAnalyzerCacheDir removes expired entries and then enforces the count and
// byte caps, evicting oldest first. The directory is streamed in batches rather
// than read whole: os.ReadDir buffers and sorts every name, which is exactly
// what an oversized store cannot afford.
func pruneAnalyzerCacheDir(cacheDir string, now time.Time) error {
	return pruneAnalyzerCacheDirWithLimits(cacheDir, now, analyzerCacheMaxEntries, analyzerCacheMaxBytes)
}

// maxEntries must stay positive: it is what bounds the retained heap, and with
// it the memory this pass needs. A non-positive maxBytes just disables the byte
// cap.
func pruneAnalyzerCacheDirWithLimits(cacheDir string, now time.Time, maxEntries int, maxBytes int64) error {
	if cacheDir == "" || analyzerCacheTTL <= 0 {
		return nil
	}

	dir, err := os.Open(cacheDir)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	defer dir.Close() //nolint:errcheck

	cutoff := now.Add(-analyzerCacheTTL)
	retained := &oldestFirstHeap{}
	var retainedBytes int64

	evictOldest := func() {
		if retained.Len() == 0 {
			return
		}
		oldest := heap.Pop(retained).(cacheFileStat)
		retainedBytes -= oldest.size
		_ = os.Remove(filepath.Join(cacheDir, oldest.name))
	}

	tempCutoff := now.Add(-staleTempFileTTL)
	for {
		entries, readErr := dir.ReadDir(cacheDirReadBatch)
		for _, entry := range entries {
			if entry.Type()&os.ModeSymlink != 0 {
				continue
			}
			// Atomic saves stage through temp files. One only outlives its
			// write by milliseconds, so anything older is debris from a killed
			// process, and nothing else in this pass would ever collect it.
			if filepath.Ext(entry.Name()) == ".tmp" {
				if info, infoErr := entry.Info(); infoErr == nil &&
					info.Mode().IsRegular() && !info.ModTime().After(tempCutoff) {
					_ = os.Remove(filepath.Join(cacheDir, entry.Name()))
				}
				continue
			}
			if filepath.Ext(entry.Name()) != ".cache" {
				continue
			}

			info, infoErr := entry.Info()
			if infoErr != nil || !info.Mode().IsRegular() {
				continue
			}
			if !info.ModTime().After(cutoff) {
				_ = os.Remove(filepath.Join(cacheDir, entry.Name()))
				continue
			}

			heap.Push(retained, cacheFileStat{
				name:    entry.Name(),
				modTime: info.ModTime(),
				size:    info.Size(),
			})
			retainedBytes += info.Size()
			if maxEntries > 0 && retained.Len() > maxEntries {
				evictOldest()
			}
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			return readErr
		}
		if len(entries) == 0 {
			break
		}
	}

	for maxBytes > 0 && retained.Len() > 0 && retainedBytes > maxBytes {
		evictOldest()
	}

	return nil
}

// sweepLegacyAnalyzerCache removes the flat `<hash>.cache` entries the analyzer
// used to write directly into `~/.cache/mole`, plus the overview snapshot that
// sat beside them. Everything else in that directory belongs to the shell side
// and is left alone.
//
// The sweep streams the directory rather than reading it whole, so a legacy
// store with millions of entries is never held in memory, and it is resumable:
// whatever a short-lived process does not reach is picked up by the next run.
// Unlinks are spread over a few workers because a single one clears roughly
// 7k files/s, which is a long tail on the largest stores seen in the
// wild (1.88M files); the small pool roughly doubles that without turning
// housekeeping into a competitor for the scan itself.
func sweepLegacyAnalyzerCache(root string) error {
	if root == "" {
		return nil
	}

	dir, err := os.Open(root)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	defer dir.Close() //nolint:errcheck

	names := make(chan string, cacheDirReadBatch)
	var workers sync.WaitGroup
	for range legacySweepWorkers {
		workers.Go(func() {
			for name := range names {
				_ = os.Remove(filepath.Join(root, name))
			}
		})
	}
	defer func() {
		close(names)
		workers.Wait()
	}()

	for {
		entries, readErr := dir.ReadDir(cacheDirReadBatch)
		for _, entry := range entries {
			if !entry.Type().IsRegular() {
				continue
			}
			if filepath.Ext(entry.Name()) != ".cache" && entry.Name() != overviewCacheFile {
				continue
			}
			names <- entry.Name()
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				return nil
			}
			return readErr
		}
		if len(entries) == 0 {
			return nil
		}
	}
}

func loadRawCacheFromDisk(path string) (*cacheEntry, error) {
	cachePath, err := getCachePath(path)
	if err != nil {
		return nil, err
	}

	file, err := os.Open(cachePath)
	if err != nil {
		return nil, err
	}
	defer file.Close() //nolint:errcheck

	var entry cacheEntry
	decoder := gob.NewDecoder(file)
	if err := decoder.Decode(&entry); err != nil {
		// A truncated or foreign payload will never decode; keeping it only
		// costs a block until some prune pass reaches it.
		_ = os.Remove(cachePath)
		return nil, err
	}

	if entry.SchemaVersion != cacheSchemaVersion {
		_ = os.Remove(cachePath)
		return nil, fmt.Errorf("cache schema mismatch: got %d, want %d", entry.SchemaVersion, cacheSchemaVersion)
	}

	return &entry, nil
}

// directoryVersion binds directory listings to a filesystem object and mtime.
type directoryIdentity struct {
	Device uint64
	Inode  uint64
}

type directoryVersion struct {
	directoryIdentity
	ModTime time.Time
}

func readDirectoryVersion(path string) (directoryVersion, error) {
	info, err := os.Stat(path)
	if err != nil {
		return directoryVersion{}, err
	}
	if !info.IsDir() {
		// The same error the listing itself reports, so a file path is named as the cause.
		return directoryVersion{}, &os.PathError{Op: "open", Path: path, Err: syscall.ENOTDIR}
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || stat.Ino == 0 {
		return directoryVersion{}, fmt.Errorf("directory identity unavailable")
	}
	return directoryVersion{directoryIdentity: directoryIdentity{Device: uint64(stat.Dev), Inode: uint64(stat.Ino)}, ModTime: info.ModTime()}, nil
}

func (v directoryVersion) sameDirectory(other directoryVersion) bool {
	return v.Inode != 0 && v.directoryIdentity == other.directoryIdentity
}

func (v directoryVersion) matches(other directoryVersion) bool {
	return v.sameDirectory(other) && v.ModTime.Equal(other.ModTime)
}

func (v directoryVersion) changed(path string) bool {
	if v.Inode == 0 {
		return false
	}
	current, err := readDirectoryVersion(path)
	return err != nil || !v.matches(current)
}

func loadDirectoryCache(path string) (*cacheEntry, directoryVersion, error) {
	entry, err := loadRawCacheFromDisk(path)
	if err != nil {
		return nil, directoryVersion{}, err
	}
	current, err := readDirectoryVersion(path)
	if err != nil {
		if os.IsNotExist(err) {
			removeCacheEntry(path)
		}
		return nil, directoryVersion{}, err
	}
	if entry.DirectoryID != current.directoryIdentity {
		return nil, directoryVersion{}, fmt.Errorf("cache expired: directory identity changed")
	}
	return entry, current, nil
}

func loadCacheFromDisk(path string) (*cacheEntry, error) {
	entry, current, err := loadDirectoryCache(path)
	if err != nil {
		return nil, err
	}

	scanAge := time.Since(entry.ScanTime)
	if scanAge < 0 || scanAge > analyzerCacheTTL {
		removeCacheEntry(path)
		return nil, fmt.Errorf("cache expired: too old")
	}

	// Entries were added, removed, or renamed here since the scan, so the
	// recorded listing and total no longer describe the directory. Every caller
	// of this loader treats its result as current, including a parent scan that
	// folds it into its own total, so a changed directory is refused however
	// recent the scan. The TUI still paints it at once through
	// loadStaleCacheFromDisk and refreshes behind it, and the rescan reuses the
	// unchanged subtrees below, so refusing costs one level, not a full scan.
	if !entry.ModTime.Equal(current.ModTime) {
		return nil, fmt.Errorf("cache expired: directory modified")
	}

	return entry, nil
}

// loadStaleCacheFromDisk loads cache without strict freshness checks.
// It is used for fast first paint before triggering a background refresh.
func loadStaleCacheFromDisk(path string) (*cacheEntry, error) {
	entry, _, err := loadDirectoryCache(path)
	if err != nil {
		return nil, err
	}

	// Only the authoritative TTL deletes: staleCacheTTL is the shorter
	// first-paint window, and an entry past it is still valid for a full scan.
	if age := time.Since(entry.ScanTime); age < 0 || age > staleCacheTTL {
		return nil, fmt.Errorf("stale cache expired")
	}

	return entry, nil
}

func saveCacheToDisk(path string, result scanResult) error {
	ctx := context.Background()
	return saveCacheToDiskWithOptions(newScanPublication(ctx, nil), path, result, false)
}

func saveCacheToDiskWithOptions(publication *scanPublication, path string, result scanResult, needsRefresh bool) error {
	if result.hasSharedFiles || !result.persistable() {
		return nil
	}
	if err := publication.ctx.Err(); err != nil {
		return err
	}
	cachePath, err := getCachePath(path)
	if err != nil {
		return err
	}

	current, err := readDirectoryVersion(path)
	if err != nil {
		return err
	}
	if result.directory.Inode != 0 && !result.directory.matches(current) {
		return fmt.Errorf("directory changed during scan")
	}

	// Recursive measurements and disk snapshots stay bounded. A shortened
	// listing is useful for first paint and subtree totals, but browsing it
	// requires a live scan to enumerate every direct child.
	entries := result.Entries
	if len(entries) > maxEntries {
		entries = entries[:maxEntries]
		needsRefresh = true
	}
	entry := cacheEntry{
		State:                   result.State,
		Entries:                 entries,
		LargeFiles:              result.LargeFiles,
		TotalSize:               result.TotalSize,
		TotalFiles:              result.TotalFiles,
		DirectoryID:             current.directoryIdentity,
		ModTime:                 current.ModTime,
		ScanTime:                time.Now(),
		NeedsRefresh:            needsRefresh,
		HasOverviewIgnoredChild: result.hasOverviewIgnoredChild,
		SchemaVersion:           cacheSchemaVersion,
	}

	// Written through a temp file so a kill mid-encode cannot leave a truncated
	// entry in place of a good one, and so two analyzers scanning the same tree
	// never interleave into one file.
	tmp, err := os.CreateTemp(filepath.Dir(cachePath), "entry-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	if err := tmp.Chmod(0644); err != nil {
		tmp.Close() //nolint:errcheck
		_ = os.Remove(tmpPath)
		return err
	}
	if err := gob.NewEncoder(tmp).Encode(entry); err != nil {
		tmp.Close() //nolint:errcheck
		_ = os.Remove(tmpPath)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	err = publication.commit(func() error {
		return os.Rename(tmpPath, cachePath)
	})
	if err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}

func removeCacheEntryForScan(publication *scanPublication, path string) error {
	return publication.commit(func() error {
		removeCacheEntry(path)
		return nil
	})
}

// peekCacheTotalFiles reads the total file count from cache, ignoring
// expiration, for initial scan progress estimates. It shares
// the directory identity check so a replaced path cannot supply an estimate.
func peekCacheTotalFiles(path string) (int64, error) {
	entry, _, err := loadDirectoryCache(path)
	if err != nil {
		return 0, err
	}
	return entry.TotalFiles, nil
}

func invalidateCache(path string) {
	removeCacheEntry(path)
	removeOverviewSnapshots(path)
}

// invalidateCacheAncestry drops the cache entry and overview snapshot of each
// removed path and of every directory above it. Deleting deep in a tree leaves
// the ancestors' mtimes untouched, so their recorded totals, which still count
// the removed bytes, would otherwise pass every freshness check until the TTL.
func invalidateCacheAncestry(paths []string) {
	seen := make(map[string]bool)
	var targets []string
	for _, path := range paths {
		if path == "" {
			continue
		}
		for dir := filepath.Clean(path); !seen[dir]; dir = filepath.Dir(dir) {
			seen[dir] = true
			targets = append(targets, dir)
		}
	}
	for _, target := range targets {
		removeCacheEntry(target)
	}
	// One snapshot save for all of them, as in invalidateCacheTree.
	removeOverviewSnapshots(targets...)
}

// invalidateCacheTree invalidates the cache for path and all its direct
// child directories so that a rescan does not reuse stale subdirectory
// sizes. See #812.
func invalidateCacheTree(path string) {
	paths := []string{path}
	if children, err := os.ReadDir(path); err == nil {
		for _, child := range children {
			if child.IsDir() {
				paths = append(paths, filepath.Join(path, child.Name()))
			}
		}
	}
	for _, target := range paths {
		removeCacheEntry(target)
	}
	// One snapshot save for the whole tree: dropping them one at a time
	// rewrote the entire overview store once per child directory.
	removeOverviewSnapshots(paths...)
}

func removeOverviewSnapshots(paths ...string) {
	if len(paths) == 0 {
		return
	}
	_ = updateOverviewSnapshots(func() bool {
		removed := false
		for _, path := range paths {
			if path == "" {
				continue
			}
			cleanPath := filepath.Clean(path)
			if _, ok := overviewSnapshotCache[cleanPath]; ok {
				delete(overviewSnapshotCache, cleanPath)
				removed = true
			}
		}
		return removed
	})
}

// Register background writers before starting them. Workers receive a separate
// immutable map, so only the model's event loop mutates its publication registry.
func (m *model) startOverviewPrefetch(ctx context.Context) {
	jobs := make(map[string]*scanPublication)
	for _, entry := range createOverviewEntries() {
		if isOldDownloadsOverviewPath(entry.Path) {
			continue
		}
		if size, err := loadStoredOverviewSize(entry.Path); err == nil && size > 0 {
			continue
		}
		jobs[entry.Path] = m.newBackgroundCacheWrite(ctx, entry.Path)
	}
	go prefetchOverviewCache(ctx, jobs)
}

func prefetchOverviewCache(ctx context.Context, jobs map[string]*scanPublication) {
	sem := make(chan struct{}, maxConcurrentOverview)
	var wg sync.WaitGroup
	for path, publication := range jobs {
		select {
		case <-ctx.Done():
			wg.Wait()
			return
		default:
		}

		wg.Go(func() {
			select {
			case sem <- struct{}{}:
				defer func() { <-sem }()
			case <-ctx.Done():
				return
			}

			_, _ = measureOverviewSizeWithPublication(publication.ctx, path, publication)
		})
	}
	wg.Wait()
}

func (m *model) newBackgroundCacheWrite(ctx context.Context, path string) *scanPublication {
	if m.cachePublications == nil {
		m.cachePublications = make(map[string]*scanPublication)
	}
	if previous := m.cachePublications[path]; previous != nil {
		previous.cancel()
	}
	ctx, cancel := context.WithCancel(ctx)
	publication := newScanPublication(ctx, cancel)
	m.cachePublications[path] = publication
	return publication
}

func (m *model) cancelBackgroundCacheWrites(removedPaths []string) {
	for path, publication := range m.cachePublications {
		if len(removedPaths) == 0 || pathTouchesRemoved(path, removedPaths) {
			publication.cancel()
			delete(m.cachePublications, path)
		}
	}
}
