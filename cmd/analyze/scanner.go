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
)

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

// duBinary is GNU du. The size probe passes --exclude patterns and parses
// "du: <message>: <strerror>" errors under LC_ALL=C. A var only so tests can
// point it at a stub.
var duBinary = findDuBinary(duCandidates)

// Ubuntu 25.10 makes /usr/bin/du the uutils one, which ignores the backslash
// escapes in --exclude; GNU du stays installed as gnudu, so it goes first.
var duCandidates = []string{"/usr/bin/gnudu", "/usr/bin/du", "/bin/du"}

func findDuBinary(candidates []string) string {
	for _, p := range candidates {
		if _, err := os.Stat(p); err == nil {
			return p
		}
	}
	if p, err := exec.LookPath("du"); err == nil {
		return p
	}
	return "/usr/bin/du"
}

var (
	// duTimeout bounds one du while a scan lists a folder, where a slow child
	// can fall back to a partial size without holding the listing up. It also
	// bounds an overview row in --json, which prints nothing until every row
	// lands and whose callers often have shorter tool timeouts of their own.
	duTimeout = 30 * time.Second
	// overviewDuTimeout bounds an overview row. It has no fallback after its
	// deadline and shows a spinner meanwhile, so a normal walk of a large home
	// folder must finish rather than read as unknown.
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

	// duSem caps how many `du` subprocesses execute concurrently. Tuned
	// low (NumCPU capped at 4) because each du process is itself heavily
	// I/O parallel and saturating the disk hurts wall-clock latency.
	duSem chan struct{}

	// duQueueSem caps how many goroutines are *queued* to run du.
	// Distinct from duSem so we don't spawn one goroutine per pending
	// directory and grow memory linearly with the input set; without
	// this bound, large home dirs allocate thousands of stacks waiting
	// on duSem. Sized at 2x duSem to keep the worker side warm without
	// unbounded queueing.
	duQueueSem chan struct{}

	// fastSem caps the workers used by the fallback fast-sizing path
	// when du is unavailable or rejected. Same scale as entrySem because
	// the fast path replaces a single du subprocess with one walker.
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

// Preserve any du subtotal. If du returns no size, count allocated bytes in
// the same walk that counts names, with the same exclusions.
func measureFoldedDirectory(ctx context.Context, path string, limiter *scanLimiter) scanResult {
	if err := acquireScanPermit(ctx, limiter.duSem); err != nil {
		return scanResult{State: scanUnavailable, transientFailure: true}
	}
	defer func() { <-limiter.duSem }()

	size, sizeErr := getDirectorySizeFromDuWithExcludeAndIgnores(ctx, path, "", nil, duTimeout, currentMountTable().repeatedInScan(path)...)
	fallback := size == 0 && sizeErr != nil && ctx.Err() == nil
	walkTimeout := duTimeout
	if fallback {
		walkTimeout = 5 * time.Minute
	}
	walkCtx, cancel := context.WithTimeout(ctx, walkTimeout)
	defer cancel()
	var files, dirs int64
	var seen sync.Map
	var countFailures scanFailures
	err := filepath.WalkDir(path, func(entryPath string, entry fs.DirEntry, err error) error {
		if walkCtx.Err() != nil {
			return walkCtx.Err()
		}
		if err != nil {
			countFailures.record(err)
			return nil
		}
		if entryPath == path {
			return nil
		}
		if entry.Name() == snapshotDirName {
			if entry.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if entry.IsDir() {
			if isForeignMountPath(entryPath) {
				return filepath.SkipDir
			}
			dirs++
			return nil
		}
		if entry.Type()&fs.ModeSymlink != 0 {
			return nil
		}
		files++
		if fallback {
			info, err := entry.Info()
			if err != nil {
				countFailures.record(err)
				return nil
			}
			allocated, _ := countableFileSize(entryPath, info, &seen)
			size += allocated
		}
		return nil
	})
	countFailures.record(err)
	countErr := countFailures.err()
	if fallback {
		sizeErr = countErr
	}
	state := measurementState(size, sizeErr)
	if countErr != nil && state == scanComplete {
		state = scanPartial
	}
	return scanResult{
		TotalSize: size, TotalFiles: files, State: state, foldedChildDirs: dirs,
		transientFailure: isTransientFailure(sizeErr) || isTransientFailure(countErr),
	}
}

func scanPathConcurrent(ctx context.Context, root string, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value) (scanResult, error) {
	return scanPathConcurrentWithOptions(ctx, root, filesScanned, dirsScanned, bytesScanned, currentPath, maxEntries)
}

func scanPathConcurrentAllEntries(ctx context.Context, root string, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value) (scanResult, error) {
	return scanPathConcurrentWithOptions(ctx, root, filesScanned, dirsScanned, bytesScanned, currentPath, 0)
}

func scanPathConcurrentWithOptions(ctx context.Context, root string, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value, entryLimit int) (scanResult, error) {
	beginScanMounts(root)
	return scanPathConcurrentWithLimiter(ctx, root, filesScanned, dirsScanned, bytesScanned, currentPath, entryLimit, nil, scanCacheReuse, newScanPublication(ctx, nil))
}

type scanCachePolicy uint8

const (
	scanCacheReuse scanCachePolicy = iota
	scanCacheBypass
)

func scanPathConcurrentWithLimiter(ctx context.Context, root string, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value, entryLimit int, limiter *scanLimiter, cachePolicy scanCachePolicy, publication *scanPublication) (scanResult, error) {
	if err := ctx.Err(); err != nil {
		return scanResult{}, err
	}
	directory, err := readDirectoryVersion(root)
	if err != nil {
		return scanResult{}, err
	}
	children, err := os.ReadDir(root)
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
	var hasOverviewIgnoredChild bool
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
	var collectedEntries []dirEntry

	// Keep Top N heaps when a limit is requested.
	entriesHeap := &entryHeap{}
	if !collectAllEntries {
		heap.Init(entriesHeap)
	}

	largeFilesHeap := &largeFileHeap{}
	heap.Init(largeFilesHeap)
	largeFileMinSize := int64(largeFileWarmupMinSize)

	duQueueSem := limiter.duQueueSem
	var wg sync.WaitGroup

	// Collect results via channels.
	// Cap buffer size to prevent memory spikes with huge directories.
	entryBufSize := max(min(len(children), 4096), 1)
	entryChan := make(chan dirEntry, entryBufSize)
	largeFileChan := make(chan fileEntry, maxLargeFiles*2)

	var collectorWg sync.WaitGroup
	collectorWg.Go(func() {
		for entry := range entryChan {
			if collectAllEntries {
				collectedEntries = append(collectedEntries, entry)
				continue
			}

			if entriesHeap.Len() < entryLimit {
				heap.Push(entriesHeap, entry)
			} else if sizePathBefore(entry.Size, entry.Path, (*entriesHeap)[0].Size, (*entriesHeap)[0].Path) {
				heap.Pop(entriesHeap)
				heap.Push(entriesHeap, entry)
			}
		}
	})
	collectorWg.Go(func() {
		for file := range largeFileChan {
			if largeFilesHeap.Len() < maxLargeFiles {
				heap.Push(largeFilesHeap, file)
				if largeFilesHeap.Len() == maxLargeFiles {
					atomic.StoreInt64(&largeFileMinSize, (*largeFilesHeap)[0].Size)
				}
			} else if sizePathBefore(file.Size, file.Path, (*largeFilesHeap)[0].Size, (*largeFilesHeap)[0].Path) {
				heap.Pop(largeFilesHeap)
				heap.Push(largeFilesHeap, file)
				atomic.StoreInt64(&largeFileMinSize, (*largeFilesHeap)[0].Size)
			}
		}
	})

	isRootDir := root == "/"
	isHomeDir := isHomeOverviewPath(root)
	noatime := currentMountTable().noAccessTime(root)

scanChildren:
	for _, child := range children {
		if ctx.Err() != nil {
			break
		}
		fullPath := filepath.Join(root, child.Name())

		// Skip symlinks to avoid following unexpected targets.
		if child.Type()&fs.ModeSymlink != 0 {
			targetInfo, err := os.Stat(fullPath)
			isDir := false
			if err == nil && targetInfo.IsDir() {
				isDir = true
			}

			// Count link size only to avoid double-counting targets.
			info, err := child.Info()
			if err != nil {
				noteFailure(err)
				continue
			}
			size := getActualFileSize(fullPath, info)
			atomic.AddInt64(&total, size)

			trySend(ctx, entryChan, dirEntry{
				Name:       child.Name() + " →",
				Path:       fullPath,
				Size:       size,
				IsDir:      isDir,
				LastAccess: getLastUsedTimeFromInfo(info, noatime),
			}, scanSendTimeout)
			continue

		}

		if child.IsDir() {
			hasOverviewIgnoredChild = hasOverviewIgnoredChild || overviewDuIgnoreNames[child.Name()]
			if defaultSkipDirs[child.Name()] {
				continue
			}

			// Skip system dirs at root.
			if isRootDir && skipSystemDirs[child.Name()] {
				continue
			}

			// Another filesystem is mounted here: list it, do not walk it.
			if isForeignMountPath(fullPath) {
				trySend(ctx, entryChan, mountedDirEntry(child.Name(), fullPath), scanSendTimeout)
				continue
			}

			// Folded dirs: fast size without expanding.
			// Full Home scans need the browsable User Cache subtree.
			if shouldFoldDirWithPath(child.Name(), fullPath) && !(isHomeDir && child.Name() == homeCacheDirName) {
				if acquireScanPermit(ctx, duQueueSem) != nil {
					break scanChildren
				}
				wg.Go(func() {
					defer func() { <-duQueueSem }()
					if ctx.Err() != nil {
						return
					}

					result := measureFoldedDirectory(ctx, fullPath, limiter)
					if ctx.Err() != nil {
						return
					}
					noteChildResult(result)
					atomic.AddInt64(&total, result.TotalSize)
					subtreeFilesScanned.Add(result.TotalFiles)
					atomic.AddInt64(filesScanned, result.TotalFiles)
					atomic.AddInt64(bytesScanned, result.TotalSize)
					atomic.AddInt64(dirsScanned, 1+result.foldedChildDirs)

					trySend(ctx, entryChan, dirEntry{
						Name:       child.Name(),
						Path:       fullPath,
						Size:       result.TotalSize,
						State:      result.State,
						IsDir:      true,
						LastAccess: time.Time{},
					}, scanSendTimeout)
				})
				continue
			}

			processDir := func(name, path string) {
				if ctx.Err() != nil {
					return
				}
				result := scanSubdirWithCache(ctx, path, largeFileChan, limiter, filesScanned, dirsScanned, bytesScanned, currentPath, cachePolicy, publication)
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

				trySend(ctx, entryChan, dirEntry{
					Name:       name,
					Path:       path,
					Size:       result.TotalSize,
					State:      result.State,
					IsDir:      true,
					LastAccess: time.Time{},
				}, scanSendTimeout)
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

		info, err := child.Info()
		if err != nil {
			noteFailure(err)
			continue
		}
		// Actual disk usage for sparse/cloud files, deduping hardlinks.
		size, attribution := countableFileSize(fullPath, info, &limiter.seen)
		if attribution != fileSizeIndependent {
			hasSharedFiles.Store(true)
		}
		atomic.AddInt64(&total, size)
		localFilesScanned++
		localBytesScanned += size

		trySend(ctx, entryChan, dirEntry{
			Name:       child.Name(),
			Path:       fullPath,
			Size:       size,
			IsDir:      false,
			LastAccess: getLastUsedTimeFromInfo(info, noatime),
		}, scanSendTimeout)

		// Track large files only.
		if !shouldSkipFileForLargeTracking(fullPath) {
			minSize := atomic.LoadInt64(&largeFileMinSize)
			if size >= minSize {
				trySend(ctx, largeFileChan, fileEntry{Name: child.Name(), Path: fullPath, Size: size}, scanSendTimeout)
			}
		}
	}

	if localFilesScanned > 0 {
		atomic.AddInt64(filesScanned, localFilesScanned)
	}
	if localBytesScanned > 0 {
		atomic.AddInt64(bytesScanned, localBytesScanned)
	}

	wg.Wait()

	// Close channels and wait for collectors.
	close(entryChan)
	close(largeFileChan)
	collectorWg.Wait()
	if err := ctx.Err(); err != nil {
		return scanResult{}, err
	}

	// Convert heaps to sorted slices (descending).
	var entries []dirEntry
	if collectAllEntries {
		// The collector has exited, so its listing can be sorted in place.
		entries = collectedEntries
		sortDirEntriesBySize(entries)
	} else {
		entries = make([]dirEntry, entriesHeap.Len())
		for i := range slices.Backward(entries) {
			entries[i] = heap.Pop(entriesHeap).(dirEntry)
		}
	}

	largeFiles := make([]fileEntry, largeFilesHeap.Len())
	for i := range slices.Backward(largeFiles) {
		largeFiles[i] = heap.Pop(largeFilesHeap).(fileEntry)
	}

	sortFileEntriesBySize(largeFiles)

	state := scanComplete
	if incomplete.Load() {
		state = scanPartial
	}
	return scanResult{
		directory:               directory,
		State:                   state,
		Entries:                 entries,
		LargeFiles:              largeFiles,
		TotalSize:               total,
		TotalFiles:              localFilesScanned + subtreeFilesScanned.Load(),
		hasOverviewIgnoredChild: hasOverviewIgnoredChild,
		hasSharedFiles:          hasSharedFiles.Load(),
		transientFailure:        transient.Load(),
	}, nil
}

func publishLargeFiles(ctx context.Context, files []fileEntry, largeFileChan chan<- fileEntry) {
	for _, file := range files {
		if !trySend(ctx, largeFileChan, file, scanSendTimeout) && ctx.Err() != nil {
			return
		}
	}
}

func loadCachedSubdirResult(ctx context.Context, path string, largeFileChan chan<- fileEntry) (scanResult, bool) {
	if ctx.Err() != nil {
		return scanResult{}, false
	}
	cached, err := loadCacheFromDisk(path)
	if err != nil {
		return scanResult{}, false
	}

	result := cached.scanResult()
	publishLargeFiles(ctx, result.LargeFiles, largeFileChan)
	return result, true
}

func scanSubdirWithCache(ctx context.Context, root string, largeFileChan chan<- fileEntry, limiter *scanLimiter, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value, cachePolicy scanCachePolicy, publication *scanPublication) scanResult {
	if ctx.Err() != nil {
		return scanResult{}
	}
	scanLocal := currentMountTable().holdsRepeatedMount(root)
	if cachePolicy == scanCacheReuse && !scanLocal {
		if cached, ok := loadCachedSubdirResult(ctx, root, largeFileChan); ok {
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

	result, err := scanPathConcurrentWithLimiter(ctx, root, filesScanned, dirsScanned, bytesScanned, currentPath, maxEntries, limiter, cachePolicy, publication)
	if err == nil {
		if ctx.Err() != nil {
			return scanResult{}
		}
		publishLargeFiles(ctx, result.LargeFiles, largeFileChan)
		if ctx.Err() != nil {
			return scanResult{}
		}
		// Shared identities are scan-local. Skip these subtrees even if
		// they contained the first link and counted its full size. So is
		// which path of a repeated mount is counted.
		if !result.hasSharedFiles && !scanLocal && shouldPersistSubdirCache(result) {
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

// readDirUnsorted reads all directory entries without sorting by name.
func readDirUnsorted(dirPath string) ([]fs.DirEntry, error) {
	f, err := os.Open(dirPath)
	if err != nil {
		return nil, err
	}
	entries, err := f.ReadDir(-1)
	_ = f.Close()
	return entries, err
}

// calculateDirSizeFast performs concurrent dir sizing using unsorted ReadDir.
func calculateDirSizeFast(ctx context.Context, root string, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value) (int64, error) {
	return calculateDirSizeFastWithLimiter(ctx, root, newScanLimiter(0), filesScanned, dirsScanned, bytesScanned, currentPath)
}

func calculateDirSizeFastWithLimiter(ctx context.Context, root string, limiter *scanLimiter, filesScanned, dirsScanned, bytesScanned *int64, currentPath *atomic.Value) (int64, error) {
	var total atomic.Int64
	var wg sync.WaitGroup
	var failures scanFailures

	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()

	concurrency := min(runtime.NumCPU()*cpuMultiplier, maxWorkers)
	sem := make(chan struct{}, concurrency)
	if limiter != nil && limiter.fastSem != nil {
		sem = limiter.fastSem
	}

	var walk func(string)
	walk = func(dirPath string) {
		select {
		case <-ctx.Done():
			return
		default:
		}

		if currentPath != nil && atomic.LoadInt64(filesScanned)%int64(batchUpdateSize) == 0 {
			currentPath.Store(dirPath)
		}

		entries, err := readDirUnsorted(dirPath)
		if err != nil {
			failures.record(err)
			return
		}

		var localBytes, localFiles int64

		for _, entry := range entries {
			if ctx.Err() != nil {
				return
			}
			if entry.IsDir() {
				subDir := filepath.Join(dirPath, entry.Name())
				if isForeignMountPath(subDir) {
					continue
				}
				atomic.AddInt64(dirsScanned, 1)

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
				info, err := entry.Info()
				failures.record(err)
				if err == nil {
					size := getActualFileSize("", info)
					localBytes += size
					localFiles++
				}
			}
		}

		if localBytes > 0 {
			total.Add(localBytes)
			atomic.AddInt64(bytesScanned, localBytes)
		}
		if localFiles > 0 {
			atomic.AddInt64(filesScanned, localFiles)
		}
	}

	walk(root)
	wg.Wait()

	failures.record(ctx.Err())
	return total.Load(), failures.err()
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
// When scanning Home, it excludes ~/.cache to avoid duplicate counting.
func measureOverviewSize(ctx context.Context, path string) (int64, error) {
	return measureOverviewSizeWithPublication(ctx, path, nil)
}

func isHomeOverviewPath(path string) bool {
	home := os.Getenv("HOME")
	return home != "" && filepath.Clean(path) == filepath.Clean(home)
}

func measureOverviewSizeWithPublication(ctx context.Context, path string, publication *scanPublication) (int64, error) {
	if path == "" {
		return 0, fmt.Errorf("empty path")
	}

	path = filepath.Clean(path)
	if !filepath.IsAbs(path) {
		return 0, fmt.Errorf("path must be absolute: %s", path)
	}

	info, err := os.Stat(path)
	if err != nil {
		return 0, fmt.Errorf("cannot access path: %v", err)
	}
	// A directory that cannot be listed has no measurable contents. du still
	// counts the directory's own block (4 KB on ext4 and overlayfs, 0 on
	// btrfs), which would read as a partial size of the contents.
	if info.IsDir() {
		dir, openErr := os.Open(path)
		if openErr != nil && errors.Is(openErr, fs.ErrPermission) {
			return 0, fmt.Errorf("cannot read directory: %w", openErr)
		}
		if openErr == nil {
			_ = dir.Close()
		}
	}

	// Determine if we should exclude ~/.cache (when scanning Home)
	excludePath := ""
	if isHomeOverviewPath(path) {
		excludePath = filepath.Join(path, homeCacheDirName)
	}

	ctx, cancel := context.WithTimeout(ctx, overviewDuTimeout)
	defer cancel()
	ignoreNames, _ := overviewIgnoreNamesForPath(path)
	size, err := getDirectorySizeFromDuWithExcludeAndIgnores(ctx, path, excludePath, ignoreNames, overviewDuTimeout)
	if err != nil && size == 0 && ctx.Err() == nil {
		size, err = getDirectoryLogicalSizeWithExclude(ctx, path, excludePath, ignoreNames)
	}
	if overviewMeasurementStorable(size, err) {
		filtered := excludePath != "" || len(ignoreNames) > 0
		store := func() error { return storeOverviewSnapshot(path, size, err != nil, filtered) }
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

func getDirectorySizeFromDu(ctx context.Context, path string) (int64, error) {
	return getDirectorySizeFromDuWithExclude(ctx, path, "")
}

func getDirectorySizeFromDuWithExclude(ctx context.Context, path string, excludePath string) (int64, error) {
	return getDirectorySizeFromDuWithExcludeAndIgnores(ctx, path, excludePath, nil, duTimeout)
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
		// GNU du prints "du: cannot read directory '<path>': <strerror>".
		// The last separator avoids copying a path that itself contains
		// colons and spaces.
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

func getDirectorySizeFromDuWithExcludeAndIgnores(ctx context.Context, path string, excludePath string, ignoreNames []string, timeout time.Duration, excludeMounts ...string) (int64, error) {
	// Validate paths.
	if err := validatePath(path); err != nil {
		return 0, err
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

	runDuSize := func(target string, excludePaths ...string) (int64, error) {
		if _, err := os.Stat(target); err != nil {
			return 0, err
		}

		ctx, cancel := context.WithTimeout(ctx, timeout)
		defer cancel()

		excludes := slices.Concat(currentMountTable().foreignMountsUnder(target), excludeMounts, excludePaths)
		cmd := exec.CommandContext(ctx, duBinary, duSizeArgs(target, ignoreNames, excludes)...)
		cmd.Env = append(os.Environ(), "LC_ALL=C")
		var stdout, stderr bytes.Buffer
		cmd.Stdout = &stdout
		cmd.Stderr = &stderr

		activeDu.Add(1)
		runErr := cmd.Run()
		activeDu.Add(-1)
		fields := strings.Fields(stdout.String())
		if ctx.Err() != nil {
			runErr = ctx.Err()
		} else if runErr != nil && duReportedOnlyPermissionDenials(stderr.Bytes()) {
			// du exits 1 for any unreadable descendant; its stderr is the
			// only place that says whether every failure was a denial.
			runErr = fmt.Errorf("%w: %w", runErr, fs.ErrPermission)
		}
		if runErr != nil && ctx.Err() == nil {
			runErr = &duError{cause: runErr, reason: duDiagnosticReason(stderr.Bytes())}
		}
		if len(fields) == 0 {
			if runErr != nil {
				return 0, fmt.Errorf("du failed for %s: %w", target, runErr)
			}
			return 0, fmt.Errorf("du output empty for %s", target)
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
		if runErr != nil {
			return kb * 1024, fmt.Errorf("du incomplete for %s: %w", target, runErr)
		}
		return kb * 1024, nil
	}

	// When excluding a path (e.g., ~/.cache), subtract only that exact directory instead of ignoring every ".cache"
	if excludePath != "" {
		if filepath.Dir(filepath.Clean(excludePath)) == filepath.Clean(path) {
			// One traversal keeps du's hardlink set shared across every child
			// and the files directly in path. Separate du runs per child, or
			// several operands to uutils du 0.2, count a link once per run.
			// The literal path pattern drops only this child; nested
			// directories with the same name stay counted.
			root := filepath.Clean(path)
			if info, err := os.Lstat(root); err == nil && info.Mode()&fs.ModeSymlink != 0 {
				if resolved, err := filepath.EvalSymlinks(root); err == nil {
					root = resolved
				}
			}
			return runDuSize(root, filepath.Join(root, filepath.Base(excludePath)))
		}

		totalSize, err := runDuSize(path)
		if err != nil {
			return 0, err
		}
		excludeSize, err := runDuSize(excludePath)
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

	// The home total needs one traversal so cross-directory hardlinks count once.
	return runDuSize(path)
}

// Keep the existing batch size for folders with mount exclusions.
const duBatchBytes = 128 << 10

func getDirectoriesSizeFromDu(ctx context.Context, paths []string, looseLinks map[string]bool) (int64, error) {
	var total int64
	var firstErr error
	for start, end := 0, 0; end < len(paths) && ctx.Err() == nil; {
		length := 0
		var excludes []string
		for ; end < len(paths) && (length == 0 || length+len(paths[end]) < duBatchBytes); end++ {
			if err := validatePath(paths[end]); err != nil {
				return total, err
			}
			length += len(paths[end])
			excludes = append(excludes, currentMountTable().foreignMountsUnder(paths[end])...)
		}
		// Only mount exclusions need argv space. Folders without exclusions
		// can share the next run, even across the old argument limit.
		if len(excludes) == 0 && end < len(paths) {
			continue
		}
		size, err := runDuBatch(ctx, paths[start:end], excludes, looseLinks)
		total += size
		if firstErr == nil {
			firstErr = err
		}
		start = end
	}
	if firstErr == nil {
		firstErr = ctx.Err()
	}
	return total, firstErr
}

// Give GNU du the already counted loose links first in each batch so
// their inodes cost nothing in the folders. NUL separators preserve newlines.
func runDuBatch(ctx context.Context, paths, excludes []string, looseLinks map[string]bool) (int64, error) {
	var names bytes.Buffer
	for path := range looseLinks {
		if err := validatePath(path); err != nil {
			return 0, err
		}
		names.WriteString(path)
		names.WriteByte(0)
	}
	for _, path := range paths {
		names.WriteString(path)
		names.WriteByte(0)
	}
	args := append([]string{"-0"}, duSizeArgs("--files0-from=-", nil, excludes)...)
	cmd := exec.CommandContext(ctx, duBinary, args...)
	cmd.Stdin = &names
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	activeDu.Add(1)
	runErr := cmd.Run()
	activeDu.Add(-1)

	var total int64
	records := 0
	for record := range strings.SplitSeq(stdout.String(), "\x00") {
		kbText, path, _ := strings.Cut(record, "\t")
		if record == "" || looseLinks[path] {
			continue
		}
		kb, err := strconv.ParseInt(strings.TrimSpace(kbText), 10, 64)
		if err != nil || kb < 0 {
			return total, fmt.Errorf("failed to parse du output: %q", kbText)
		}
		total += kb * 1024
		records++
	}

	if ctx.Err() != nil {
		runErr = ctx.Err()
	} else if runErr != nil {
		if duReportedOnlyPermissionDenials(stderr.Bytes()) {
			runErr = fmt.Errorf("%w: %w", runErr, fs.ErrPermission)
		}
		runErr = &duError{cause: runErr, reason: duDiagnosticReason(stderr.Bytes())}
	}
	// Nonzero exits may still carry useful bytes for readable descendants.
	if runErr != nil {
		return total, fmt.Errorf("du incomplete for %d folders: %w", len(paths), runErr)
	}
	if records == 0 {
		return 0, fmt.Errorf("du output empty for %d folders", len(paths))
	}
	return total, nil
}

// duReportedOnlyPermissionDenials reports whether du's stderr holds at least
// one diagnostic and every one is a permission denial. du runs with LC_ALL=C, so
// strerror text is not localized and matching the suffix is stable.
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

func overviewIgnoreNamesForPath(path string) ([]string, error) {
	entries, err := os.ReadDir(path)
	if err != nil {
		return nil, err
	}

	ignoreNames := make([]string, 0, len(overviewDuIgnoreNames))
	for _, entry := range entries {
		name := entry.Name()
		if overviewDuIgnoreNames[name] && entry.IsDir() {
			ignoreNames = append(ignoreNames, name)
		}
	}
	return ignoreNames, nil
}

func getDirectoryLogicalSizeWithExclude(ctx context.Context, path string, excludePath string, ignoreNames []string) (int64, error) {
	var total int64
	var failures scanFailures
	var seen sync.Map
	err := filepath.WalkDir(path, func(p string, d fs.DirEntry, err error) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err != nil {
			failures.record(err)
			if d != nil && d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			if p == excludePath || (p != path && (slices.Contains(ignoreNames, d.Name()) || d.Name() == snapshotDirName || isForeignMountPath(p))) {
				return filepath.SkipDir
			}
			return nil
		}
		// SkipDir on a non-directory (e.g. a symlinked ~/.cache) skips its remaining siblings.
		if p == excludePath {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			failures.record(err)
			return nil
		}
		size, _ := countableFileSize(p, info, &seen)
		total += size
		return nil
	})
	failures.record(err)
	return total, failures.err()
}

type fileSizeAttribution uint8

const (
	fileSizeIndependent fileSizeAttribution = iota
	fileSizeShared
	fileSizeDuplicate
)

// countableFileSize returns the on-disk size to attribute to a regular file.
// Hardlinked files are deduplicated the way `du` does: the first link counts
// its full size and subsequent links seen in the same scan count zero.
// Reflinked (btrfs/XFS) copies are not detected and count in full.
// Attribution distinguishes both the first and later sightings of a shared
// identity. A nil seen map disables deduplication.
func countableFileSize(path string, info fs.FileInfo, seen *sync.Map) (int64, fileSizeAttribution) {
	size := getActualFileSize("", info)
	stat, ok := info.Sys().(*syscall.Stat_t)
	if seen == nil || !ok {
		return size, fileSizeIndependent
	}
	if stat.Nlink > 1 {
		key := [2]uint64{uint64(stat.Dev), stat.Ino}
		if _, loaded := seen.LoadOrStore(key, struct{}{}); loaded {
			return 0, fileSizeDuplicate
		}
		return size, fileSizeShared
	}
	return size, fileSizeIndependent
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

func getLastAccessTimeFromInfo(info fs.FileInfo) time.Time {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return time.Time{}
	}
	return time.Unix(stat.Atim.Sec, stat.Atim.Nsec)
}

// getLastUsedTimeFromInfo is the time the "unused" hint counts from. On a
// noatime mount the access time stays at whenever the file was written, so a
// file read every day would look untouched for years; there the later of the
// access and modification times is the best evidence left.
func getLastUsedTimeFromInfo(info fs.FileInfo, noatime bool) time.Time {
	used := getLastAccessTimeFromInfo(info)
	if noatime {
		if modified := info.ModTime(); modified.After(used) {
			return modified
		}
	}
	return used
}

func mountedDirEntry(name, path string) dirEntry {
	return dirEntry{Name: name, Path: path, IsDir: true, Mounted: true}
}

// snapshotDirName is the snapper snapshot store. On btrfs each snapshot is a
// subvolume holding a full copy of the tree, so counting it would multiply
// the folder it sits in. The walkers skip it by name (defaultSkipDirs).
const snapshotDirName = ".snapshots"

// duSizeArgs builds the du command line. du does not get -x: it compares
// st_dev, which differs for every btrfs subvolume, so -x stopped at @log and
// @pkg and the /var overview disagreed with the drill-in total. Mounts of
// other filesystems are excluded by path instead, from the same mount table
// the walkers use.
func duSizeArgs(target string, ignoreNames, excludeMounts []string) []string {
	args := []string{"-skP", "--exclude=" + snapshotDirName}
	for _, ignoreName := range ignoreNames {
		args = append(args, "--exclude="+ignoreName)
	}
	for _, mount := range excludeMounts {
		args = append(args, "--exclude="+duEscapePattern(mount))
	}
	return append(args, target)
}

// duEscapePattern escapes the fnmatch characters du's --exclude interprets, so
// a mountpoint is matched as the literal path.
func duEscapePattern(path string) string {
	var b strings.Builder
	for _, r := range path {
		switch r {
		case '*', '?', '[', ']', '\\':
			b.WriteByte('\\')
		}
		b.WriteRune(r)
	}
	return b.String()
}
