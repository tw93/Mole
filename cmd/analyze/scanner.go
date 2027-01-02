//go:build darwin

package main

import (
	"bytes"
	"container/heap"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode"

	"golang.org/x/text/unicode/norm"
)

var spotlightQueryRunner = func(ctx context.Context, root, query string) ([]byte, error) {
	return exec.CommandContext(ctx, "/usr/bin/mdfind", "-0", "-onlyin", root, query).Output()
}

// scanFailures retains only the first failure, even for a large unreadable tree,
// plus the first transient one so a timeout is never masked by an earlier
// permission denial. Workers may record concurrently; callers read err() after
// joining those workers.
type scanFailures struct {
	once           sync.Once
	first          error
	transientOnce  sync.Once
	firstTransient error
}

// duBinary is the system du. The size probe passes BSD-only -I ignore patterns
// and parses BSD's "du: <path>: ..." errors, and a GNU coreutils du earlier in
// PATH rejects -I outright. A var only so tests can point it at a stub.
var duBinary = "/usr/bin/du"

var (
	// duTimeout bounds an overview row in --json, which prints nothing until
	// every row lands and whose callers often have shorter tool timeouts of
	// their own. Folder listings no longer run du: folded directories use the
	// native walker (measureFoldedDirWithLimiter).
	duTimeout = 30 * time.Second
	// overviewDuTimeout bounds an overview row. It has no fallback after its
	// deadline and shows a spinner meanwhile, so a normal walk of a large
	// ~/Library must finish rather than read as unknown (#1956).
	overviewDuTimeout = 5 * time.Minute

	// activeDu counts running du children so quitting can wait for their kill.
	activeDu atomic.Int64
)

func (f *scanFailures) record(err error) {
	if err != nil {
		f.once.Do(func() { f.first = err })
		if isTransientFailure(err) {
			f.transientOnce.Do(func() { f.firstTransient = err })
		}
	}
}

func (f *scanFailures) err() error {
	if f.firstTransient != nil {
		return f.firstTransient
	}
	return f.first
}

// scanPublication gives cancellation a linearizable boundary with externally
// visible scan side effects. A publication either completes before cancel
// returns, or observes the canceled scan and is rejected.
type scanPublication struct {
	ctx           context.Context
	cancelContext context.CancelFunc

	mu        sync.Mutex
	canceling atomic.Bool
	canceled  bool
}

func newScanPublication(ctx context.Context, cancel context.CancelFunc) *scanPublication {
	return &scanPublication{ctx: ctx, cancelContext: cancel}
}

func (p *scanPublication) cancel() {
	p.canceling.Store(true)
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.canceled {
		return
	}
	p.canceled = true
	if p.cancelContext != nil {
		p.cancelContext()
	}
}

func (p *scanPublication) commit(action func() error) error {
	if p.canceling.Load() {
		return context.Canceled
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.canceling.Load() || p.canceled {
		return context.Canceled
	}
	if err := p.ctx.Err(); err != nil {
		return err
	}
	return action()
}

func (p *scanPublication) finish(action func()) {
	p.canceling.Store(true)
	p.mu.Lock()
	defer p.mu.Unlock()
	p.canceled = true
	if p.cancelContext != nil {
		p.cancelContext()
	}
	action()
}

// scanLimiter bundles the concurrency budgets used by a single scan pass.
//
// There are four separate semaphores on purpose: each protects a different
// scarce resource. Collapsing two of them changes scaling behavior in ways
// that are easy to get wrong; see the per-field notes before adjusting.
type scanLimiter struct {
	// entrySem caps the number of in-flight top-level entry workers (one per
	// child of the root being scanned). Acquired with tryAcquireEntry so the
	// caller can fall back to inline scanning when the budget is saturated.
	entrySem chan struct{}

	// duSem caps how many folded directories (node_modules, caches and the
	// like) are measured at once by the native walker. The name predates the
	// walker, which replaced a du subprocess per folded directory. Tuned low
	// (NumCPU capped at 4) because each walk is itself heavily I/O parallel
	// and saturating the disk hurts wall-clock latency.
	duSem chan struct{}

	// duQueueSem caps how many goroutines are *queued* to measure a folded
	// directory. Distinct from duSem so we don't spawn one goroutine per
	// pending directory and grow memory linearly with the input set; without
	// this bound, large home dirs allocate thousands of stacks waiting
	// on duSem. Sized at 2x duSem to keep the worker side warm without
	// unbounded queueing.
	duQueueSem chan struct{}

	// fastSem caps the subdirectory goroutines the native folded-directory
	// walker shares across one scan; a subdirectory that finds no free slot
	// is walked inline. Same scale as entrySem.
	fastSem chan struct{}

	// seen tracks (dev, ino) of hardlinked files counted so far in this
	// scan so a file with multiple links is counted once, matching `du`.
	seen sync.Map
}

func newScanLimiter(childCount int) *scanLimiter {
	if childCount <= 0 {
		childCount = maxWorkers
	}
	numWorkers := max(min(max(runtime.NumCPU()*cpuMultiplier, minWorkers), maxWorkers, childCount), 1)
	return &scanLimiter{
		entrySem:   make(chan struct{}, numWorkers),
		duSem:      make(chan struct{}, min(4, runtime.NumCPU())),
		duQueueSem: make(chan struct{}, min(4, runtime.NumCPU())*2),
		fastSem:    make(chan struct{}, min(runtime.NumCPU()*cpuMultiplier, maxWorkers)),
	}
}

func (l *scanLimiter) tryAcquireEntry() bool {
	if l == nil || l.entrySem == nil {
		return false
	}
	select {
	case l.entrySem <- struct{}{}:
		return true
	default:
		return false
	}
}

func (l *scanLimiter) releaseEntry() {
	if l != nil && l.entrySem != nil {
		<-l.entrySem
	}
}

// trySend attempts to send an item to a channel with a timeout.
// Returns true if the item was sent, false if the timeout was reached.
func trySend[T any](ctx context.Context, ch chan<- T, item T, timeout time.Duration) bool {
	if ctx.Err() != nil {
		return false
	}
	if timeout <= 0 {
		select {
		case <-ctx.Done():
			return false
		case ch <- item:
			return true
		default:
			return false
		}
	}

	select {
	case <-ctx.Done():
		return false
	case ch <- item:
		return true
	default:
	}

	timer := time.NewTimer(timeout)
	defer func() {
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
	}()

	select {
	case <-ctx.Done():
		return false
	case ch <- item:
		return true
	case <-timer.C:
		return false
	}
}

func acquireScanPermit(ctx context.Context, sem chan struct{}) error {
	select {
	case sem <- struct{}{}:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

type foldedDirResult struct {
	size      int64
	files     int64
	hasShared bool
}

// foldedDirSizeFn lets tests replace the folded-directory native walker
// without spawning shell stubs; nil uses calculateDirSizeFastResultWithLimiter.
var foldedDirSizeFn func(ctx context.Context, root string, limiter *scanLimiter, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value) (foldedDirResult, error)

func measureFoldedDirWithLimiter(ctx context.Context, root string, limiter *scanLimiter, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value) (foldedDirResult, error) {
	if limiter != nil && limiter.duSem != nil {
		if err := acquireScanPermit(ctx, limiter.duSem); err != nil {
			return foldedDirResult{}, err
		}
		defer func() { <-limiter.duSem }()
	}
	if ctx.Err() != nil {
		return foldedDirResult{}, ctx.Err()
	}
	if fn := foldedDirSizeFn; fn != nil {
		return fn(ctx, root, limiter, filesScanned, dirsScanned, bytesScanned, currentPath)
	}
	return calculateDirSizeFastResultWithLimiter(ctx, root, limiter, filesScanned, dirsScanned, bytesScanned, currentPath)
}

func scanPathConcurrentAllEntries(ctx context.Context, root string, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value) (scanResult, error) {
	return scanPathConcurrentWithOptions(ctx, root, filesScanned, dirsScanned, bytesScanned, currentPath, true, 0)
}

func scanPathConcurrentWithOptions(ctx context.Context, root string, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value, useSpotlight bool, entryLimit int) (scanResult, error) {
	return scanPathConcurrentWithLimiter(ctx, root, filesScanned, dirsScanned, bytesScanned, currentPath, useSpotlight, entryLimit, nil, scanCacheReuse, newScanPublication(ctx, nil))
}

type scanCachePolicy uint8

const (
	scanCacheReuse scanCachePolicy = iota
	scanCacheBypass
)

func scanPathConcurrentWithLimiter(ctx context.Context, root string, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value, useSpotlight bool, entryLimit int, limiter *scanLimiter, cachePolicy scanCachePolicy, publication *scanPublication) (scanResult, error) {
	if err := ctx.Err(); err != nil {
		return scanResult{}, err
	}
	gate := currentConsentGate()
	if gate.isBlocked(root) {
		return scanResult{}, &os.PathError{Op: "open", Path: root, Err: fs.ErrPermission}
	}
	directory, err := readDirectoryVersion(root)
	if err != nil {
		return scanResult{}, err
	}
	children, err := readScanDir(root)
	if err != nil {
		return scanResult{}, err
	}
	if err := ctx.Err(); err != nil {
		return scanResult{}, err
	}
	if limiter == nil {
		limiter = newScanLimiter(len(children))
	}

	var total int64
	var localFilesScanned int64
	var localBytesScanned int64
	var hasOverviewIgnoredDirs bool
	var subtreeFilesScanned atomic.Int64
	var hasSharedFiles atomic.Bool
	var incomplete atomic.Bool
	var transient atomic.Bool
	noteFailure := func(err error) {
		incomplete.Store(true)
		if isTransientFailure(err) {
			transient.Store(true)
		}
	}
	// Child results arrive already classified: scanSubdirWithCache marks a
	// child whose own ReadDir failed, and nested scans carry their flag up.
	noteChildResult := func(result scanResult) {
		if result.State != scanComplete {
			incomplete.Store(true)
		}
		if result.transientFailure {
			transient.Store(true)
		}
	}

	collectAllEntries := entryLimit <= 0
	var (
		entryMu          sync.Mutex
		collectedEntries []dirEntry
		entriesHeap      entryHeap
		largeFileMu      sync.Mutex
		largeFilesHeap   largeFileHeap
		largeFileMinSize int64 = largeFileWarmupMinSize
	)

	recordEntry := func(entry dirEntry) {
		if ctx.Err() != nil {
			return
		}
		entryMu.Lock()
		if collectAllEntries {
			if collectedEntries == nil {
				collectedEntries = make([]dirEntry, 0, len(children))
			}
			collectedEntries = append(collectedEntries, entry)
			entryMu.Unlock()
			return
		}
		if entriesHeap.Len() < entryLimit {
			heap.Push(&entriesHeap, entry)
		} else if sizePathBefore(entry.Size, entry.Path, entriesHeap[0].Size, entriesHeap[0].Path) {
			heap.Pop(&entriesHeap)
			heap.Push(&entriesHeap, entry)
		}
		entryMu.Unlock()
	}

	recordLargeFile := func(file fileEntry) {
		if ctx.Err() != nil {
			return
		}
		if file.Size < atomic.LoadInt64(&largeFileMinSize) {
			return
		}
		largeFileMu.Lock()
		if largeFilesHeap.Len() < maxLargeFiles {
			heap.Push(&largeFilesHeap, file)
			if largeFilesHeap.Len() == maxLargeFiles {
				atomic.StoreInt64(&largeFileMinSize, largeFilesHeap[0].Size)
			}
		} else if sizePathBefore(file.Size, file.Path, largeFilesHeap[0].Size, largeFilesHeap[0].Path) {
			heap.Pop(&largeFilesHeap)
			heap.Push(&largeFilesHeap, file)
			atomic.StoreInt64(&largeFileMinSize, largeFilesHeap[0].Size)
		}
		largeFileMu.Unlock()
	}

	duQueueSem := limiter.duQueueSem
	var wg sync.WaitGroup

	isRootDir := root == "/"
	rootDevice := scanDeviceOf(root)

scanChildren:
	for i := range children {
		child := &children[i]
		if ctx.Err() != nil {
			break
		}
		fullPath := filepath.Join(root, child.Name())
		if gate.isBlocked(fullPath) {
			noteFailure(fs.ErrPermission)
			if child.IsDir() {
				atomic.AddInt64(dirsScanned, 1)
				recordEntry(dirEntry{
					Name:  child.Name(),
					Path:  fullPath,
					Size:  0,
					State: scanUnavailable,
					IsDir: true,
				})
			}
			continue
		}

		// Skip symlinks to avoid following unexpected targets.
		if child.Type()&fs.ModeSymlink != 0 {
			targetInfo, err := os.Stat(fullPath)
			isDir := false
			if err == nil && targetInfo.IsDir() {
				isDir = true
			}

			// Count link size only to avoid double-counting targets.
			size, lastAccess, err := child.actualSize(fullPath)
			if err != nil {
				noteFailure(err)
				continue
			}
			localBytesScanned += size

			recordEntry(dirEntry{
				Name:       child.Name() + " →",
				Path:       fullPath,
				Size:       size,
				IsDir:      isDir,
				LastAccess: lastAccess,
			})
			continue

		}

		if child.IsDir() {
			hasOverviewIgnoredDirs = hasOverviewIgnoredDirs || overviewDuIgnoreNames[child.Name()]
			if defaultSkipDirs[child.Name()] {
				continue
			}

			// Skip system dirs at root.
			if isRootDir && skipSystemDirs[child.Name()] {
				continue
			}

			// A mount point stays a browsable row, but its volume is not
			// part of this directory's size.
			if rootDevice.isScanEntryMountPoint(fullPath, child) {
				atomic.AddInt64(dirsScanned, 1)
				recordEntry(dirEntry{
					Name:    child.Name(),
					Path:    fullPath,
					Size:    0,
					State:   scanComplete,
					IsDir:   true,
					IsMount: true,
				})
				continue
			}

			// Folded dirs: size via the native getattrlistbulk walker so they
			// share hardlink/APFS-clone deduplication and avoid shelling out to du.
			if shouldFoldDirWithPath(child.Name(), fullPath) {
				if acquireScanPermit(ctx, duQueueSem) != nil {
					break scanChildren
				}
				wg.Go(func() {
					defer func() { <-duQueueSem }()
					if ctx.Err() != nil {
						return
					}

					folded, err := measureFoldedDirWithLimiter(ctx, fullPath, limiter, filesScanned, dirsScanned, bytesScanned, currentPath)
					if ctx.Err() != nil {
						return
					}
					if folded.hasShared {
						hasSharedFiles.Store(true)
					}
					if err != nil {
						noteFailure(err)
					}
					atomic.AddInt64(&total, folded.size)
					if folded.files > 0 {
						subtreeFilesScanned.Add(folded.files)
					}
					atomic.AddInt64(dirsScanned, 1)

					recordEntry(dirEntry{
						Name:       child.Name(),
						Path:       fullPath,
						Size:       folded.size,
						State:      measurementState(folded.size, err),
						IsDir:      true,
						LastAccess: time.Time{},
					})
				})
				continue
			}

			processDir := func(name, path string) {
				if ctx.Err() != nil {
					return
				}
				result := scanSubdirWithCacheSink(ctx, path, recordLargeFile, limiter, filesScanned, dirsScanned, bytesScanned, currentPath, cachePolicy, publication)
				if ctx.Err() != nil {
					return
				}
				noteChildResult(result)
				atomic.AddInt64(&total, result.TotalSize)
				if result.TotalFiles > 0 {
					subtreeFilesScanned.Add(result.TotalFiles)
				}
				if result.hasSharedFiles {
					hasSharedFiles.Store(true)
				}
				atomic.AddInt64(dirsScanned, 1)

				recordEntry(dirEntry{
					Name:       name,
					Path:       path,
					Size:       result.TotalSize,
					State:      result.State,
					IsDir:      true,
					LastAccess: time.Time{},
				})
			}
			if limiter.tryAcquireEntry() {
				wg.Go(func() {
					defer limiter.releaseEntry()
					processDir(child.Name(), fullPath)
				})
			} else {
				processDir(child.Name(), fullPath)
			}
			continue
		}

		// Actual disk usage for sparse/cloud files, deduping hardlinks and clones.
		size, attribution, lastAccess, err := child.countableSize(fullPath, &limiter.seen)
		if err != nil {
			noteFailure(err)
			continue
		}
		if attribution != fileSizeIndependent {
			hasSharedFiles.Store(true)
		}
		localFilesScanned++
		localBytesScanned += size

		recordEntry(dirEntry{
			Name:       child.Name(),
			Path:       fullPath,
			Size:       size,
			IsDir:      false,
			LastAccess: lastAccess,
		})

		// Check size threshold before path extension/lowercasing.
		if size >= atomic.LoadInt64(&largeFileMinSize) && !shouldSkipFileForLargeTracking(fullPath) {
			recordLargeFile(fileEntry{Name: child.Name(), Path: fullPath, Size: size})
		}
	}

	if localBytesScanned > 0 {
		atomic.AddInt64(&total, localBytesScanned)
		atomic.AddInt64(bytesScanned, localBytesScanned)
	}
	if localFilesScanned > 0 {
		atomic.AddInt64(filesScanned, localFilesScanned)
	}

	wg.Wait()
	if err := ctx.Err(); err != nil {
		return scanResult{}, err
	}

	// Convert heaps to sorted slices (descending).
	var entries []dirEntry
	if collectAllEntries {
		// All workers have exited, so the listing can be sorted in place.
		entries = collectedEntries
		sortDirEntriesBySize(entries)
	} else {
		entries = make([]dirEntry, entriesHeap.Len())
		for i := range slices.Backward(entries) {
			entries[i] = heap.Pop(&entriesHeap).(dirEntry)
		}
	}

	largeFiles := make([]fileEntry, largeFilesHeap.Len())
	for i := range slices.Backward(largeFiles) {
		largeFiles[i] = heap.Pop(&largeFilesHeap).(fileEntry)
	}

	// Spotlight can fill gaps in a short list, including files missing from
	// a cached subtree. Keep the full-list fast path free of extra probes.
	var matches []fileEntry
	if useSpotlight && len(largeFiles) < maxLargeFiles {
		matches, _ = findLargeFilesWithSpotlight(ctx, root, spotlightMinFileSize, &limiter.seen)
		if err := ctx.Err(); err != nil {
			return scanResult{}, err
		}
	}
	largeFiles = mergeSpotlightMatches(largeFiles, matches)

	state := scanComplete
	if incomplete.Load() {
		state = scanPartial
	}
	return scanResult{
		directory:              directory,
		State:                  state,
		Entries:                entries,
		LargeFiles:             largeFiles,
		TotalSize:              total,
		TotalFiles:             localFilesScanned + subtreeFilesScanned.Load(),
		hasOverviewIgnoredDirs: hasOverviewIgnoredDirs,
		withoutAccess:          !gate.granted,
		hasSharedFiles:         hasSharedFiles.Load(),
		transientFailure:       transient.Load(),
	}, nil
}

func loadCachedSubdirResult(ctx context.Context, path string, onLargeFile func(fileEntry)) (scanResult, bool) {
	if ctx.Err() != nil {
		return scanResult{}, false
	}
	cached, err := loadCacheFromDisk(path)
	if err != nil {
		return scanResult{}, false
	}

	result := scanResult{
		directory:  directoryVersion{directoryIdentity: cached.DirectoryID, ModTime: cached.ModTime},
		State:      cached.State,
		Entries:    cached.Entries,
		LargeFiles: cached.LargeFiles,
		TotalSize:  cached.TotalSize,
		TotalFiles: cached.TotalFiles,
	}
	for _, file := range result.LargeFiles {
		if ctx.Err() != nil {
			break
		}
		onLargeFile(file)
	}
	return result, true
}

func scanSubdirWithCache(ctx context.Context, root string, largeFileChan chan<- fileEntry, limiter *scanLimiter, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value, cachePolicy scanCachePolicy, publication *scanPublication) scanResult {
	return scanSubdirWithCacheSink(ctx, root, func(file fileEntry) {
		trySend(ctx, largeFileChan, file, scanSendTimeout)
	}, limiter, filesScanned, dirsScanned, bytesScanned, currentPath, cachePolicy, publication)
}

func scanSubdirWithCacheSink(ctx context.Context, root string, onLargeFile func(fileEntry), limiter *scanLimiter, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value, cachePolicy scanCachePolicy, publication *scanPublication) scanResult {
	if ctx.Err() != nil {
		return scanResult{}
	}
	if currentConsentGate().isBlocked(root) {
		return scanResult{State: scanUnavailable}
	}
	if cachePolicy == scanCacheReuse {
		if cached, ok := loadCachedSubdirResult(ctx, root, onLargeFile); ok {
			if ctx.Err() != nil {
				return scanResult{}
			}
			if cached.TotalFiles > 0 {
				atomic.AddInt64(filesScanned, cached.TotalFiles)
			}
			if cached.TotalSize > 0 {
				atomic.AddInt64(bytesScanned, cached.TotalSize)
			}
			return cached
		}
	}

	result, err := scanPathConcurrentWithLimiter(ctx, root, filesScanned, dirsScanned, bytesScanned, currentPath, false, maxEntries, limiter, cachePolicy, publication)
	if err == nil {
		if ctx.Err() != nil {
			return scanResult{}
		}
		for _, file := range result.LargeFiles {
			if ctx.Err() != nil {
				break
			}
			onLargeFile(file)
		}
		if ctx.Err() != nil {
			return scanResult{}
		}
		// Shared identities are scan-local. Skip these subtrees even if
		// they contained the first link and counted its full size.
		if !result.hasSharedFiles && shouldPersistSubdirCache(result) {
			_ = saveCacheToDiskWithOptions(publication, root, result, true)
		} else if cachePolicy == scanCacheBypass && result.persistable() {
			_ = removeCacheEntryForScan(publication, root)
		}
		return result
	}
	if ctx.Err() != nil {
		return scanResult{}
	}

	// Only the requested subtree failed; accessible siblings are scanned by
	// their own workers. Retrying the same ReadDir cannot recover its coverage.
	return scanResult{State: scanUnavailable, transientFailure: isTransientFailure(err)}
}

func shouldFoldDirWithPath(name, path string) bool {
	if foldDirs[name] {
		return true
	}

	// Handle npm cache structure.
	if strings.Contains(path, "/.npm/") || strings.Contains(path, "/.tnpm/") {
		parent := filepath.Base(filepath.Dir(path))
		if parent == ".npm" || parent == ".tnpm" || strings.HasPrefix(parent, "_") {
			return true
		}
		if len(name) == 1 {
			return true
		}
	}

	return false
}

func shouldSkipFileForLargeTracking(path string) bool {
	ext := strings.ToLower(filepath.Ext(path))
	return skipExtensions[ext]
}

// calculateDirSizeFastResultWithLimiter performs concurrent dir sizing using
// readFoldedDir (getattrlistbulk on Darwin) while sharing limiter.seen for
// hardlink and APFS clone deduplication.
func calculateDirSizeFastResultWithLimiter(ctx context.Context, root string, limiter *scanLimiter, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value) (foldedDirResult, error) {
	var total atomic.Int64
	var totalFiles atomic.Int64
	var hasShared atomic.Bool
	var wg sync.WaitGroup
	var failures scanFailures

	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()

	rootDevice := scanDeviceOf(root)
	gate := currentConsentGate()
	concurrency := min(runtime.NumCPU()*cpuMultiplier, maxWorkers)
	sem := make(chan struct{}, concurrency)
	var seen *sync.Map
	if limiter != nil {
		if limiter.fastSem != nil {
			sem = limiter.fastSem
		}
		seen = &limiter.seen
	}

	var walk func(string)
	walk = func(dirPath string) {
		select {
		case <-ctx.Done():
			return
		default:
		}

		if currentPath != nil && filesScanned != nil && atomic.LoadInt64(filesScanned)%int64(batchUpdateSize) == 0 {
			currentPath.Store(dirPath)
		}
		if gate.isBlocked(dirPath) {
			failures.record(&os.PathError{Op: "open", Path: dirPath, Err: fs.ErrPermission})
			return
		}

		entries, err := readFoldedDir(dirPath)
		if err != nil {
			failures.record(err)
			return
		}

		var localBytes, localFiles int64

		for i := range entries {
			entry := &entries[i]
			if ctx.Err() != nil {
				return
			}
			if entry.IsDir() {
				subDir := filepath.Join(dirPath, entry.Name())
				if dirsScanned != nil {
					atomic.AddInt64(dirsScanned, 1)
				}
				if gate.isBlocked(subDir) {
					failures.record(&os.PathError{Op: "open", Path: subDir, Err: fs.ErrPermission})
					continue
				}
				if rootDevice.isScanEntryMountPoint(subDir, entry) {
					continue
				}

				select {
				case sem <- struct{}{}:
					wg.Go(func() {
						defer func() { <-sem }()
						walk(subDir)
					})
				default:
					// Fallback to synchronous traversal to avoid semaphore deadlock under high fan-out.
					walk(subDir)
				}
			} else {
				// Folded files have no rows. Only the metadata fallback needs a path.
				var path string
				if !entry.bulkOK {
					path = filepath.Join(dirPath, entry.Name())
				}
				size, attribution, _, err := entry.countableSize(path, seen)
				failures.record(err)
				if err == nil {
					if attribution != fileSizeIndependent {
						hasShared.Store(true)
					}
					localBytes += size
					// The direct scan counts a symlink's bytes but not as a file.
					if entry.Type()&fs.ModeSymlink == 0 {
						localFiles++
					}
				}
			}
		}

		if localBytes > 0 {
			total.Add(localBytes)
			if bytesScanned != nil {
				atomic.AddInt64(bytesScanned, localBytes)
			}
		}
		if localFiles > 0 {
			totalFiles.Add(localFiles)
			if filesScanned != nil {
				atomic.AddInt64(filesScanned, localFiles)
			}
		}
	}

	walk(root)
	wg.Wait()

	failures.record(ctx.Err())
	return foldedDirResult{
		size:      total.Load(),
		files:     totalFiles.Load(),
		hasShared: hasShared.Load(),
	}, failures.err()
}

// Each input has at most maxLargeFiles entries. The walk can reuse a cached
// subtree, so prefer the fresh stat for a path returned by both sources.
// Spotlight spells an accented name decomposed whatever the disk stores, so
// paths are compared composed and the walked spelling stays.
func mergeSpotlightMatches(walked, matches []fileEntry) []fileEntry {
	for _, match := range matches {
		path := norm.NFC.String(match.Path)
		if i := slices.IndexFunc(walked, func(f fileEntry) bool { return norm.NFC.String(f.Path) == path }); i >= 0 {
			walked[i].Size = match.Size
		} else {
			walked = append(walked, match)
		}
	}
	return topLargeFiles(walked)
}

// Use Spotlight (mdfind) to quickly find large files.
func findLargeFilesWithSpotlight(ctx context.Context, root string, minSize int64, seen *sync.Map) ([]fileEntry, error) {
	// Validate root path.
	if err := validatePath(root); err != nil {
		return nil, nil
	}
	gate := currentConsentGate()
	if gate.isBlocked(root) {
		return nil, nil
	}

	// Validate minSize is reasonable (non-negative and not excessively large).
	if minSize < 0 || minSize > 1<<50 { // 1 PB max
		return nil, nil
	}

	query := fmt.Sprintf("kMDItemFSSize >= %d", minSize)

	ctx, cancel := context.WithTimeout(ctx, mdlsTimeout)
	defer cancel()

	output, err := spotlightQueryRunner(ctx, root, query)
	if err != nil {
		return nil, err
	}
	rootDevice := scanDeviceOf(root)

	h := &largeFileHeap{}
	heap.Init(h)

	// Spaces and newlines are legal in a filename. Only a NUL from
	// mdfind -0 ends a complete path.
	for len(output) > 0 {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		record, rest, ok := bytes.Cut(output, []byte{0})
		if !ok {
			break
		}
		output = rest
		if len(record) == 0 {
			continue
		}
		line := string(record)

		// Filter code files first (cheap).
		if shouldSkipFileForLargeTracking(line) {
			continue
		}

		// Filter folded directories (cheap string check).
		if isInFoldedDir(line) {
			continue
		}
		if gate.isBlocked(line) {
			continue
		}

		info, err := os.Lstat(line)
		if err != nil {
			continue
		}

		if info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
			continue
		}

		// mdfind -onlyin crosses mount points; the walk does not (#1979).
		if rootDevice.isOtherDevice(line, info) {
			continue
		}

		// Spotlight matches logical length. Use the same allocated size and
		// shared-file accounting as the walk before ranking candidates.
		actualSize, _ := countableFileSize(line, info, seen)
		if actualSize < minSize {
			continue
		}
		candidate := fileEntry{
			Name: filepath.Base(line),
			Path: line,
			Size: actualSize,
		}

		if h.Len() < maxLargeFiles {
			heap.Push(h, candidate)
		} else if sizePathBefore(candidate.Size, candidate.Path, (*h)[0].Size, (*h)[0].Path) {
			heap.Pop(h)
			heap.Push(h, candidate)
		}
	}

	files := make([]fileEntry, h.Len())
	for i := range slices.Backward(files) {
		files[i] = heap.Pop(h).(fileEntry)
	}

	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return files, nil
}

// isInFoldedDir checks if a path is inside a folded directory.
func isInFoldedDir(path string) bool {
	parts := strings.SplitSeq(path, string(os.PathSeparator))
	for part := range parts {
		if foldDirs[part] {
			return true
		}
	}
	return false
}

// measureOverviewSize calculates the size of a directory using multiple strategies.
// When scanning Home, it excludes ~/Library to avoid duplicate counting.
func measureOverviewSize(ctx context.Context, path string) (int64, error) {
	return measureOverviewSizeWithPublication(ctx, path, nil)
}

func measureOverviewSizeWithPublication(ctx context.Context, path string, publication *scanPublication) (int64, error) {
	if path == "" {
		return 0, fmt.Errorf("empty path")
	}

	path = filepath.Clean(path)
	if !filepath.IsAbs(path) {
		return 0, fmt.Errorf("path must be absolute: %s", path)
	}
	gate := currentConsentGate()
	if gate.isBlocked(path) {
		return 0, &os.PathError{Op: "open", Path: path, Err: fs.ErrPermission}
	}

	if _, err := os.Stat(path); err != nil {
		return 0, fmt.Errorf("cannot access path: %v", err)
	}

	// Determine if we should exclude ~/Library (when scanning Home)
	home := os.Getenv("HOME")
	excludePath := ""
	if home != "" {
		cleanHome := filepath.Clean(home)
		if path == cleanHome {
			excludePath = filepath.Join(cleanHome, "Library")
		}
	}

	ctx, cancel := context.WithTimeout(ctx, overviewDuTimeout)
	defer cancel()
	ignoreNames := overviewIgnoreNamesForPath(path)
	duIgnoreNames := ignoreNames
	if excludePath != "" {
		// Concurrent overview writes rename overview_sizes.json.*.tmp inside
		// ~/.cache/mole/analyzer while Home's overview du walks ~/.cache.
		duIgnoreNames = append(slices.Clone(ignoreNames), overviewCacheFile+".*.tmp")
	}
	size, err := getDirectorySizeFromDuWithExcludeAndIgnores(ctx, path, excludePath, duIgnoreNames, overviewDuTimeout)
	if err != nil && (size == 0 || errors.Is(err, syscall.E2BIG)) && ctx.Err() == nil {
		if errors.Is(err, syscall.E2BIG) || !errors.Is(err, fs.ErrPermission) {
			size, err = getDirectoryLogicalSizeWithExclude(ctx, path, excludePath, ignoreNames)
		}
	}
	if overviewMeasurementStorable(size, err) {
		filtered := excludePath != "" || len(ignoreNames) > 0 || gate.reachesBlocked(path)
		store := func() error { return storeOverviewSnapshot(path, size, err != nil, filtered, !gate.granted) }
		if publication != nil {
			if storeErr := publication.commit(store); errors.Is(storeErr, context.Canceled) || errors.Is(storeErr, context.DeadlineExceeded) {
				return 0, storeErr
			}
		} else {
			_ = store()
		}
	}
	return size, err
}

// overviewMeasurementStorable keeps a measurement whose only failures were
// permission denials, like a clean one: re-measuring cannot recover those
// bytes until access changes. Transient failures stay unstored.
func overviewMeasurementStorable(size int64, err error) bool {
	return size > 0 && (err == nil || isPermissionFailure(err))
}

// duError keeps a short diagnostic separate from paths and the process status.
// Unwrap preserves cancellation, permission and exit-status classification.
type duError struct {
	cause  error
	reason string
}

func (e *duError) Error() string {
	if e.reason == "" {
		return e.cause.Error()
	}
	return fmt.Sprintf("%v: %s", e.cause, e.reason)
}

func (e *duError) Unwrap() error { return e.cause }

func duDiagnosticReason(stderr []byte) string {
	for line := range strings.Lines(string(stderr)) {
		// BSD du prints "du: <path>: <strerror>". The last separator
		// avoids copying a path that itself contains colons and spaces.
		separator := strings.LastIndex(line, ": ")
		if !strings.HasPrefix(line, "du: ") || separator <= len("du") {
			continue
		}
		reason := strings.TrimSpace(strings.Map(func(r rune) rune {
			if unicode.IsControl(r) || unicode.IsSpace(r) {
				return ' '
			}
			return r
		}, line[separator+2:]))
		if reason != "" {
			return reason
		}
	}
	return ""
}

func runDuTargets(ctx context.Context, labelPath string, targets []string, ignoreNames []string, timeout time.Duration) (int64, error) {
	if len(targets) == 0 {
		return 0, nil
	}
	gate := currentConsentGate()
	var blockedErr error
	if !gate.granted {
		filteredTargets := make([]string, 0, len(targets))
		for _, target := range targets {
			// du cannot be told to skip one exact path, so a folder that
			// contains a closed one must arrive here already expanded.
			if gate.duReachesBlocked(target) {
				if blockedErr == nil {
					blockedErr = &os.PathError{Op: "open", Path: target, Err: fs.ErrPermission}
				}
				continue
			}
			filteredTargets = append(filteredTargets, target)
		}
		targets = filteredTargets
		if len(targets) == 0 {
			return 0, blockedErr
		}
		ignoreNames = gate.duIgnoreNames(ignoreNames)
	}
	if len(targets) == 1 {
		if _, err := os.Lstat(targets[0]); err != nil {
			return 0, err
		}
	}

	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	args := []string{"-skPx"}
	if len(targets) > 1 {
		args = append(args, "-c")
	}
	for _, ignoreName := range ignoreNames {
		args = append(args, "-I", ignoreName)
	}
	args = append(args, targets...)
	cmd := exec.CommandContext(ctx, duBinary, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	activeDu.Add(1)
	runErr := cmd.Run()
	activeDu.Add(-1)
	output := stdout.String()
	if len(targets) > 1 {
		// The final -c total shares du's hardlink set across operands.
		// Parse only that line: file names can contain tabs and newlines.
		output = strings.TrimSuffix(output, "\n")
		output = output[strings.LastIndexByte(output, '\n')+1:]
	}
	fields := strings.Fields(output)
	stderrBytes := stderr.Bytes()
	if ctx.Err() != nil {
		runErr = ctx.Err()
		// A stopped du -c has printed some operands and no total, so its last
		// line is the size of one folder, not of the row.
		fields = nil
	} else if runErr != nil {
		// BSD du stats entries before applying -I, so a concurrent atomic
		// cache rename inside ~/.cache/mole/analyzer still emits ENOENT on stderr.
		var remaining int
		var stripped bool
		if home := os.Getenv("HOME"); home != "" {
			stderrBytes, remaining, stripped = stripMoleCacheTempDuErrors(stderrBytes, filepath.Join(filepath.Clean(home), ".cache", "mole", "analyzer"))
			if stripped && remaining == 0 && len(fields) > 0 && exitStatusCode(runErr) == 1 {
				runErr = nil
			}
		}
		if runErr != nil && duReportedOnlyPermissionDenials(stderrBytes) {
			// du exits 1 for any unreadable descendant; its stderr is the
			// only place that says whether every failure was a denial.
			runErr = fmt.Errorf("%w: %w", runErr, fs.ErrPermission)
		}
	}
	if runErr != nil && ctx.Err() == nil {
		runErr = &duError{cause: runErr, reason: duDiagnosticReason(stderrBytes)}
	}
	if len(fields) == 0 {
		if runErr != nil {
			return 0, fmt.Errorf("du failed for %s: %w", labelPath, runErr)
		}
		return 0, fmt.Errorf("du output empty for %s", labelPath)
	}
	kb, parseErr := strconv.ParseInt(fields[0], 10, 64)
	if parseErr != nil {
		return 0, fmt.Errorf("failed to parse du output: %v", parseErr)
	}
	if kb < 0 {
		return 0, fmt.Errorf("du size invalid: %d", kb)
	}
	// Nonzero exits may still carry useful bytes for readable descendants.
	// Keep both the bytes and the failure; do not trigger another full walk.
	if runErr == nil && blockedErr != nil {
		runErr = blockedErr
	}
	if runErr != nil {
		return kb * 1024, fmt.Errorf("du incomplete for %s: %w", labelPath, runErr)
	}
	return kb * 1024, nil
}

func validateDuTargets(labelPath string, targets []string) error {
	if err := validatePath(labelPath); err != nil {
		return err
	}
	for _, target := range targets {
		if err := validatePath(target); err != nil {
			return err
		}
	}
	return nil
}

func getDirectorySizeFromDuWithExcludeAndIgnores(ctx context.Context, path string, excludePath string, ignoreNames []string, timeout time.Duration) (int64, error) {
	// Validate paths.
	if err := validatePath(path); err != nil {
		return 0, err
	}
	gate := currentConsentGate()
	if gate.isBlocked(path) {
		return 0, &os.PathError{Op: "open", Path: path, Err: fs.ErrPermission}
	}
	if excludePath != "" {
		if err := validatePath(excludePath); err != nil {
			return 0, err
		}
	}
	for _, ignoreName := range ignoreNames {
		if err := validateDuIgnoreName(ignoreName); err != nil {
			return 0, err
		}
	}

	runDuSize := func(targets ...string) (int64, error) {
		return runDuTargets(ctx, path, targets, ignoreNames, timeout)
	}

	// When excluding a path (e.g., ~/Library), subtract only that exact directory instead of ignoring every "Library"
	if excludePath != "" {
		if filepath.Dir(filepath.Clean(excludePath)) == filepath.Clean(path) {
			return getDirectorySizeFromDuSkippingImmediateChild(ctx, path, excludePath, runDuSize)
		}
		if gate.isBlocked(excludePath) {
			return 0, &os.PathError{Op: "open", Path: excludePath, Err: fs.ErrPermission}
		}

		var totalSize int64
		var err error
		if gate.duReachesBlocked(path) {
			totalSize, err = getDirectorySizeFromDuExpandingConsent(ctx, path, "", runDuSize, gate)
		} else {
			totalSize, err = runDuSize(path)
		}
		if err != nil {
			return 0, err
		}
		var excludeSize int64
		if gate.duReachesBlocked(excludePath) {
			excludeSize, err = getDirectorySizeFromDuExpandingConsent(ctx, excludePath, "", runDuSize, gate)
		} else {
			excludeSize, err = runDuSize(excludePath)
		}
		if err != nil {
			if !os.IsNotExist(err) {
				return 0, err
			}
			excludeSize = 0
		}
		if excludeSize > totalSize {
			excludeSize = 0
		}
		return totalSize - excludeSize, nil
	}

	if gate.duReachesBlocked(path) {
		return getDirectorySizeFromDuExpandingConsent(ctx, path, "", runDuSize, gate)
	}

	// Library needs one traversal so cross-directory hardlinks count once.
	return runDuSize(path)
}

// duReportedOnlyPermissionDenials reports whether du's stderr holds at least
// one diagnostic and every one is a permission denial. macOS strerror text is
// not localized, so matching the suffix is stable.
func exitStatusCode(err error) int {
	if exitErr, ok := errors.AsType[*exec.ExitError](err); ok {
		return exitErr.ExitCode()
	}
	return -1
}

// stripMoleCacheTempDuErrors removes only ENOENT diagnostics for Mole's own
// atomic cache temp files inside cacheDir, returning the filtered stderr, the
// count of remaining non-empty diagnostic lines, and whether any line matched.
func stripMoleCacheTempDuErrors(stderr []byte, cacheDir string) ([]byte, int, bool) {
	if len(stderr) == 0 || cacheDir == "" {
		return stderr, 0, false
	}
	const missingSuffix = ": No such file or directory"
	var kept strings.Builder
	remaining := 0
	sawStripped := false
	for raw := range strings.Lines(string(stderr)) {
		line := strings.TrimSpace(raw)
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "du: ") && strings.HasSuffix(line, missingSuffix) {
			path := strings.TrimSuffix(strings.TrimPrefix(line, "du: "), missingSuffix)
			if isMoleCacheTempFile(path, cacheDir) {
				sawStripped = true
				continue
			}
		}
		kept.WriteString(line)
		kept.WriteByte('\n')
		remaining++
	}
	if !sawStripped {
		return stderr, remaining, false
	}
	return []byte(kept.String()), remaining, true
}

func duReportedOnlyPermissionDenials(stderr []byte) bool {
	found := false
	for line := range strings.Lines(string(stderr)) {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if !strings.HasSuffix(line, ": Permission denied") && !strings.HasSuffix(line, ": Operation not permitted") {
			return false
		}
		found = true
	}
	return found
}

func validateDuIgnoreName(name string) error {
	if name == "" {
		return fmt.Errorf("empty du ignore name")
	}
	if strings.Contains(name, "\x00") {
		return fmt.Errorf("du ignore name contains null bytes")
	}
	if strings.ContainsAny(name, `/\`) {
		return fmt.Errorf("du ignore name must be a basename: %s", name)
	}
	return nil
}

func overviewIgnoreNamesForPath(path string) []string {
	if currentConsentGate().isBlocked(path) {
		return nil
	}
	// du counts a link as the link. Listing its target could open a closed folder.
	if info, err := os.Lstat(path); err != nil || !info.IsDir() {
		return nil
	}
	entries, err := os.ReadDir(path)
	if err != nil {
		return nil
	}

	ignoreNames := make([]string, 0, len(overviewDuIgnoreNames))
	for _, entry := range entries {
		name := entry.Name()
		if overviewDuIgnoreNames[name] && entry.IsDir() {
			ignoreNames = append(ignoreNames, name)
		}
	}
	return ignoreNames
}

func getDirectorySizeFromDuSkippingImmediateChild(ctx context.Context, path string, excludePath string, runDuSize func(...string) (int64, error)) (int64, error) {
	path = filepath.Clean(path)
	excludePath = filepath.Clean(excludePath)

	rel, err := filepath.Rel(path, excludePath)
	if err != nil {
		return 0, err
	}
	if rel == "." || rel == ".." || filepath.IsAbs(rel) || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
		return 0, fmt.Errorf("exclude path is outside base: %s", excludePath)
	}
	if strings.Contains(rel, string(os.PathSeparator)) {
		return 0, fmt.Errorf("exclude path is not an immediate child: %s", excludePath)
	}

	return getDirectorySizeFromDuExpandingConsent(ctx, path, excludePath, runDuSize, currentConsentGate())
}

func getDirectorySizeFromDuExpandingConsent(ctx context.Context, path string, excludePath string, runDuSize func(...string) (int64, error), gate consentGate) (int64, error) {
	path = filepath.Clean(path)
	if excludePath != "" {
		excludePath = filepath.Clean(excludePath)
	}
	if gate.isBlocked(path) {
		return 0, &os.PathError{Op: "open", Path: path, Err: fs.ErrPermission}
	}

	var total int64
	var failures scanFailures
	// du -x stays on the device of its own operand, so a child that is itself
	// a mount point would be measured as the whole mounted volume. A single
	// du over path would never enter it; skip it here to match.
	rootDevice := scanDeviceOf(path)
	var operands []string

	var collect func(dirPath string, topLevel bool) error
	collect = func(dirPath string, topLevel bool) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		entries, err := os.ReadDir(dirPath)
		if err != nil {
			if topLevel {
				return err
			}
			failures.record(err)
			return nil
		}
		if info, err := os.Lstat(dirPath); err == nil {
			total += getActualFileSize(dirPath, info)
		} else {
			failures.record(err)
		}
		for _, entry := range entries {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			fullPath := filepath.Join(dirPath, entry.Name())
			if excludePath != "" && filepath.Clean(fullPath) == excludePath {
				continue
			}
			if gate.isBlocked(fullPath) {
				failures.record(&os.PathError{Op: "open", Path: fullPath, Err: fs.ErrPermission})
				continue
			}
			if entry.IsDir() && rootDevice.isMountPoint(fullPath, entry) {
				continue
			}
			if entry.IsDir() && gate.reachesBlocked(fullPath) {
				if err := collect(fullPath, false); err != nil {
					return err
				}
				continue
			}
			operands = append(operands, fullPath)
		}
		return nil
	}

	if err := collect(path, true); err != nil {
		return total, err
	}

	// Independent du processes cannot deduplicate links between children,
	// including a link directly in Home and another inside a directory.
	if len(operands) == 0 {
		return total, failures.err()
	}
	size, err := runDuSize(operands...)
	failures.record(err)

	return total + size, failures.err()
}

func getDirectoryLogicalSizeWithExclude(ctx context.Context, path string, excludePath string, ignoreNames []string) (int64, error) {
	return walkDirectorySize(ctx, path, excludePath, ignoreNames, new(sync.Map))
}

func walkDirectorySize(ctx context.Context, path string, excludePath string, ignoreNames []string, seen *sync.Map) (int64, error) {
	gate := currentConsentGate()
	if gate.isBlocked(path) {
		return 0, &os.PathError{Op: "open", Path: path, Err: fs.ErrPermission}
	}
	var total int64
	var failures scanFailures
	rootDevice := scanDeviceOf(path)
	err := filepath.WalkDir(path, func(p string, d fs.DirEntry, err error) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if p != path && gate.isBlocked(p) {
			failures.record(&os.PathError{Op: "open", Path: p, Err: fs.ErrPermission})
			if d != nil && d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if err != nil {
			failures.record(err)
			if d != nil && d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		// Skip excluded path
		if p == excludePath || (p != path && d.IsDir() && slices.Contains(ignoreNames, d.Name())) {
			return filepath.SkipDir
		}
		if d.IsDir() {
			if p != path && rootDevice.isMountPoint(p, d) {
				return filepath.SkipDir
			}
			return nil
		}
		if excludePath != "" && isMoleCacheTempFile(p, filepath.Join(filepath.Dir(excludePath), ".cache", "mole", "analyzer")) {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			failures.record(err)
			return nil
		}
		size, _ := countableFileSize(p, info, seen)
		total += size
		return nil
	})
	failures.record(err)
	return total, failures.err()
}

func isMoleCacheTempFile(path, cacheDir string) bool {
	if filepath.Dir(path) != cacheDir {
		return false
	}
	name := filepath.Base(path)
	for _, pattern := range []string{overviewCacheFile + ".*.tmp", "entry-*.tmp"} {
		if matched, _ := filepath.Match(pattern, name); matched {
			return true
		}
	}
	return false
}

// Clone IDs are volume-local and separate from inode identities.
type cloneKey struct {
	device uint32
	id     uint64
}

type fileSizeAttribution uint8

const (
	fileSizeIndependent fileSizeAttribution = iota
	fileSizeShared
	fileSizeDuplicate
)

// countableFileSize returns the on-disk size to attribute to a regular file.
// Hardlinked files are deduplicated the way `du` does: the first link counts
// its full size and subsequent links seen in the same scan count zero. An APFS
// clone that still shares every block with another file is counted once per
// clone id the same way, because each clone reports its full allocated size
// (#1728: copied worktrees summed to 2.28 TB on a 994 GB disk); an edited clone
// owns blocks and counts in full, since macOS does not say how many it shares.
// Attribution distinguishes both the first and later sightings of a shared
// identity. A nil seen map disables deduplication.
func countableFileSize(path string, info fs.FileInfo, seen *sync.Map) (int64, fileSizeAttribution) {
	size := getActualFileSize("", info)
	stat, ok := info.Sys().(*syscall.Stat_t)
	if seen == nil || !ok {
		return size, fileSizeIndependent
	}
	attribution := fileSizeIndependent
	if stat.Nlink > 1 {
		key := [2]uint64{uint64(uint32(stat.Dev)), stat.Ino}
		if _, loaded := seen.LoadOrStore(key, struct{}{}); loaded {
			return 0, fileSizeDuplicate
		}
		attribution = fileSizeShared
	}
	if size == 0 {
		return size, attribution
	}
	if cloneID, sharesAll, known := cloneIdentity(path); known && sharesAll {
		if _, loaded := seen.LoadOrStore(cloneKey{uint32(stat.Dev), cloneID}, struct{}{}); loaded {
			return 0, fileSizeDuplicate
		}
		attribution = fileSizeShared
	}
	return size, attribution
}

func getActualFileSize(_ string, info fs.FileInfo) int64 {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return info.Size()
	}

	actualSize := stat.Blocks * 512
	if actualSize < info.Size() {
		return actualSize
	}
	return info.Size()
}

// fileDevice reports the device that holds a stat result. It is a variable so
// tests can present a directory as a mount point without attaching a volume.
var fileDevice = func(_ string, info fs.FileInfo) (uint64, bool) {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, false
	}
	return uint64(stat.Dev), true
}

// scanDevice is the file system a traversal stays on, like `du -x`. A mounted
// volume below the scanned path (a simulator runtime, a disk image, a network
// share) holds data that is not on this disk, so counting it would report
// space the user cannot reclaim here (#1979). A zero value never matches, so
// an unreadable root falls back to crossing nothing out.
type scanDevice struct {
	dev uint64
	ok  bool
}

func scanDeviceOf(root string) scanDevice {
	if currentConsentGate().isBlocked(root) {
		return scanDevice{}
	}
	info, err := os.Stat(root)
	if err != nil {
		return scanDevice{}
	}
	dev, ok := fileDevice(root, info)
	return scanDevice{dev: dev, ok: ok}
}

// isMountPoint reports whether the directory entry at path lives on another
// file system than the scan root. An entry whose device cannot be read is
// treated as local so a stat failure never hides data.
func (d scanDevice) isMountPoint(path string, entry fs.DirEntry) bool {
	if !d.ok {
		return false
	}
	info, err := entry.Info()
	if err != nil {
		return false
	}
	return d.isOtherDevice(path, info)
}

// isOtherDevice is isMountPoint for a caller that already holds the FileInfo,
// such as a Spotlight candidate, which can name a file below a mount point.
func (d scanDevice) isOtherDevice(path string, info fs.FileInfo) bool {
	if !d.ok {
		return false
	}
	dev, ok := fileDevice(path, info)
	return ok && dev != d.dev
}

func getLastAccessTimeFromInfo(info fs.FileInfo) time.Time {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return time.Time{}
	}
	return time.Unix(stat.Atimespec.Sec, stat.Atimespec.Nsec)
}
