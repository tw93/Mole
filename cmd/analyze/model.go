//go:build darwin

package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/text/unicode/norm"
)

// scanState describes measurement coverage within Mole's scan filters, not an
// atomic filesystem snapshot. The zero value represents a complete measurement.
type scanState uint8

const (
	scanComplete scanState = iota
	scanPartial
	scanUnavailable
)

func (s scanState) String() string {
	switch s {
	case scanPartial:
		return "partial"
	case scanUnavailable:
		return "unavailable"
	case scanComplete:
		return "complete"
	default:
		return "unknown"
	}
}

// MarshalText gives the existing JSON boundary the same typed coverage state.
func (s scanState) MarshalText() ([]byte, error) {
	if s > scanUnavailable {
		return nil, fmt.Errorf("invalid scan state: %d", s)
	}
	return []byte(s.String()), nil
}

// measurementState preserves the distinction between a useful partial size and
// a failed probe that measured nothing. Callers must retain the returned bytes.
func measurementState(size int64, err error) scanState {
	if err == nil {
		return scanComplete
	}
	if size > 0 {
		return scanPartial
	}
	return scanUnavailable
}

// isPermissionFailure reports a denial macOS will repeat on every scan until
// access changes (no Full Disk Access, chmod 000), so a partial result caused
// only by these is as current as a complete one. Everything else (timeouts,
// cancellation, vanished files, I/O errors) may clear on the next attempt.
func isPermissionFailure(err error) bool {
	return err != nil && (errors.Is(err, fs.ErrPermission) || errors.Is(err, syscall.EACCES) || errors.Is(err, syscall.EPERM))
}

func isTransientFailure(err error) bool {
	return err != nil && !isPermissionFailure(err)
}

type dirEntry struct {
	State      scanState
	Name       string
	Path       string
	Size       int64
	IsDir      bool
	LastAccess time.Time
	// IsMount marks a directory on another file system than the scan root.
	// Its size is not counted here, but the row stays browsable (#1979).
	IsMount bool
}

// hiddenWhenEmpty reports whether a finished entry with no bytes is noise
// that listings drop. A mount point reads 0 on purpose and stays visible.
func (e dirEntry) hiddenWhenEmpty() bool {
	return e.Size == 0 && e.State == scanComplete && !e.IsMount
}

type fileEntry struct {
	Name string
	Path string
	Size int64
}

type scanResult struct {
	directory  directoryVersion
	State      scanState
	Entries    []dirEntry
	LargeFiles []fileEntry
	TotalSize  int64
	TotalFiles int64
	// The overview omits these direct children even when a bounded browse listing drops them.
	hasOverviewIgnoredDirs bool
	// withoutAccess is true when the scan started without Full Disk Access.
	withoutAccess bool
	// hasSharedFiles means this tree encountered a hardlink or a fully
	// shared clone. Its size depends on identities tracked by this scan,
	// which a directory cache cannot replay for sibling directories.
	hasSharedFiles bool
	// transientFailure is true when some coverage was lost to a failure that
	// may not recur (see isPermissionFailure). Such a partial result is never
	// persisted and is always refreshed; a partial result lost only to
	// permission denials is kept like a complete one. In-memory only.
	transientFailure bool
}

// persistable reports whether the result may be reused without a rescan.
func (r scanResult) persistable() bool {
	return r.State == scanComplete || (r.State == scanPartial && !r.transientFailure)
}

type cacheEntry struct {
	State                  scanState
	Entries                []dirEntry
	LargeFiles             []fileEntry
	TotalSize              int64
	TotalFiles             int64
	DirectoryID            directoryIdentity
	ModTime                time.Time
	ScanTime               time.Time
	NeedsRefresh           bool
	HasOverviewIgnoredDirs bool
	// WithoutAccess marks a scan that ran without Full Disk Access.
	WithoutAccess bool
	// SchemaVersion guards against reusing cache written by an older binary
	// with different sizing semantics. Entries not at cacheSchemaVersion are
	// rejected on load. Old caches decode this as 0.
	SchemaVersion int
}

type historyEntry struct {
	directory     directoryVersion
	State         scanState
	Path          string
	Entries       []dirEntry
	LargeFiles    []fileEntry
	TotalSize     int64
	TotalFiles    int64
	Selected      int
	EntryOffset   int
	LargeSelected int
	LargeOffset   int
	NeedsRefresh  bool
	IsOverview    bool
	lastAccess    uint64
}

type scanResultMsg struct {
	id     int64
	path   string
	result scanResult
	err    error
	stale  bool
}

type liveScanStartMsg struct {
	state         scanState
	id            int64
	path          string
	entries       []dirEntry
	totalSize     int64
	totalFiles    int64
	largeFiles    []fileEntry
	scanningPaths []string
	events        <-chan liveScanEventMsg
	cancel        context.CancelFunc
	err           error
}

type liveScanEventKind int

const (
	liveScanChildProgress liveScanEventKind = iota + 1
	liveScanChildDone
	liveScanComplete
	liveScanFailed
)

type liveScanEventMsg struct {
	id     int64
	path   string
	kind   liveScanEventKind
	entry  dirEntry
	result scanResult
	err    error
}

type liveSortMode int

const (
	liveSortContinuous liveSortMode = iota
	liveSortFreezeOnMove
)

type overviewPrefetch struct {
	paths []string
	ctx   context.Context
	timer *time.Timer
}

type overviewSizeMsg struct {
	publication *scanPublication
	Path        string
	Index       int
	Size        int64
	Err         error
}

type initializeMsg struct{}

type tickMsg time.Time

// A message and not an optimistic status, so the footer shows "Copied" only
// after pbcopy accepted the text.
type clipboardResultMsg struct {
	seq   uint64
	paths []string
	err   error
}

type deleteProgressMsg struct {
	done         bool
	err          error
	count        int64
	path         string
	removedPaths []string
	logWarning   string // set when the audit log could not be written
}

type model struct {
	scanState           scanState
	scanTransient       bool // scanState != scanComplete because of a transient failure
	path                string
	history             []historyEntry
	entries             []dirEntry
	largeFiles          []fileEntry
	selected            int
	offset              int
	status              string
	scanErr             string
	totalSize           int64
	scanning            bool
	spinner             int
	tickRunning         bool // one tickCmd loop is already re-arming itself
	filesScanned        *int64
	dirsScanned         *int64
	bytesScanned        *int64
	currentPath         *atomic.Value
	showLargeFiles      bool
	isOverview          bool
	deleteConfirm       bool
	deleteTarget        *dirEntry
	deleting            bool
	deleteCount         *int64
	deleteNotice        string
	copyNotice          string
	copySeq             uint64
	cache               map[string]historyEntry
	cacheClock          uint64
	largeSelected       int
	largeOffset         int
	overviewSizeCache   map[string]int64
	oldDownloadsSize    map[string]int64 // Old Downloads' 90-day size, never the whole folder's
	partialOverviewSize map[string]int64 // Sizes missing only folders the terminal may not read
	overviewScanning    bool
	prefetch            *overviewPrefetch
	overviewScanningSet map[string]*scanPublication // Track active measurements by identity
	cachePublications   map[string]*scanPublication
	width               int             // Terminal width
	height              int             // Terminal height
	multiSelected       map[string]bool // Track multi-selected items by path (safer than index)
	largeMultiSelected  map[string]bool // Track multi-selected large files by path (safer than index)
	totalFiles          int64           // Total files found in current/last scan
	lastTotalFiles      int64           // Total files from previous scan (for progress bar)
	diskFree            int64           // Free disk space for the analyzed volume
	localSnapshotCount  int             // Read-only local snapshot count for overview context
	localSnapshotFresh  bool            // False after the latest matching probe failed
	snapshotProbeID     int64
	snapshotRunner      localSnapshotCommandRunner
	viewNeedsRefresh    bool
	// Top-files (T) view incremental filter. largeFilesAll is the full,
	// size-ranked list; largeFiles is the view actually rendered and acted on,
	// which equals largeFilesAll when no filter is set and the matching subset
	// otherwise. largeFiltering is true only while the user is typing a query.
	largeFilesAll  []fileEntry
	largeFilter    string
	largeFiltering bool
	// Directory (drill-down) view incremental filter, mirroring the Top-files
	// one. entriesAll is the full non-empty entry list; entries is the rendered,
	// possibly filtered view. Disabled in overview mode.
	entriesAll          []dirEntry
	entryFilter         string
	entryFiltering      bool
	liveScanID          int64
	liveScanCancel      context.CancelFunc
	liveScanEvents      <-chan liveScanEventMsg
	liveScanningPaths   map[string]bool
	liveEntryIndex      map[string]int
	liveEntriesDirty    bool
	liveScanStatusPath  string
	liveScanStatus      string
	autoSortLiveEntries bool
	liveSortMode        liveSortMode
	simulators          map[string]simulatorInfo
	simulatorProbeID    uint64
	simulatorCancel     context.CancelFunc
}

func (m model) inOverviewMode() bool {
	return m.isOverview && m.path == "/"
}

func entryScanState(entries []dirEntry) scanState {
	for _, entry := range entries {
		if entry.Size < 0 || entry.State != scanComplete {
			return scanPartial
		}
	}
	return scanComplete
}

// selectedEntryMeasurement is shared by selection feedback and confirmation.
func (m model) selectedEntryMeasurement() (int64, scanState) {
	var size int64
	state := scanComplete
	for _, entry := range m.entries {
		if !m.multiSelected[entry.Path] {
			continue
		}
		size += max(entry.Size, 0)
		if entry.Size < 0 || entry.State != scanComplete {
			state = scanPartial
		}
	}
	return size, state
}

func (m *model) hydrateOverviewEntries() {
	m.entries = createOverviewEntries()
	if m.overviewSizeCache == nil {
		m.overviewSizeCache = make(map[string]int64)
	}
	for i := range m.entries {
		path := m.entries[i].Path
		if size, ok := m.measuredOverviewSize(path); ok {
			m.entries[i].Size = size
			continue
		}
		if isOldDownloadsOverviewPath(path) {
			continue
		}
		if size, state, err := loadOverviewCachedMeasurement(path); err == nil {
			m.entries[i].Size = size
			m.entries[i].State = state
			// The in-memory map holds sizes only, so it keeps complete ones.
			if state == scanComplete {
				m.overviewSizeCache[path] = size
			}
		}
	}
	m.totalSize = overviewTotalSize(m.entries)
	m.scanState = entryScanState(m.entries)
	m.scanTransient = false
	m.ensureVisibleOverviewSelection()
}

func (m *model) measuredOverviewSize(path string) (int64, bool) {
	// Browsing Downloads puts the whole folder's size in overviewSizeCache,
	// so the age-filtered size has a map of its own.
	sizes := m.overviewSizeCache
	if isOldDownloadsOverviewPath(path) {
		sizes = m.oldDownloadsSize
	}
	size, ok := sizes[path]
	return size, ok
}

// fillMeasuredOverviewRows gives pending rows the sizes that arrived while a
// folder was open. A delete drops the sizes it changed, so those rows stay
// pending.
func (m *model) fillMeasuredOverviewRows() {
	for i := range m.entries {
		entry := &m.entries[i]
		if entry.Size >= 0 {
			continue
		}
		if size, ok := m.measuredOverviewSize(entry.Path); ok {
			entry.Size = size
			entry.State = scanComplete
		} else if size, ok := m.partialOverviewSize[entry.Path]; ok && !currentConsentGate().granted {
			// Once access is granted the row stays pending and is measured again.
			entry.Size = size
			entry.State = scanPartial
		}
	}
}

func (m *model) sortOverviewEntriesBySize() {
	selectedPath := ""
	if m.selected > 0 {
		selectedPath = m.selectedEntryPath()
	}
	sortDirEntriesBySize(m.entries)
	if selectedPath != "" {
		m.selectEntryPath(selectedPath)
	}
	m.ensureVisibleOverviewSelection()
}

// ensureVisibleOverviewSelection moves overview selection onto a rendered row
// when at least one non-hidden entry exists.
func (m *model) ensureVisibleOverviewSelection() {
	if !m.inOverviewMode() || len(m.entries) == 0 {
		return
	}
	if m.selected >= 0 && m.selected < len(m.entries) && !m.entries[m.selected].hiddenWhenEmpty() {
		return
	}
	for i := range m.entries {
		if !m.entries[i].hiddenWhenEmpty() {
			m.selected = i
			return
		}
	}
}

func scrollMargin(viewport int) int {
	return min(max(viewport, 0)/4, 4)
}

func adjustScrollOffset(offset, selected, count, viewport int) int {
	if count <= 0 || viewport <= 0 {
		return 0
	}
	maxOffset := max(count-viewport, 0)
	offset = min(max(offset, 0), maxOffset)
	margin := scrollMargin(viewport)
	if top := selected - margin; offset > top {
		offset = max(top, 0)
	}
	if bottom := selected - viewport + 1 + margin; offset < bottom {
		offset = min(bottom, maxOffset)
	}
	return offset
}

func (m *model) moveEntrySelection(delta int) {
	if len(m.entries) == 0 || (delta != -1 && delta != 1) {
		return
	}
	// Only the overview hides empty rows; a directory listing renders every
	// entry, zero-byte files included, so the cursor visits each one.
	next := m.selected + delta
	for m.inOverviewMode() && next >= 0 && next < len(m.entries) && m.entries[next].hiddenWhenEmpty() {
		next += delta
	}
	if next < 0 || next >= len(m.entries) {
		return
	}
	m.noteLiveCursorMove()
	m.selected = next
	if !m.inOverviewMode() {
		m.offset = adjustScrollOffset(m.offset, m.selected, len(m.entries), m.listViewport(false))
	}
}

func (m *model) getScanProgress() (files, dirs, bytes int64) {
	if m.filesScanned != nil {
		files = atomic.LoadInt64(m.filesScanned)
	}
	if m.dirsScanned != nil {
		dirs = atomic.LoadInt64(m.dirsScanned)
	}
	if m.bytesScanned != nil {
		bytes = atomic.LoadInt64(m.bytesScanned)
	}
	return
}

func (m *model) clampEntrySelection() {
	if len(m.entries) == 0 {
		m.selected = 0
		m.offset = 0
		return
	}
	if m.selected >= len(m.entries) {
		m.selected = len(m.entries) - 1
	}
	if m.selected < 0 {
		m.selected = 0
	}
	if m.inOverviewMode() {
		m.offset = 0
		return
	}
	m.offset = adjustScrollOffset(m.offset, m.selected, len(m.entries), m.listViewport(false))
}

func (m *model) clampLargeSelection() {
	if len(m.largeFiles) == 0 {
		m.largeSelected = 0
		m.largeOffset = 0
		return
	}
	if m.largeSelected >= len(m.largeFiles) {
		m.largeSelected = len(m.largeFiles) - 1
	}
	if m.largeSelected < 0 {
		m.largeSelected = 0
	}
	m.largeOffset = adjustScrollOffset(m.largeOffset, m.largeSelected, len(m.largeFiles), m.listViewport(true))
}

// selectedPathSizes returns the sizes the view showed for paths, which is
// what the audit log records for each Trash move.
func (m model) selectedPathSizes(paths []string) map[string]int64 {
	sizes := make(map[string]int64, len(paths))
	wanted := make(map[string]bool, len(paths))
	for _, path := range paths {
		wanted[path] = true
	}
	for _, entry := range m.entriesAll {
		if wanted[entry.Path] && entry.Size > 0 {
			sizes[entry.Path] = entry.Size
		}
	}
	for _, file := range m.largeFilesAll {
		if wanted[file.Path] && file.Size > 0 {
			sizes[file.Path] = file.Size
		}
	}
	return sizes
}

func (m *model) removePathFromView(path string) {
	if path == "" {
		return
	}

	var removedSize int64
	for _, entry := range m.entriesAll {
		if entry.Path == path {
			if entry.Size > 0 {
				removedSize = entry.Size
			}
			break
		}
	}

	// A row removed above the cursor moves the rows below it up by one.
	if i := slices.IndexFunc(m.entries, func(entry dirEntry) bool { return entry.Path == path }); i >= 0 && i < m.selected {
		m.selected--
	}
	if i := slices.IndexFunc(m.largeFiles, func(file fileEntry) bool { return file.Path == path }); i >= 0 && i < m.largeSelected {
		m.largeSelected--
	}

	// Trim the backing lists once, then rebuild each view from them. Removing
	// directly from both a backing list and its (possibly aliased) view would
	// shift the shared array twice and corrupt it; rebuilding via the filters
	// keeps the view, the query, and the selection consistent.
	m.entriesAll = removeByPath(m.entriesAll, path, dirEntryPath)
	m.liveEntryIndex = nil
	m.largeFilesAll = removeByPath(m.largeFilesAll, path, fileEntryPath)

	if removedSize > 0 {
		if removedSize > m.totalSize {
			m.totalSize = 0
		} else {
			m.totalSize -= removedSize
		}
	}

	m.applyEntryFilter()
	m.applyLargeFilter()
}

// pathIsWithin reports whether path is root or lies below it. A bare
// root+"/" prefix never matches for the overview, whose path is "/": the
// prefix becomes "//".
func pathIsWithin(path, root string) bool {
	if path == root {
		return true
	}
	prefix := root
	if !strings.HasSuffix(prefix, "/") {
		prefix += "/"
	}
	return strings.HasPrefix(path, prefix)
}

// pathTouchesRemoved reports whether a delete changed what path measures: it
// contains a removed path, or was itself inside one.
func pathTouchesRemoved(path string, removedPaths []string) bool {
	return slices.ContainsFunc(removedPaths, func(removed string) bool {
		return pathIsWithin(removed, path) || pathIsWithin(path, removed)
	})
}

// markRemovedOverviewRowsPending resets the overview rows a delete changed to
// pending so they are measured again instead of restored.
func markRemovedOverviewRowsPending(entries []dirEntry, removedPaths []string) {
	for i := range entries {
		if pathTouchesRemoved(entries[i].Path, removedPaths) {
			entries[i].Size = -1
			entries[i].State = scanComplete
		}
	}
}

func fileEntryName(f fileEntry) string { return f.Name }
func fileEntryPath(f fileEntry) string { return f.Path }
func dirEntryPath(e dirEntry) string   { return e.Path }

// macOS can return a decomposed accent where the keyboard types one rune.
// Compose before lowercasing (İ and I + combining dot) and keep the
// original path for navigation and file operations.
func filterText(s string) string {
	return strings.ToLower(norm.NFC.String(s))
}

// filterByQuery returns the items matching query, or the original slice
// unchanged when the query is empty. nameOf/pathOf project the fields matched.
func filterByQuery[T any](all []T, query string, nameOf, pathOf func(T) string) []T {
	if query == "" {
		return all
	}
	needle := filterText(query)
	home := resolveDisplayHome()
	singleComponent := !strings.Contains(needle, "/")
	var lastPath string
	var pathMatches bool
	out := make([]T, 0, min(len(all), 64))
	for _, item := range all {
		name := nameOf(item)
		if strings.Contains(filterText(name), needle) {
			out = append(out, item)
			continue
		}

		// A query without a slash can't span components. When we've
		// already checked the basename, normalize the parent once for
		// adjacent siblings. Keep the full path for aliases and ~ itself.
		path := pathOf(item)
		if singleComponent && path != home {
			if dir, base := filepath.Split(path); base == name {
				path = dir
			}
		}
		if path != lastPath {
			lastPath = path
			pathMatches = strings.Contains(filterText(displayPathWithHome(path, home)), needle)
		}
		if pathMatches {
			out = append(out, item)
		}
	}
	return out
}

// removeByPath drops the first item whose projected path equals path.
func removeByPath[T any](items []T, path string, pathOf func(T) string) []T {
	for i := range items {
		if pathOf(items[i]) == path {
			return append(items[:i], items[i+1:]...)
		}
	}
	return items
}

// applyLargeFilter rebuilds the rendered Top-files view from largeFilesAll
// using the current query. An empty query restores the full list.
func (m *model) applyLargeFilter() {
	m.largeFiles = filterByQuery(m.largeFilesAll, m.largeFilter, fileEntryName, fileEntryPath)
	m.clampLargeSelection()
}

// resetLargeFilter clears any active Top-files filter and restores the full
// list. Callers that leave the Top-files view use this so the next visit and
// the per-path navigation state start clean.
func (m *model) resetLargeFilter() {
	m.largeFilter = ""
	m.largeFiltering = false
	if m.largeFilesAll != nil {
		m.largeFiles = m.largeFilesAll
	}
}

// applyEntryFilter rebuilds the rendered directory view from entriesAll using
// the current query. The directory view is the drill-down list (m.entries) in
// non-overview mode.
func (m *model) applyEntryFilter() {
	m.entries = filterByQuery(m.entriesAll, m.entryFilter, m.entryDisplayName, dirEntryPath)
	m.clampEntrySelection()
}

// resetEntryFilter clears any active directory filter and restores the full
// entry list.
func (m *model) resetEntryFilter() {
	m.entryFilter = ""
	m.entryFiltering = false
	if m.entriesAll != nil {
		m.entries = m.entriesAll
	}
}

// putCache stores a directory snapshot in the in-memory session cache and
// evicts the least-recently-used unpinned entries when the cap is exceeded.
func (m *model) putCache(path string, entry historyEntry) {
	if path == "" {
		return
	}
	if m.cache == nil {
		m.cache = make(map[string]historyEntry)
	}
	m.cacheClock++
	entry.lastAccess = m.cacheClock
	m.cache[path] = entry
	m.evictCacheIfNeeded()
}

// getCache returns a cached directory snapshot and updates its LRU recency.
func (m *model) getCache(path string) (historyEntry, bool) {
	if m.cache == nil {
		return historyEntry{}, false
	}
	entry, ok := m.cache[path]
	if !ok {
		return historyEntry{}, false
	}
	m.cacheClock++
	entry.lastAccess = m.cacheClock
	m.cache[path] = entry
	return entry, true
}

// evictCacheIfNeeded drops the least-recently-used non-pinned cache entries
// until len(m.cache) <= maxInMemoryCacheEntries. The current directory and all
// paths on the navigation history stack stay pinned.
func (m *model) evictCacheIfNeeded() {
	if len(m.cache) <= maxInMemoryCacheEntries {
		return
	}
	pinned := make(map[string]struct{}, len(m.history)+1)
	if m.path != "" {
		pinned[m.path] = struct{}{}
	}
	for _, h := range m.history {
		if h.Path != "" {
			pinned[h.Path] = struct{}{}
		}
	}
	for len(m.cache) > maxInMemoryCacheEntries {
		var victim string
		var oldest uint64
		found := false
		for path, entry := range m.cache {
			if _, isPinned := pinned[path]; isPinned {
				continue
			}
			if !found || entry.lastAccess < oldest || (entry.lastAccess == oldest && path < victim) {
				victim = path
				oldest = entry.lastAccess
				found = true
			}
		}
		if !found {
			break
		}
		delete(m.cache, victim)
	}
}
