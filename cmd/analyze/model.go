package main

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/text/unicode/norm"
)

// scanState describes measurement coverage, not an atomic filesystem
// snapshot. The zero value represents a complete measurement.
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

// isPermissionFailure reports a denial that repeats on every scan until access
// changes. Everything else (timeouts, cancellation, vanished files, I/O
// errors) may clear on the next attempt.
func isPermissionFailure(err error) bool {
	return err != nil && errors.Is(err, fs.ErrPermission)
}

func isTransientFailure(err error) bool {
	return err != nil && !isPermissionFailure(err)
}

type dirEntry struct {
	State           scanState
	Name            string
	Path            string
	Size            int64
	DedupedHardlink bool
	IsDir           bool
	LastAccess      time.Time
}

type fileEntry struct {
	Name string
	Path string
	Size int64
}

type scanResult struct {
	directory  fs.FileInfo
	State      scanState
	Entries    []dirEntry
	LargeFiles []fileEntry
	TotalSize  int64
	TotalFiles int64
	// This flag keeps a zero-byte directory visible when its own subtree has duplicate links.
	containsDedupedHardlink bool
	// transientFailure is true when some coverage was lost to a failure that
	// may not recur (see isPermissionFailure). Such a result is refreshed on
	// the next visit instead of being reused.
	transientFailure bool
}

func (r scanResult) reusable() bool {
	return r.State == scanComplete || (r.State == scanPartial && !r.transientFailure)
}

type historyEntry struct {
	directory     fs.FileInfo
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

type liveScanStartMsg struct {
	directory     fs.FileInfo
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

type overviewSizeMsg struct {
	publication *scanPublication
	Path        string
	Index       int
	Size        int64
	Err         error
}

type initializeMsg struct{}

type tickMsg time.Time

type deleteProgressMsg struct {
	done         bool
	err          error
	count        int64
	path         string
	removedPaths []string
}

type model struct {
	directory           fs.FileInfo
	scanState           scanState
	scanTransient       bool // scanState != scanComplete because of a transient failure
	path                string
	history             []historyEntry
	entries             []dirEntry
	largeFiles          []fileEntry
	selected            int
	offset              int
	status              string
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
	deleteNotice        string
	deleteConfirm       bool
	deleteTarget        *dirEntry
	deletePaths         []string // Exact rows shown for confirmation, in listing order.
	deleting            bool
	deleteCount         *int64
	cache               map[string]historyEntry
	cacheClock          uint64
	largeSelected       int
	largeOffset         int
	overviewSizeCache   map[string]int64
	overviewScanning    bool
	overviewScanningSet map[string]*scanPublication // Track active measurements by identity
	width               int                         // Terminal width
	height              int                         // Terminal height
	multiSelected       map[string]bool             // Track multi-selected items by path (safer than index)
	largeMultiSelected  map[string]bool             // Track multi-selected large files by path (safer than index)
	totalFiles          int64                       // Total files found in current/last scan
	lastTotalFiles      int64                       // Total files from previous scan (for progress bar)
	diskFree            int64                       // Free disk space shown on the overview header
	viewNeedsRefresh    bool
	// Top-files (T) view incremental filter. largeFilesAll is the full,
	// size-ranked list; largeFiles is the view actually rendered and acted on.
	largeFilesAll  []fileEntry
	largeFilter    string
	largeFiltering bool
	// Directory (drill-down) view incremental filter, mirroring the Top-files
	// one. Disabled in overview mode.
	entriesAll          []dirEntry
	entryFilter         string
	entryFiltering      bool
	liveScanID          int64
	liveScanCancel      context.CancelFunc
	liveScanEvents      <-chan liveScanEventMsg
	liveScanningPaths   map[string]bool
	liveEntryIndex      map[string]int
	liveEntriesDirty    bool
	autoSortLiveEntries bool
	liveSortMode        liveSortMode
}

func (m model) inOverviewMode() bool {
	return m.isOverview && m.path == overviewPath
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
		if size, ok := m.overviewSizeCache[m.entries[i].Path]; ok {
			m.entries[i].Size = size
		}
	}
	m.totalSize = overviewTotalSize(m.entries)
	m.scanState = entryScanState(m.entries)
	m.scanTransient = false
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
		if size, ok := m.overviewSizeCache[entry.Path]; ok {
			entry.Size = size
			entry.State = scanComplete
		}
	}
}

func (m *model) sortOverviewEntriesBySize() {
	selectedPath := ""
	if m.selected > 0 {
		selectedPath = m.selectedEntryPath()
	}
	sort.SliceStable(m.entries, func(i, j int) bool {
		return m.entries[i].Size > m.entries[j].Size
	})
	if selectedPath != "" {
		m.selectEntryPath(selectedPath)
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
	next := m.selected + delta
	for m.inOverviewMode() && next >= 0 && next < len(m.entries) && m.entries[next].Size == 0 && m.entries[next].State == scanComplete {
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
	// shift the shared array twice and corrupt it.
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

// pathIsWithin reports whether path is root or lies below it. Windows paths
// are case-insensitive, and the overview contains every path.
func pathIsWithin(path, root string) bool {
	if root == overviewPath {
		return true
	}
	if strings.EqualFold(path, root) {
		return true
	}
	prefix := root
	if !strings.HasSuffix(prefix, string(filepath.Separator)) {
		prefix += string(filepath.Separator)
	}
	return len(path) > len(prefix) && strings.EqualFold(path[:len(prefix)], prefix)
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
func dirEntryName(e dirEntry) string   { return e.Name }
func dirEntryPath(e dirEntry) string   { return e.Path }

// Compose before lowercasing so İ and I + combining dot match.
// Only normalize comparison text, keeping the original paths for actions.
func filterText(s string) string {
	return strings.ToLower(norm.NFC.String(s))
}

// filterByQuery returns the items matching query, or the original slice
// unchanged when the query is empty.
func filterByQuery[T any](all []T, query string, nameOf, pathOf func(T) string) []T {
	if query == "" {
		return all
	}
	needle := filterText(query)
	singleComponent := !strings.ContainsAny(needle, `\/`)
	var lastPath string
	var pathMatches bool
	out := make([]T, 0, len(all))
	for _, item := range all {
		name := nameOf(item)
		if strings.Contains(filterText(name), needle) {
			out = append(out, item)
			continue
		}

		// A single component cannot span a separator. Once the name was
		// checked, siblings can share the match for their displayed parent.
		path := displayPath(pathOf(item))
		if singleComponent {
			if i := strings.LastIndexAny(path, `\/`); i >= 0 && path[i+1:] == name {
				path = path[:i]
			}
		}
		if path != lastPath {
			lastPath = path
			pathMatches = strings.Contains(filterText(path), needle)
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

func (m *model) applyLargeFilter() {
	m.largeFiles = filterByQuery(m.largeFilesAll, m.largeFilter, fileEntryName, fileEntryPath)
	m.clampLargeSelection()
}

func (m *model) resetLargeFilter() {
	m.largeFilter = ""
	m.largeFiltering = false
	if m.largeFilesAll != nil {
		m.largeFiles = m.largeFilesAll
	}
}

func (m *model) applyEntryFilter() {
	m.entries = filterByQuery(m.entriesAll, m.entryFilter, dirEntryName, dirEntryPath)
	m.clampEntrySelection()
}

func (m *model) resetEntryFilter() {
	m.entryFilter = ""
	m.entryFiltering = false
	if m.entriesAll != nil {
		m.entries = m.entriesAll
	}
}

// Stat the open directory before enumeration. On Windows a path-based
// os.Stat can defer looking up the file ID until SameFile, by which time
// both paths could already refer to the replacement.
func scanDirectoryInfo(path string) fs.FileInfo {
	dir, err := os.Open(path)
	if err != nil {
		return nil
	}
	info, err := dir.Stat()
	if closeErr := dir.Close(); err != nil || closeErr != nil || !info.IsDir() {
		return nil
	}
	return info
}

func (entry historyEntry) directoryState() (same, unchanged bool) {
	current := scanDirectoryInfo(entry.Path)
	if entry.directory == nil || current == nil || !os.SameFile(entry.directory, current) {
		return false, false
	}
	return true, entry.directory.ModTime().Equal(current.ModTime())
}

func snapshotFromModel(m model) historyEntry {
	return historyEntry{
		directory:     m.directory,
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
		if entry.Size > 0 || entry.State != scanComplete || entry.DedupedHardlink {
			filtered = append(filtered, entry)
		}
	}
	return filtered
}

func historyEntryFromScanResult(path string, result scanResult, previous historyEntry, needsRefresh bool) historyEntry {
	return historyEntry{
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
		NeedsRefresh:  needsRefresh || !result.reusable(),
		IsOverview:    previous.IsOverview,
	}
}

// invalidateCacheTree drops every in-memory result at or below path, so a
// refresh cannot be answered from a stale child result.
func (m *model) invalidateCacheTree(path string) {
	for cached := range m.cache {
		if pathIsWithin(cached, path) {
			delete(m.cache, cached)
		}
	}
	for cached := range m.overviewSizeCache {
		if pathIsWithin(cached, path) || pathIsWithin(path, cached) {
			delete(m.overviewSizeCache, cached)
		}
	}
}

func nextPendingOverviewIndex(entries []dirEntry) int {
	for i, entry := range entries {
		if entry.Size < 0 {
			return i
		}
	}
	return -1
}

func hasPendingOverviewEntries(entries []dirEntry) bool {
	return nextPendingOverviewIndex(entries) >= 0
}

func newModel(path string, isOverview bool) model {
	var filesScanned, dirsScanned, bytesScanned int64
	currentPath := &atomic.Value{}
	currentPath.Store("")

	freeRoot := path
	if isOverview {
		freeRoot = systemDriveRoot()
	}

	m := model{
		path:                path,
		selected:            0,
		status:              "Preparing scan...",
		diskFree:            volumeFreeBytes(freeRoot),
		scanning:            !isOverview,
		filesScanned:        &filesScanned,
		dirsScanned:         &dirsScanned,
		bytesScanned:        &bytesScanned,
		currentPath:         currentPath,
		isOverview:          isOverview,
		cache:               make(map[string]historyEntry),
		overviewSizeCache:   make(map[string]int64),
		overviewScanningSet: make(map[string]*scanPublication),
		multiSelected:       make(map[string]bool),
		largeMultiSelected:  make(map[string]bool),
		liveSortMode:        liveSortFreezeOnMove,
	}

	if isOverview {
		m.scanning = false
		m.hydrateOverviewEntries()
		if hasPendingOverviewEntries(m.entries) {
			m.overviewScanning = true
			m.status = "Checking system folders..."
		} else {
			m.status = "Ready"
		}
	}
	return m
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
