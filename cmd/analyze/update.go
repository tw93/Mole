//go:build darwin

package main

import (
	"context"
	"fmt"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	tea "charm.land/bubbletea/v2"
)

// Prefetch uses the overview's normal requests, separate from the directory
// cache writer. Back can keep their progress, including the filtered Home and
// Library measurements that a full directory listing cannot supply.
func newOverviewPrefetch(entries []dirEntry) *overviewPrefetch {
	var paths []string
	for _, entry := range entries {
		if isOldDownloadsOverviewPath(entry.Path) {
			continue
		}
		if size, err := loadStoredOverviewSize(entry.Path); err == nil && size > 0 {
			continue
		}
		paths = append(paths, entry.Path)
	}
	if len(paths) == 0 {
		return nil
	}
	ctx, cancel := context.WithCancel(context.Background())
	return &overviewPrefetch{paths: paths, ctx: ctx, timer: time.AfterFunc(30*time.Second, cancel)}
}

func (m *model) refillPrefetch() tea.Cmd {
	p := m.prefetch
	if p == nil || p.ctx.Err() != nil {
		return nil
	}
	var cmds []tea.Cmd
	for len(p.paths) > 0 && len(m.overviewScanningSet) < maxConcurrentOverview {
		path := p.paths[0]
		p.paths = p.paths[1:]
		if m.overviewScanningSet[path] == nil && m.overviewSizeCache[path] == 0 {
			cmds = append(cmds, m.startOverviewScan(p.ctx, path, -1))
		}
	}
	return tea.Batch(cmds...)
}

func (m *model) startOverviewScan(parent context.Context, path string, index int) tea.Cmd {
	ctx, cancel := context.WithCancel(parent)
	publication := newScanPublication(ctx, cancel)
	if m.overviewScanningSet == nil {
		m.overviewScanningSet = make(map[string]*scanPublication)
	}
	m.overviewScanningSet[path] = publication
	return scanOverviewPathCmd(path, index, publication)
}

func (m *model) scheduleOverviewScans() tea.Cmd {
	if !m.inOverviewMode() {
		return nil
	}
	availableSlots := maxConcurrentOverview - len(m.overviewScanningSet)
	if availableSlots <= 0 {
		m.overviewScanning = true
		return nil
	}

	var pendingIndices []int
	for i, entry := range m.entries {
		if entry.Size < 0 && m.overviewScanningSet[entry.Path] == nil {
			pendingIndices = append(pendingIndices, i)
			if len(pendingIndices) >= availableSlots {
				break
			}
		}
	}

	if len(pendingIndices) == 0 {
		m.overviewScanning = len(m.overviewScanningSet) > 0
		if !hasPendingOverviewEntries(m.entries) {
			m.sortOverviewEntriesBySize()
			m.status = "Ready"
		}
		return nil
	}

	var cmds []tea.Cmd
	for _, idx := range pendingIndices {
		entry := m.entries[idx]
		cmds = append(cmds, m.startOverviewScan(context.Background(), entry.Path, idx))
	}

	m.overviewScanning = true
	remaining := 0
	for _, e := range m.entries {
		if e.Size < 0 {
			remaining++
		}
	}
	if len(pendingIndices) > 0 {
		firstEntry := m.entries[pendingIndices[0]]
		if len(pendingIndices) == 1 {
			m.status = fmt.Sprintf("Scanning %s..., %d left", firstEntry.Name, remaining)
		} else {
			m.status = fmt.Sprintf("Scanning %d directories..., %d left", len(pendingIndices), remaining)
		}
	}

	cmds = append(cmds, m.startTick())
	return tea.Batch(cmds...)
}

func (m model) Init() tea.Cmd {
	// Init receives a copy. Start work through Update so the running model
	// retains the tick guard before any scan completion can refill the queue.
	return func() tea.Msg {
		return initializeMsg{}
	}
}

func (m *model) newLiveScanRequest() (int64, *scanPublication) {
	m.cancelLiveScan()
	id := nextLiveScanID.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	publication := newScanPublication(ctx, cancel)
	// Reserve identity before dispatch, including cache reads and commands
	// that have not begun enumerating yet.
	m.liveScanID = id
	m.liveScanCancel = publication.cancel
	return id, publication
}

func (m *model) scanCmd(path string) tea.Cmd {
	id, publication := m.newLiveScanRequest()
	return func() tea.Msg {
		if err := publication.ctx.Err(); err != nil {
			return liveScanStartMsg{id: id, path: path, err: err}
		}
		if cached, err := loadCacheFromDisk(path); err == nil {
			result := scanResult{
				directory:              directoryVersion{directoryIdentity: cached.DirectoryID, ModTime: cached.ModTime},
				State:                  cached.State,
				Entries:                cached.Entries,
				LargeFiles:             cached.LargeFiles,
				TotalSize:              cached.TotalSize,
				TotalFiles:             cached.TotalFiles,
				hasOverviewIgnoredDirs: cached.HasOverviewIgnoredDirs,
			}
			if cached.NeedsRefresh {
				return scanResultMsg{id: id, path: path, result: result, err: nil, stale: true}
			}
			return scanResultMsg{id: id, path: path, result: result, err: nil}
		}

		if stale, err := loadStaleCacheFromDisk(path); err == nil {
			result := scanResult{
				directory:  directoryVersion{directoryIdentity: stale.DirectoryID, ModTime: stale.ModTime},
				State:      stale.State,
				Entries:    stale.Entries,
				LargeFiles: stale.LargeFiles,
				TotalSize:  stale.TotalSize,
				TotalFiles: stale.TotalFiles,
			}
			return scanResultMsg{id: id, path: path, result: result, err: nil, stale: true}
		}

		return startLiveScanCmd(id, path, publication, m.filesScanned, m.dirsScanned, m.bytesScanned, m.currentPath, scanCacheReuse)()
	}
}

func (m *model) scanFreshCmd(path string) tea.Cmd {
	id, publication := m.newLiveScanRequest()
	return startLiveScanCmd(id, path, publication, m.filesScanned, m.dirsScanned, m.bytesScanned, m.currentPath, scanCacheReuse)
}

func (m *model) scanBypassingCacheCmd(path string) tea.Cmd {
	id, publication := m.newLiveScanRequest()
	return startLiveScanCmd(id, path, publication, m.filesScanned, m.dirsScanned, m.bytesScanned, m.currentPath, scanCacheBypass)
}

func tickCmd() tea.Cmd {
	return tea.Tick(uiTickInterval, func(t time.Time) tea.Msg {
		return tickMsg(t)
	})
}

// startTick arms the animation loop only when none is running. Each loop
// re-arms itself while work remains, so a second one would double the
// spinner speed. Every scan, navigation, and deletion entry point shares
// this guard, including overview refills before the first tick arrives.
func (m *model) startTick() tea.Cmd {
	if m.tickRunning {
		return nil
	}
	m.tickRunning = true
	return tickCmd()
}

func (m *model) cancelLiveScan() {
	if m.liveScanCancel != nil {
		m.liveScanCancel()
	}
	m.liveScanID = 0
	m.liveScanCancel = nil
	m.liveScanEvents = nil
	m.liveScanningPaths = nil
	m.liveEntryIndex = nil
	m.liveEntriesDirty = false
	m.autoSortLiveEntries = false
}

func (m model) isCurrentLiveScan(id int64, path string) bool {
	return id != 0 && id == m.liveScanID && path == m.path && m.liveScanEvents != nil
}

func (m *model) noteLiveCursorMove() {
	if m.scanning && !m.showLargeFiles && m.liveSortMode == liveSortFreezeOnMove {
		m.autoSortLiveEntries = false
	}
}

// Bubble Tea builds a view after every update. Apply ready events in order
// without waiting for more, and yield regularly so keys and ticks get a turn.
func (m model) updateLiveScan(msg liveScanEventMsg) (tea.Model, tea.Cmd) {
	const batchLimit = 32
	for n := 1; ; n++ {
		if !m.isCurrentLiveScan(msg.id, msg.path) {
			return m, nil
		}
		switch msg.kind {
		case liveScanChildProgress:
			m.applyLiveChildProgress(msg.entry)
		case liveScanChildDone:
			m.applyLiveChildUpdate(msg.entry, msg.result)
		case liveScanComplete:
			m.finishLiveScan(msg.result)
			return m, nil
		case liveScanFailed:
			m.applyLiveChildUpdate(msg.entry, scanResult{State: scanUnavailable})
			// End the batch before another child overwrites the failure status.
			m.status = fmt.Sprintf("Scan failed: %v", msg.err)
			return m, waitLiveScanEventCmd(m.liveScanEvents)
		default:
			return m, waitLiveScanEventCmd(m.liveScanEvents)
		}
		if n == batchLimit {
			return m, waitLiveScanEventCmd(m.liveScanEvents)
		}
		select {
		case next, ok := <-m.liveScanEvents:
			if !ok {
				return m, nil
			}
			msg = next
		default:
			return m, waitLiveScanEventCmd(m.liveScanEvents)
		}
	}
}

func (m *model) applyLiveChildProgress(entry dirEntry) {
	m.applyLiveChildSize(entry, false, scanResult{})
}

func (m *model) applyLiveChildUpdate(entry dirEntry, result scanResult) {
	m.applyLiveChildSize(entry, true, result)
}

func (m *model) ensureLiveEntryBacking() {
	if m.entriesAll == nil {
		m.entriesAll = slices.Clone(m.entries)
	}
}

func (m *model) applyLiveChildSize(entry dirEntry, complete bool, result scanResult) {
	if complete && entry.State != scanComplete {
		m.scanState = scanPartial
	}
	if complete && m.liveScanningPaths != nil {
		delete(m.liveScanningPaths, entry.Path)
	}

	m.ensureLiveEntryBacking()
	if m.liveEntryIndex == nil {
		m.liveEntryIndex = make(map[string]int, len(m.entriesAll))
		for i := range m.entriesAll {
			m.liveEntryIndex[m.entriesAll[i].Path] = i
		}
	}
	previousSize := int64(-1)
	if i, found := m.liveEntryIndex[entry.Path]; found {
		previousSize = m.entriesAll[i].Size
		m.entriesAll[i] = entry
	} else {
		m.liveEntryIndex[entry.Path] = len(m.entriesAll)
		m.entriesAll = append(m.entriesAll, entry)
	}
	// The unfiltered view shares the backing rows, including after append.
	if m.entryFilter == "" {
		m.entries = m.entriesAll
	}

	m.totalSize += max(entry.Size, 0) - max(previousSize, 0)

	if complete && result.TotalFiles > 0 {
		m.totalFiles += result.TotalFiles
	}
	if complete && (len(result.Entries) > 0 || len(result.LargeFiles) > 0 || result.TotalSize > 0 || result.TotalFiles > 0) {
		childResult := result
		childResult.Entries = filterNonEmptyEntries(result.Entries)
		m.putCache(entry.Path, historyEntryFromScanResult(entry.Path, childResult, m.cache[entry.Path], true))
	}
	// Account for every result immediately; reorder and rebuild filtered rows
	// once per existing display tick, rather than once per child event.
	m.liveEntriesDirty = true
	m.clampEntrySelection()
	if m.liveScanStatus == "" || m.liveScanStatusPath != m.path {
		m.liveScanStatusPath = m.path
		m.liveScanStatus = fmt.Sprintf("Scanning %s...", displayPath(m.path))
	}
	m.status = m.liveScanStatus
}

func (m *model) flushLiveEntryUpdates() {
	if !m.liveEntriesDirty {
		return
	}
	m.liveEntriesDirty = false
	if m.autoSortLiveEntries {
		m.sortLiveEntriesForActiveMode()
	} else {
		selectedPath := m.selectedEntryPath()
		m.applyEntryFilter()
		if selectedPath != "" {
			m.selectEntryPath(selectedPath)
		}
	}
}

// applyScanFailure leaves nothing actionable that is not a listing of m.path:
// stale rows, filters, selections, and cached snapshots for m.path are dropped
// so View surfaces the scan error instead of outdated items.
func (m *model) applyScanFailure(err error) {
	m.scanErr = fmt.Sprintf("Scan failed: %v", err)
	m.status = m.scanErr
	m.entriesAll = nil
	m.entries = nil
	m.largeFilesAll = nil
	m.largeFiles = nil
	m.resetEntryFilter()
	m.resetLargeFilter()
	m.totalSize = 0
	m.totalFiles = 0
	m.selected = 0
	m.offset = 0
	m.largeSelected = 0
	m.largeOffset = 0
	m.multiSelected = make(map[string]bool)
	m.largeMultiSelected = make(map[string]bool)
	m.deleteConfirm = false
	m.deleteTarget = nil
	m.viewNeedsRefresh = false
	m.scanTransient = isTransientFailure(err)
	delete(m.cache, m.path)
	m.scanState = scanUnavailable
}

// A complete, unfiltered directory result supersedes its speculative scan.
// Reject a late message as well as canceling the write to disk.
func (m *model) publishDirectorySize(publication *scanPublication) {
	if job := m.overviewScanningSet[m.path]; job != nil {
		job.cancel()
		delete(m.overviewScanningSet, m.path)
	}
	if m.overviewSizeCache == nil {
		m.overviewSizeCache = make(map[string]int64)
	}
	m.overviewSizeCache[m.path] = m.totalSize
	go func(path string, size int64) {
		_ = publication.commit(func() error { return storeOverviewSize(path, size) })
	}(m.path, m.totalSize)
}

func (m *model) finishLiveScan(result scanResult) {
	pinFirstRow := m.liveSortMode == liveSortFreezeOnMove && m.autoSortLiveEntries
	m.scanning = false
	m.scanErr = ""
	m.liveScanID = 0
	m.liveScanCancel = nil
	m.liveScanEvents = nil
	m.liveScanningPaths = nil
	m.liveEntryIndex = nil
	m.liveEntriesDirty = false
	m.autoSortLiveEntries = false

	filteredEntries := filterNonEmptyEntries(result.Entries)
	result.Entries = filteredEntries
	selectedPath := m.selectedEntryPath()
	selectedLargeFile := ""
	if m.largeSelected > 0 && m.largeSelected < len(m.largeFiles) {
		selectedLargeFile = m.largeFiles[m.largeSelected].Path
	}
	m.entriesAll = filteredEntries
	m.largeFilesAll = result.LargeFiles
	m.totalSize = result.TotalSize
	m.scanState = result.State
	m.scanTransient = result.transientFailure
	m.totalFiles = result.TotalFiles
	m.viewNeedsRefresh = false
	m.applyEntryFilter()
	m.applyLargeFilter()
	if pinFirstRow {
		m.selected = 0
		m.offset = 0
	} else if selectedPath != "" {
		m.selectEntryPath(selectedPath)
		if m.selectedEntryPath() != selectedPath {
			m.selected = 0
			m.offset = 0
		}
	}
	if i := slices.IndexFunc(m.largeFiles, func(file fileEntry) bool { return file.Path == selectedLargeFile }); i >= 0 {
		m.largeSelected = i
		m.clampLargeSelection()
	}
	cached := historyEntryFromScanResult(m.path, result, m.cache[m.path], false)
	m.putCache(m.path, cached)
	// The view mutates its backing arrays when rows are removed. The writer
	// shares the immutable history snapshot instead of racing those changes.
	result.Entries = cached.Entries
	result.LargeFiles = cached.LargeFiles
	publication := m.newBackgroundCacheWrite(context.Background(), m.path)
	if result.canPopulateOverviewSize(m.path) {
		m.publishDirectorySize(publication)
	}
	go func(path string, scan scanResult) {
		_ = saveCacheToDiskWithOptions(publication, path, scan, false)
	}(m.path, result)
	m.status = scanSummary(m.totalSize, m.scanState)
}

func (m *model) sortLiveEntriesForActiveMode() {
	m.ensureLiveEntryBacking()
	selectedPath := ""
	if m.liveSortMode == liveSortContinuous {
		selectedPath = m.selectedEntryPath()
	}
	sortDirEntriesBySize(m.entriesAll)
	m.liveEntryIndex = nil
	m.liveEntriesDirty = false
	m.applyEntryFilter()
	if m.liveSortMode == liveSortFreezeOnMove {
		m.selected = 0
		m.offset = 0
		return
	}
	if selectedPath == "" {
		return
	}
	m.selectEntryPath(selectedPath)
}

func (m model) selectedEntryPath() string {
	if len(m.entries) == 0 || m.selected < 0 || m.selected >= len(m.entries) {
		return ""
	}
	return m.entries[m.selected].Path
}

// Only visible rows count, as for Delete: a selection the user cannot see
// must not reach the clipboard.
func (m model) copyTargets() []string {
	var paths []string
	if m.showLargeFiles {
		for _, file := range m.largeFiles {
			if m.largeMultiSelected[file.Path] {
				paths = append(paths, file.Path)
			}
		}
		if len(paths) == 0 && m.largeSelected >= 0 && m.largeSelected < len(m.largeFiles) {
			paths = append(paths, m.largeFiles[m.largeSelected].Path)
		}
		return paths
	}
	for _, entry := range m.entries {
		if m.multiSelected[entry.Path] {
			paths = append(paths, entry.Path)
		}
	}
	if len(paths) == 0 {
		if path := m.selectedEntryPath(); path != "" {
			paths = append(paths, path)
		}
	}
	return paths
}

func copyPathsCmd(seq uint64, paths []string) tea.Cmd {
	return func() tea.Msg {
		return clipboardResultMsg{seq: seq, paths: paths, err: copyToClipboard(strings.Join(paths, "\n"))}
	}
}

func (m *model) selectEntryPath(path string) {
	for i, entry := range m.entries {
		if entry.Path == path {
			m.selected = i
			break
		}
	}
	m.clampEntrySelection()
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	active := len(m.overviewScanningSet)
	updated, cmd := m.update(msg)
	next := updated.(model)
	_, initializing := msg.(initializeMsg)
	// A completed scan, a directory result or an invalidation can free a slot.
	if next.prefetch != nil && (initializing || len(next.overviewScanningSet) < active) {
		cmd = tea.Batch(cmd, next.refillPrefetch())
	}
	if initializing || next.path != m.path || (next.liveScanID != 0 && next.liveScanID != m.liveScanID) {
		if metadataCmd := next.refreshSimulatorMetadata(); metadataCmd != nil {
			cmd = tea.Batch(cmd, metadataCmd)
		}
	}
	return next, cmd
}

func (m model) update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case simulatorMetadataMsg:
		if msg.id != m.simulatorProbeID || msg.path != m.path || m.deleting || m.deleteConfirm {
			return m, nil
		}
		selectedPath := m.selectedEntryPath()
		m.simulators = msg.devices
		m.applyEntryFilter()
		m.selectEntryPath(selectedPath)
		for path := range m.multiSelected {
			if !slices.ContainsFunc(m.entries, func(entry dirEntry) bool { return entry.Path == path }) {
				delete(m.multiSelected, path)
			}
		}
		return m, nil
	case initializeMsg:
		var cmd tea.Cmd
		if m.inOverviewMode() {
			cmd = tea.Batch(m.scheduleOverviewScans(), m.detectLocalSnapshotsCmd())
		} else {
			cmd = tea.Batch(m.scanCmd(m.path), m.startTick())
		}
		return m, cmd
	case tea.KeyPressMsg:
		return m.updateKey(msg)
	case tea.PasteMsg:
		if m.deleting || m.deleteConfirm {
			return m, nil
		}
		switch {
		case m.largeFiltering:
			m.appendLargeFilterText(msg.Content)
		case m.entryFiltering:
			m.appendEntryFilterText(msg.Content)
		}
		return m, nil
	case clipboardResultMsg:
		// A delete prompt or progress line owns the status while it is shown.
		if m.deleting || m.deleteConfirm {
			return m, nil
		}
		// A key came before pbcopy returned. The listing can be a different
		// one now, and a confirmation there would describe the wrong rows.
		if msg.seq != m.copySeq {
			return m, nil
		}
		// Only the overview draws the status line, so the footer hint also
		// confirms the copy. It takes no extra row at any terminal width.
		switch {
		case msg.err != nil:
			m.status = fmt.Sprintf("Copy failed: %v", msg.err)
			m.copyNotice = "Copy failed"
		case len(msg.paths) == 1:
			m.status = fmt.Sprintf("Copied path of %s", filepath.Base(msg.paths[0]))
			m.copyNotice = "Copied"
		default:
			m.status = fmt.Sprintf("Copied %d paths", len(msg.paths))
			// The Del hint already shows the count, and a count here can
			// push the footer past 80 columns.
			m.copyNotice = "Copied"
		}
		return m, nil
	case tea.WindowSizeMsg:
		m.width = msg.Width
		m.height = msg.Height
		m.clampEntrySelection()
		m.clampLargeSelection()
		return m, nil
	case deleteProgressMsg:
		if msg.done {
			m.deleting = false
			m.multiSelected = make(map[string]bool)
			m.largeMultiSelected = make(map[string]bool)
			removedPaths := append([]string(nil), msg.removedPaths...)
			if msg.err == nil && msg.path != "" {
				removedPaths = append(removedPaths, msg.path)
			}
			for _, removedPath := range removedPaths {
				m.removePathFromView(removedPath)
			}

			if len(removedPaths) > 0 {
				// m.path is an ancestor of every removed path, so this also
				// covers the current view.
				m.cancelLiveScan()
				m.cancelOverviewScans(removedPaths)
				m.cancelBackgroundCacheWrites(removedPaths)
				invalidateCacheAncestry(removedPaths)
				if msg.err != nil {
					m.status = fmt.Sprintf("Moved %d items to Trash, some failed: %v", msg.count, msg.err)
				} else {
					m.status = fmt.Sprintf("Moved %d items to Trash", msg.count)
				}
				if msg.logWarning != "" {
					m.status += " · " + msg.logWarning
				}
				if msg.err != nil || msg.logWarning != "" {
					m.deleteNotice = m.status
				} else {
					m.deleteNotice = ""
				}
				// The notice takes list rows; keep the selection on screen.
				m.clampEntrySelection()
				m.clampLargeSelection()

				// Selective invalidation: only views whose size the delete
				// changed need a refresh.
				for path, entry := range m.cache {
					if pathTouchesRemoved(path, removedPaths) {
						entry.NeedsRefresh = true
						m.cache[path] = entry
					}
				}
				for path := range m.overviewSizeCache {
					if pathTouchesRemoved(path, removedPaths) {
						delete(m.overviewSizeCache, path)
					}
				}
				for path := range m.oldDownloadsSize {
					if pathTouchesRemoved(path, removedPaths) {
						delete(m.oldDownloadsSize, path)
					}
				}
				for path := range m.partialOverviewSize {
					if pathTouchesRemoved(path, removedPaths) {
						delete(m.partialOverviewSize, path)
					}
				}
				for i := range m.history {
					if !pathIsWithin(m.path, m.history[i].Path) {
						continue
					}
					m.history[i].NeedsRefresh = true
					if m.history[i].IsOverview {
						markRemovedOverviewRowsPending(m.history[i].Entries, removedPaths)
					}
				}

				m.scanning = true
				atomic.StoreInt64(m.filesScanned, 0)
				atomic.StoreInt64(m.dirsScanned, 0)
				atomic.StoreInt64(m.bytesScanned, 0)
				if m.currentPath != nil {
					m.currentPath.Store("")
				}
				cmd := tea.Batch(m.scanCmd(m.path), m.startTick())
				return m, cmd
			}
			if msg.err != nil {
				m.status = fmt.Sprintf("Failed to move to Trash: %v", msg.err)
			} else {
				m.status = fmt.Sprintf("Moved %d items to Trash", msg.count)
			}
			if msg.logWarning != "" {
				m.status += " · " + msg.logWarning
			}
			if msg.err != nil || msg.logWarning != "" {
				m.deleteNotice = m.status
			} else {
				m.deleteNotice = ""
			}
			// The notice takes list rows; keep the selection on screen.
			m.clampEntrySelection()
			m.clampLargeSelection()
		}
		return m, nil
	case scanResultMsg:
		if msg.id == 0 || msg.id != m.liveScanID || msg.path != m.path {
			return m, nil
		}
		m.cancelLiveScan()
		m.scanning = false
		if msg.err != nil {
			m.applyScanFailure(msg.err)
			return m, nil
		}
		m.scanErr = ""
		filteredEntries := filterNonEmptyEntries(msg.result.Entries)
		result := msg.result
		result.Entries = filteredEntries
		selectedPath := m.selectedEntryPath()
		m.entriesAll = filteredEntries
		m.entries = filteredEntries
		m.largeFilesAll = msg.result.LargeFiles
		m.largeFiles = msg.result.LargeFiles
		m.totalSize = msg.result.TotalSize
		m.scanState = msg.result.State
		m.scanTransient = msg.result.transientFailure
		m.totalFiles = msg.result.TotalFiles
		m.viewNeedsRefresh = msg.stale
		// Re-narrow to the active query if a background refresh landed while a
		// filter is showing; each is a no-op (restores the full list) when its
		// query is empty.
		m.applyEntryFilter()
		m.applyLargeFilter()
		m.selectEntryPath(selectedPath)
		m.putCache(m.path, historyEntryFromScanResult(m.path, result, m.cache[m.path], msg.stale))
		if !msg.stale && result.canPopulateOverviewSize(m.path) {
			m.publishDirectorySize(m.newBackgroundCacheWrite(context.Background(), m.path))
		}

		if msg.stale {
			m.status = fmt.Sprintf("Loaded cached data for %s, refreshing...", displayPath(m.path))
			m.scanning = true
			if m.totalFiles > 0 {
				m.lastTotalFiles = m.totalFiles
			}
			atomic.StoreInt64(m.filesScanned, 0)
			atomic.StoreInt64(m.dirsScanned, 0)
			atomic.StoreInt64(m.bytesScanned, 0)
			if m.currentPath != nil {
				m.currentPath.Store("")
			}
			cmd := tea.Batch(m.scanFreshCmd(m.path), m.startTick())
			return m, cmd
		}

		m.status = scanSummary(m.totalSize, m.scanState)
		return m, nil
	case liveScanStartMsg:
		if msg.id == 0 || msg.id != m.liveScanID || msg.path != m.path {
			if msg.cancel != nil {
				msg.cancel()
			}
			return m, nil
		}
		if msg.err != nil {
			m.cancelLiveScan()
			m.scanning = false
			m.applyScanFailure(msg.err)
			return m, nil
		}
		m.scanErr = ""
		m.liveScanID = msg.id
		m.liveScanCancel = msg.cancel
		m.liveScanEvents = msg.events
		m.liveScanningPaths = make(map[string]bool, len(msg.scanningPaths))
		for _, path := range msg.scanningPaths {
			m.liveScanningPaths[path] = true
		}
		// A cursor below the first row was put there: a rescan after a delete or
		// Back keeps it on its path, as a move during the scan does.
		cursorMoved := m.selected > 0 && slices.ContainsFunc(msg.entries, func(entry dirEntry) bool {
			return entry.Path == m.selectedEntryPath()
		})
		m.autoSortLiveEntries = m.liveSortMode == liveSortContinuous || !cursorMoved
		selectedPath := ""
		if m.liveSortMode == liveSortContinuous || cursorMoved {
			selectedPath = m.selectedEntryPath()
		}
		offset := m.offset
		m.entriesAll = slices.Clone(msg.entries)
		if !m.showLargeFiles {
			// The scan starts with only the files directly in the folder; an open
			// Top files list keeps its rows until the whole result arrives.
			m.largeFilesAll = slices.Clone(msg.largeFiles)
		}
		m.totalSize = msg.totalSize
		m.scanState = msg.state
		m.totalFiles = msg.totalFiles
		m.viewNeedsRefresh = false
		m.scanning = true
		m.status = fmt.Sprintf("Scanning %s...", displayPath(m.path))
		m.sortLiveEntriesForActiveMode()
		m.applyLargeFilter()
		if selectedPath != "" {
			m.offset = offset
			m.selectEntryPath(selectedPath)
		}
		m.clampEntrySelection()
		return m, waitLiveScanEventCmd(msg.events)
	case liveScanEventMsg:
		return m.updateLiveScan(msg)
	case overviewSizeMsg:
		if m.overviewScanningSet[msg.Path] != msg.publication {
			return m, nil
		}
		delete(m.overviewScanningSet, msg.Path)
		// If Back raced the background timeout, let the foreground scheduler
		// retry the still-pending row with its normal budget.
		if msg.Err != nil && msg.publication != nil && msg.publication.ctx.Err() != nil {
			return m, m.scheduleOverviewScans()
		}

		if msg.Err == nil {
			if isOldDownloadsOverviewPath(msg.Path) {
				if m.oldDownloadsSize == nil {
					m.oldDownloadsSize = make(map[string]int64)
				}
				m.oldDownloadsSize[msg.Path] = msg.Size
			} else {
				if m.overviewSizeCache == nil {
					m.overviewSizeCache = make(map[string]int64)
				}
				m.overviewSizeCache[msg.Path] = msg.Size
			}
		} else if msg.Size > 0 && isPermissionFailure(msg.Err) {
			// Measuring again cannot recover these bytes without more access, so
			// Back keeps the row.
			if m.partialOverviewSize == nil {
				m.partialOverviewSize = make(map[string]int64)
			}
			m.partialOverviewSize[msg.Path] = msg.Size
		}

		if m.inOverviewMode() {
			name := filepath.Base(msg.Path)
			for i := range m.entries {
				if m.entries[i].Path == msg.Path {
					if m.entries[i].Name != "" {
						name = m.entries[i].Name
					}
					m.entries[i].Size = msg.Size
					m.entries[i].State = measurementState(msg.Size, msg.Err)
					break
				}
			}
			m.totalSize = overviewTotalSize(m.entries)
			m.scanState = entryScanState(m.entries)
			m.ensureVisibleOverviewSelection()

			if msg.Err != nil {
				label := "Size unavailable"
				if msg.Size > 0 {
					label = "Partial size"
				}
				m.status = fmt.Sprintf("%s: %s (%s)", label, name, measurementErrorReason(msg.Err))
			}

			cmd := m.scheduleOverviewScans()
			return m, cmd
		}
		return m, nil
	case localSnapshotMsg:
		if msg.probeID == m.snapshotProbeID {
			if msg.err == nil {
				m.localSnapshotCount = msg.count
				m.localSnapshotFresh = true
			} else {
				m.localSnapshotFresh = false
			}
		}
		return m, nil
	case tickMsg:
		m.flushLiveEntryUpdates()
		hasPending := false
		if m.inOverviewMode() {
			for _, entry := range m.entries {
				if entry.Size < 0 {
					hasPending = true
					break
				}
			}
		}
		if m.scanning || m.deleting || (m.inOverviewMode() && (m.overviewScanning || hasPending)) {
			m.spinner = (m.spinner + 1) % len(spinnerFrames)
			if m.deleting && m.deleteCount != nil {
				count := atomic.LoadInt64(m.deleteCount)
				if count > 0 {
					m.status = fmt.Sprintf("Moving to Trash... %s items", formatNumber(count))
				}
			}
			m.tickRunning = true
			return m, tickCmd()
		}
		m.tickRunning = false
		return m, nil
	default:
		return m, nil
	}
}

func (m model) updateKey(msg tea.KeyPressMsg) (tea.Model, tea.Cmd) {
	// The copy confirmation describes the last key only, and a copy that is
	// still in progress must not confirm after a later key.
	m.copyNotice = ""
	m.copySeq++
	key := msg.String()
	// Enhanced keyboards can attach printable text to a modified key.
	// A shortcut still needs to match the actual modifiers.
	if msg.Mod&(tea.ModCtrl|tea.ModAlt|tea.ModMeta|tea.ModHyper|tea.ModSuper) != 0 {
		key = msg.Keystroke()
	}
	// The busy view hides rows and confirmations. Keep its inputs from
	// changing selection or dispatching another deletion without a visible prompt.
	if m.deleting {
		switch key {
		case "q", "Q", "ctrl+c":
			return m, tea.Quit
		case "r", "R":
			// Refresh remains safe: completion cancels it before invalidating caches.
		default:
			return m, nil
		}
	}

	// Delete confirm flow.
	if m.deleteConfirm {
		switch key {
		case "enter":
			// A resize can hide even the standalone prompt and its bundle hint.
			if !m.deletePromptFits(m.deleteConfirmLines()) {
				return m, nil
			}
			m.deleteConfirm = false
			m.deleting = true
			var deleteCount int64
			m.deleteCount = &deleteCount

			// Collect paths (safer than indices), restricted to visible rows.
			var pathsToDelete []string
			if m.showLargeFiles {
				if len(m.largeMultiSelected) > 0 {
					for _, file := range m.largeFiles {
						if m.largeMultiSelected[file.Path] {
							pathsToDelete = append(pathsToDelete, file.Path)
						}
					}
				} else if m.deleteTarget != nil {
					pathsToDelete = append(pathsToDelete, m.deleteTarget.Path)
				}
			} else {
				if len(m.multiSelected) > 0 {
					for _, entry := range m.entries {
						if m.multiSelected[entry.Path] && entry.State != scanUnavailable {
							pathsToDelete = append(pathsToDelete, entry.Path)
						}
					}
				} else if m.deleteTarget != nil {
					pathsToDelete = append(pathsToDelete, m.deleteTarget.Path)
				}
			}

			m.deleteTarget = nil
			m.deleteNotice = ""
			if len(pathsToDelete) == 0 {
				m.deleting = false
				m.status = "Nothing to move to Trash"
				if m.showLargeFiles {
					m.clampLargeSelection()
				} else {
					m.clampEntrySelection()
				}
				return m, nil
			}

			audit := newDeleteAudit(m.selectedPathSizes(pathsToDelete))
			if len(pathsToDelete) == 1 {
				targetPath := pathsToDelete[0]
				m.status = fmt.Sprintf("Moving %s to Trash...", filepath.Base(targetPath))
				cmd := tea.Batch(deletePathCmd(targetPath, m.deleteCount, audit), m.startTick())
				return m, cmd
			}

			m.status = fmt.Sprintf("Moving %d items to Trash...", len(pathsToDelete))
			cmd := tea.Batch(deleteMultiplePathsCmd(pathsToDelete, m.deleteCount, audit), m.startTick())
			return m, cmd
		case "esc", "q":
			m.status = "Cancelled"
			m.deleteConfirm = false
			m.deleteTarget = nil
			if m.showLargeFiles {
				m.clampLargeSelection()
			} else {
				m.clampEntrySelection()
			}
			return m, nil
		case "ctrl+c":
			return m, tea.Quit
		default:
			return m, nil
		}
	}

	// Filter prompts swallow all keys while the user types a query.
	if m.largeFiltering {
		return m.updateLargeFilterInput(msg)
	}
	if m.entryFiltering {
		return m.updateEntryFilterInput(msg)
	}

	switch key {
	case "q", "Q", "ctrl+c":
		return m, tea.Quit
	case "esc":
		if m.showLargeFiles {
			if len(m.largeMultiSelected) > 0 {
				m.largeMultiSelected = make(map[string]bool)
				m.status = scanSummary(m.totalSize, m.scanState)
				return m, nil
			}
			if m.largeFilter != "" {
				m.resetLargeFilter()
				m.clampLargeSelection()
				m.status = scanSummary(m.totalSize, m.scanState)
				return m, nil
			}
			m.showLargeFiles = false
			return m, nil
		}
		if len(m.multiSelected) > 0 {
			m.multiSelected = make(map[string]bool)
			m.status = scanSummary(m.totalSize, m.scanState)
			return m, nil
		}
		if m.entryFilter != "" {
			m.resetEntryFilter()
			m.clampEntrySelection()
			m.status = scanSummary(m.totalSize, m.scanState)
			return m, nil
		}
		return m.goBack()
	case "up", "k", "K":
		if m.showLargeFiles {
			if m.largeSelected > 0 {
				m.largeSelected--
				m.clampLargeSelection()
			}
		} else {
			m.moveEntrySelection(-1)
		}
	case "down", "j", "J":
		if m.showLargeFiles {
			if m.largeSelected < len(m.largeFiles)-1 {
				m.largeSelected++
				m.clampLargeSelection()
			}
		} else {
			m.moveEntrySelection(1)
		}
	case "pgup", "pgdown":
		direction := 1
		if key == "pgup" {
			direction = -1
		}
		rows := max(m.listViewport(m.showLargeFiles)/2, 1)
		if m.showLargeFiles {
			m.largeSelected += direction * rows
			m.clampLargeSelection()
		} else {
			for range rows {
				m.moveEntrySelection(direction)
			}
		}
	case "enter", "right", "l", "L":
		if m.showLargeFiles {
			return m, nil
		}
		return m.enterSelectedDir()
	case "b", "left", "h", "B", "H":
		if m.showLargeFiles {
			m.showLargeFiles = false
			m.largeMultiSelected = make(map[string]bool)
			m.resetLargeFilter()
			if len(m.multiSelected) == 0 {
				m.status = scanSummary(m.totalSize, m.scanState)
			}
			return m, nil
		}
		return m.goBack()
	case "r", "R":
		m.cancelLiveScan()
		m.multiSelected = make(map[string]bool)
		m.largeMultiSelected = make(map[string]bool)
		m.deleteNotice = ""

		if m.inOverviewMode() {
			m.cancelOverviewScans(nil)
			m.cancelBackgroundCacheWrites(nil)
			// Explicitly invalidate cache for all overview entries to force re-scan
			for _, entry := range m.entries {
				invalidateCache(entry.Path)
			}

			m.overviewSizeCache = make(map[string]int64)
			m.oldDownloadsSize = nil
			m.partialOverviewSize = nil
			m.overviewScanningSet = make(map[string]*scanPublication)
			m.hydrateOverviewEntries() // Reset sizes to pending
			m.selected = 0
			m.offset = 0

			for i := range m.entries {
				m.entries[i].Size = -1
			}
			m.totalSize = 0

			m.status = "Refreshing..."
			m.overviewScanning = true
			m.snapshotProbeID++
			cmd := tea.Batch(m.scheduleOverviewScans(), m.detectLocalSnapshotsCmd(), m.startTick())
			return m, cmd
		}

		m.cancelOverviewScans([]string{m.path})
		m.cancelBackgroundCacheWrites([]string{m.path})
		invalidateCacheTree(m.path)
		delete(m.cache, m.path)
		for _, sizes := range []map[string]int64{m.overviewSizeCache, m.oldDownloadsSize, m.partialOverviewSize} {
			for path := range sizes {
				if pathTouchesRemoved(path, []string{m.path}) {
					delete(sizes, path)
				}
			}
		}
		for i := range m.history {
			if !m.history[i].IsOverview {
				// Changes inside a child don't touch its parent's mtime. Back
				// must remeasure the parent, and a scan higher up must not
				// reuse its old subtree total.
				m.history[i].NeedsRefresh = true
				delete(m.cache, m.history[i].Path)
				removeCacheEntry(m.history[i].Path)
				continue
			}
			for j := range m.history[i].Entries {
				entry := &m.history[i].Entries[j]
				if pathIsWithin(entry.Path, m.path) ||
					isOldDownloadsOverviewPath(entry.Path) && pathTouchesRemoved(entry.Path, []string{m.path}) {
					entry.Size = -1
					entry.State = scanComplete
				}
			}
		}
		m.status = "Refreshing..."
		m.scanErr = ""
		m.scanning = true
		if m.totalFiles > 0 {
			m.lastTotalFiles = m.totalFiles
		}
		atomic.StoreInt64(m.filesScanned, 0)
		atomic.StoreInt64(m.dirsScanned, 0)
		atomic.StoreInt64(m.bytesScanned, 0)
		if m.currentPath != nil {
			m.currentPath.Store("")
		}
		cmd := tea.Batch(m.scanBypassingCacheCmd(m.path), m.startTick())
		return m, cmd
	case "t", "T":
		if m.scanning {
			m.status = "Top files are available after the scan finishes"
			return m, nil
		}
		if !m.inOverviewMode() {
			m.showLargeFiles = !m.showLargeFiles
			m.resetLargeFilter()
			m.resetEntryFilter()
			m.multiSelected = make(map[string]bool)
			m.largeMultiSelected = make(map[string]bool)
			if m.showLargeFiles {
				m.largeSelected = 0
				m.largeOffset = 0
			}
			m.status = scanSummary(m.totalSize, m.scanState)
		}
	case "/":
		if m.inOverviewMode() {
			break
		}
		if m.showLargeFiles {
			if len(m.largeFilesAll) > 0 {
				m.largeFiltering = true
				m.status = "Filter: type to match, Enter to apply, Esc to clear"
			}
		} else if len(m.entriesAll) > 0 {
			m.entryFiltering = true
			m.status = "Filter: type to match, Enter to apply, Esc to clear"
		}
	case "s", "S":
		if m.scanning && !m.inOverviewMode() {
			m.liveSortMode = nextLiveSortMode(m.liveSortMode)
			m.autoSortLiveEntries = m.liveSortMode == liveSortContinuous
			if m.autoSortLiveEntries {
				m.sortLiveEntriesForActiveMode()
			}
			m.status = fmt.Sprintf("Live sort: %s", liveSortModeLabel(m.liveSortMode))
		}
	case "o", "O":
		// Open selected entries (multi-select aware).
		const maxBatchOpen = 20
		if m.showLargeFiles {
			if len(m.largeFiles) > 0 {
				if len(m.largeMultiSelected) > 0 {
					count := len(m.largeMultiSelected)
					if count > maxBatchOpen {
						m.status = fmt.Sprintf("Too many items to open, max %d, selected %d", maxBatchOpen, count)
						return m, nil
					}
					for path := range m.largeMultiSelected {
						go func(p string) {
							_ = safeOpen(p, false)
						}(path)
					}
					m.status = fmt.Sprintf("Opening %d items...", count)
				} else {
					selected := m.largeFiles[m.largeSelected]
					go func(path string) {
						_ = safeOpen(path, false)
					}(selected.Path)
					m.status = fmt.Sprintf("Opening %s...", selected.Name)
				}
			}
		} else if len(m.entries) > 0 {
			if len(m.multiSelected) > 0 {
				count := len(m.multiSelected)
				if count > maxBatchOpen {
					m.status = fmt.Sprintf("Too many items to open, max %d, selected %d", maxBatchOpen, count)
					return m, nil
				}
				for path := range m.multiSelected {
					go func(p string) {
						_ = safeOpen(p, false)
					}(path)
				}
				m.status = fmt.Sprintf("Opening %d items...", count)
			} else {
				selected := m.entries[m.selected]
				go func(path string) {
					_ = safeOpen(path, false)
				}(selected.Path)
				m.status = fmt.Sprintf("Opening %s...", selected.Name)
			}
		}
	case "c", "C":
		if paths := m.copyTargets(); len(paths) > 0 {
			return m, copyPathsCmd(m.copySeq, paths)
		}
	case "f", "F":
		// Reveal in Finder (multi-select aware).
		const maxBatchReveal = 20
		if m.showLargeFiles {
			if len(m.largeFiles) > 0 {
				if len(m.largeMultiSelected) > 0 {
					count := len(m.largeMultiSelected)
					if count > maxBatchReveal {
						m.status = fmt.Sprintf("Too many items to reveal, max %d, selected %d", maxBatchReveal, count)
						return m, nil
					}
					for path := range m.largeMultiSelected {
						go func(p string) {
							_ = safeOpen(p, true)
						}(path)
					}
					m.status = fmt.Sprintf("Showing %d items in Finder...", count)
				} else {
					selected := m.largeFiles[m.largeSelected]
					go func(path string) {
						_ = safeOpen(path, true)
					}(selected.Path)
					m.status = fmt.Sprintf("Showing %s in Finder...", selected.Name)
				}
			}
		} else if len(m.entries) > 0 {
			if len(m.multiSelected) > 0 {
				count := len(m.multiSelected)
				if count > maxBatchReveal {
					m.status = fmt.Sprintf("Too many items to reveal, max %d, selected %d", maxBatchReveal, count)
					return m, nil
				}
				for path := range m.multiSelected {
					go func(p string) {
						_ = safeOpen(p, true)
					}(path)
				}
				m.status = fmt.Sprintf("Showing %d items in Finder...", count)
			} else {
				selected := m.entries[m.selected]
				go func(path string) {
					_ = safeOpen(path, true)
				}(selected.Path)
				m.status = fmt.Sprintf("Showing %s in Finder...", selected.Name)
			}
		}
	case "p", "P":
		// Quick Look preview (single file only, no multi-select).
		if m.showLargeFiles {
			if len(m.largeFiles) > 0 {
				selected := m.largeFiles[m.largeSelected]
				go func(path string) {
					_ = safePreview(path)
				}(selected.Path)
				m.status = fmt.Sprintf("Previewing %s...", selected.Name)
			}
		} else if len(m.entries) > 0 {
			selected := m.entries[m.selected]
			if !selected.IsDir {
				go func(path string) {
					_ = safePreview(path)
				}(selected.Path)
				m.status = fmt.Sprintf("Previewing %s...", selected.Name)
			}
		}
	case "space":
		if m.scanning {
			m.status = "Selection is available after the scan finishes"
			return m, nil
		}
		// Toggle multi-select (paths as keys).
		if m.showLargeFiles {
			if len(m.largeFiles) > 0 && m.largeSelected < len(m.largeFiles) {
				if m.largeMultiSelected == nil {
					m.largeMultiSelected = make(map[string]bool)
				}
				selectedPath := m.largeFiles[m.largeSelected].Path
				if m.largeMultiSelected[selectedPath] {
					delete(m.largeMultiSelected, selectedPath)
				} else {
					m.largeMultiSelected[selectedPath] = true
				}
				count := len(m.largeMultiSelected)
				if count > 0 {
					var totalSize int64
					for path := range m.largeMultiSelected {
						for _, file := range m.largeFiles {
							if file.Path == path {
								totalSize += file.Size
								break
							}
						}
					}
					m.status = fmt.Sprintf("%d selected, %s", count, humanizeBytes(totalSize))
				} else {
					m.status = scanSummary(m.totalSize, m.scanState)
				}
			}
		} else if len(m.entries) > 0 && !m.inOverviewMode() && m.selected < len(m.entries) {
			if m.multiSelected == nil {
				m.multiSelected = make(map[string]bool)
			}
			selectedPath := m.entries[m.selected].Path
			if m.multiSelected[selectedPath] {
				delete(m.multiSelected, selectedPath)
			} else if m.entries[m.selected].State == scanUnavailable {
				// An unreadable entry has no known size to confirm against.
				m.status = fmt.Sprintf("Cannot select %s, size unknown", m.entries[m.selected].Name)
				return m, nil
			} else {
				m.multiSelected[selectedPath] = true
			}
			count := len(m.multiSelected)
			if count > 0 {
				size, state := m.selectedEntryMeasurement()
				m.status = fmt.Sprintf("%d selected, %s", count, measuredSizeLabel(size, state))
			} else {
				m.status = scanSummary(m.totalSize, m.scanState)
			}
		}
	case "delete", "backspace":
		if m.scanning {
			m.status = "Move to Trash is available after the scan finishes"
			return m, nil
		}
		if m.showLargeFiles {
			if len(m.largeMultiSelected) > 0 {
				visible := make(map[string]bool, len(m.largeMultiSelected))
				var target *dirEntry
				for _, file := range m.largeFiles {
					if !m.largeMultiSelected[file.Path] {
						continue
					}
					visible[file.Path] = true
					if target == nil {
						target = &dirEntry{
							Name:  file.Name,
							Path:  file.Path,
							Size:  file.Size,
							IsDir: false,
						}
					}
				}
				m.largeMultiSelected = visible
				if target != nil {
					m.deleteConfirm = true
					m.deleteTarget = target
					m.clampLargeSelection()
				} else {
					m.deleteConfirm = false
					m.deleteTarget = nil
					m.status = scanSummary(m.totalSize, m.scanState)
				}
			} else if len(m.largeFiles) > 0 && m.largeSelected >= 0 && m.largeSelected < len(m.largeFiles) {
				selected := m.largeFiles[m.largeSelected]
				m.deleteConfirm = true
				m.deleteTarget = &dirEntry{
					Name:  selected.Name,
					Path:  selected.Path,
					Size:  selected.Size,
					IsDir: false,
				}
				m.clampLargeSelection()
			}
		} else if !m.inOverviewMode() {
			if len(m.multiSelected) > 0 {
				visible := make(map[string]bool, len(m.multiSelected))
				var target *dirEntry
				for i := range m.entries {
					entry := m.entries[i]
					if !m.multiSelected[entry.Path] || entry.State == scanUnavailable {
						continue
					}
					visible[entry.Path] = true
					if target == nil {
						entryCopy := entry
						target = &entryCopy
					}
				}
				m.multiSelected = visible
				if target != nil {
					m.deleteConfirm = true
					m.deleteTarget = target
					m.clampEntrySelection()
				} else {
					m.deleteConfirm = false
					m.deleteTarget = nil
					m.status = scanSummary(m.totalSize, m.scanState)
				}
			} else if len(m.entries) > 0 && m.selected >= 0 && m.selected < len(m.entries) {
				selected := m.entries[m.selected]
				if selected.State == scanUnavailable {
					m.status = fmt.Sprintf("Cannot move %s to Trash, size unknown", selected.Name)
					return m, nil
				}
				m.deleteConfirm = true
				m.deleteTarget = &selected
				m.clampEntrySelection()
			}
		}
	}
	return m, nil
}

// updateLargeFilterInput handles keystrokes while the Top-files filter prompt
// is active. Typing edits the query and re-filters live; Enter applies and
// hands control back to navigation; Esc clears the filter entirely. Navigation
// and action keys are intentionally swallowed so they edit the query instead of
// moving the cursor or deleting files. Changing the query clears any
// multi-selection so an action can never touch a row hidden by the filter.
func (m model) updateLargeFilterInput(msg tea.KeyPressMsg) (tea.Model, tea.Cmd) {
	if msg.Keystroke() == "ctrl+c" {
		return m, tea.Quit
	}
	switch msg.Code {
	case tea.KeyEsc:
		m.resetLargeFilter()
		m.clampLargeSelection()
		m.status = scanSummary(m.totalSize, m.scanState)
		return m, nil
	case tea.KeyEnter:
		m.largeFiltering = false
		if m.largeFilter == "" {
			m.status = scanSummary(m.totalSize, m.scanState)
		} else {
			m.status = fmt.Sprintf("Filter %q, %d matches", m.largeFilter, len(m.largeFiles))
		}
		return m, nil
	case tea.KeyBackspace, tea.KeyDelete:
		if r := []rune(m.largeFilter); len(r) > 0 {
			m.largeFilter = string(r[:len(r)-1])
			m.largeMultiSelected = make(map[string]bool)
			m.applyLargeFilter()
		}
		return m, nil
	case tea.KeySpace:
		m.appendLargeFilterText(" ")
	default:
		m.appendLargeFilterText(msg.Text)
	}
	return m, nil
}

func (m *model) appendLargeFilterText(text string) {
	if text == "" {
		return
	}
	m.largeFilter += text
	m.largeMultiSelected = make(map[string]bool)
	m.applyLargeFilter()
}

// updateEntryFilterInput is the directory-view counterpart to
// updateLargeFilterInput: it edits the drill-down filter query live, applies on
// Enter, clears on Esc, and clears multi-selection on any query change so an
// action can never touch a row hidden by the filter.
func (m model) updateEntryFilterInput(msg tea.KeyPressMsg) (tea.Model, tea.Cmd) {
	if msg.Keystroke() == "ctrl+c" {
		return m, tea.Quit
	}
	switch msg.Code {
	case tea.KeyEsc:
		m.resetEntryFilter()
		m.clampEntrySelection()
		m.status = scanSummary(m.totalSize, m.scanState)
		return m, nil
	case tea.KeyEnter:
		m.entryFiltering = false
		if m.entryFilter == "" {
			m.status = scanSummary(m.totalSize, m.scanState)
		} else {
			m.status = fmt.Sprintf("Filter %q, %d matches", m.entryFilter, len(m.entries))
		}
		return m, nil
	case tea.KeyBackspace, tea.KeyDelete:
		if r := []rune(m.entryFilter); len(r) > 0 {
			m.entryFilter = string(r[:len(r)-1])
			m.multiSelected = make(map[string]bool)
			m.applyEntryFilter()
		}
		return m, nil
	case tea.KeySpace:
		m.appendEntryFilterText(" ")
	default:
		m.appendEntryFilterText(msg.Text)
	}
	return m, nil
}

func (m *model) appendEntryFilterText(text string) {
	if text == "" {
		return
	}
	m.entryFilter += text
	m.multiSelected = make(map[string]bool)
	m.applyEntryFilter()
}

func (m model) goBack() (tea.Model, tea.Cmd) {
	m.cancelLiveScan()
	m.multiSelected = make(map[string]bool)
	m.largeMultiSelected = make(map[string]bool)
	m.deleteConfirm = false
	m.deleteTarget = nil
	if len(m.history) == 0 {
		if !m.inOverviewMode() {
			return m, m.switchToOverviewMode()
		}
		return m, tea.Quit
	}

	last := m.history[len(m.history)-1]
	if !last.IsOverview && last.directory.Inode != 0 {
		// A replaced directory supplies no rows; the same directory with a newer
		// mtime keeps its rows and selection on screen while a fresh scan runs.
		current, err := readDirectoryVersion(last.Path)
		switch {
		case err != nil || !last.directory.sameDirectory(current):
			delete(m.cache, last.Path)
			last = historyEntry{Path: last.Path, NeedsRefresh: true, State: scanUnavailable}
		case !last.directory.matches(current):
			delete(m.cache, last.Path)
			last.NeedsRefresh = true
		}
	}
	m.history = m.history[:len(m.history)-1]
	m.path = last.Path
	m.selected = last.Selected
	m.offset = last.EntryOffset
	m.largeSelected = last.LargeSelected
	m.largeOffset = last.LargeOffset
	m.isOverview = last.IsOverview
	m.scanErr = ""
	m.resetEntryFilter()
	m.resetLargeFilter()
	m.entriesAll = last.Entries
	m.entries = last.Entries
	m.largeFilesAll = last.LargeFiles
	m.largeFiles = last.LargeFiles
	m.totalSize = last.TotalSize
	m.scanState = last.State
	m.scanTransient = last.NeedsRefresh
	m.totalFiles = last.TotalFiles
	m.viewNeedsRefresh = last.NeedsRefresh
	m.deleteNotice = ""
	m.clampEntrySelection()
	m.clampLargeSelection()
	if len(m.entries) == 0 {
		m.selected = 0
	} else if m.selected >= len(m.entries) {
		m.selected = len(m.entries) - 1
	}
	if m.selected < 0 {
		m.selected = 0
	}
	if m.inOverviewMode() {
		// The overview is measured row by row, never as one scan of "/". Rows
		// a delete changed come back pending and are measured again here.
		m.scanning = false
		m.scanTransient = false
		m.viewNeedsRefresh = false
		wasPending := hasPendingOverviewEntries(m.entries)
		m.fillMeasuredOverviewRows()
		m.ensureVisibleOverviewSelection()
		if wasPending {
			m.totalSize = overviewTotalSize(m.entries)
			m.scanState = entryScanState(m.entries)
			cmd := m.scheduleOverviewScans()
			if cmd == nil && m.overviewScanning {
				m.status = "Checking system folders..."
				cmd = m.startTick()
			}
			return m, cmd
		}
		m.status = scanSummary(m.totalSize, m.scanState)
		return m, nil
	}
	if last.NeedsRefresh {
		m.status = fmt.Sprintf("Loaded cached data for %s, refreshing...", displayPath(m.path))
		m.scanning = true
		if m.totalFiles > 0 {
			m.lastTotalFiles = m.totalFiles
		}
		atomic.StoreInt64(m.filesScanned, 0)
		atomic.StoreInt64(m.dirsScanned, 0)
		atomic.StoreInt64(m.bytesScanned, 0)
		if m.currentPath != nil {
			m.currentPath.Store("")
		}
		cmd := tea.Batch(m.scanFreshCmd(m.path), m.startTick())
		return m, cmd
	}
	m.status = scanSummary(m.totalSize, m.scanState)
	m.scanning = false
	return m, nil
}

func (m *model) switchToOverviewMode() tea.Cmd {
	m.cancelLiveScan()
	m.isOverview = true
	m.path = "/"
	m.scanning = false
	m.showLargeFiles = false
	m.deleteNotice = ""
	m.entriesAll = nil
	m.resetEntryFilter()
	m.resetLargeFilter()
	m.largeFilesAll = nil
	m.largeFiles = nil
	m.largeSelected = 0
	m.largeOffset = 0
	m.multiSelected = make(map[string]bool)
	m.largeMultiSelected = make(map[string]bool)
	m.deleteConfirm = false
	m.deleteTarget = nil
	m.scanErr = ""
	m.selected = 0
	m.offset = 0
	m.hydrateOverviewEntries()
	if m.prefetch != nil {
		// A row may have disappeared or gained a cached size since launch.
		// Only requests for still-pending rows belong to the foreground.
		m.prefetch.timer.Stop()
		m.prefetch = nil
		for path, job := range m.overviewScanningSet {
			if !slices.ContainsFunc(m.entries, func(e dirEntry) bool { return e.Path == path && e.Size < 0 }) {
				job.cancel()
				delete(m.overviewScanningSet, path)
			}
		}
	}
	m.snapshotProbeID++
	cmd := m.scheduleOverviewScans()
	if cmd == nil {
		if m.overviewScanning {
			m.status = "Checking system folders..."
			return tea.Batch(m.detectLocalSnapshotsCmd(), m.startTick())
		}
		m.status = "Ready"
		return m.detectLocalSnapshotsCmd()
	}
	return tea.Batch(cmd, m.detectLocalSnapshotsCmd(), m.startTick())
}

func (m model) enterSelectedDir() (tea.Model, tea.Cmd) {
	if len(m.entries) == 0 || m.selected < 0 || m.selected >= len(m.entries) {
		return m, nil
	}
	selected := m.entries[m.selected]
	if m.inOverviewMode() && selected.hiddenWhenEmpty() {
		return m, nil
	}
	if selected.IsDir {
		m.cancelLiveScan()
		// Drilling in commits and drops any active directory filter so the parent
		// is snapshotted in full. Remap the selection onto the unfiltered list so
		// the entry we enter stays highlighted when we navigate back.
		if m.entryFilter != "" {
			for i := range m.entriesAll {
				if m.entriesAll[i].Path == selected.Path {
					m.selected = i
					break
				}
			}
		}
		m.resetEntryFilter()
		m.clampEntrySelection()

		if len(m.history) == 0 || m.history[len(m.history)-1].Path != m.path {
			m.history = append(m.history, snapshotFromModel(m))
		}
		m.path = selected.Path
		m.selected = 0
		m.offset = 0
		m.status = "Scanning..."
		m.scanErr = ""
		m.scanning = true
		m.isOverview = false
		m.viewNeedsRefresh = false
		m.multiSelected = make(map[string]bool)
		m.largeMultiSelected = make(map[string]bool)
		m.deleteConfirm = false
		m.deleteTarget = nil

		atomic.StoreInt64(m.filesScanned, 0)
		atomic.StoreInt64(m.dirsScanned, 0)
		atomic.StoreInt64(m.bytesScanned, 0)
		if m.currentPath != nil {
			m.currentPath.Store("")
		}

		m.resetLargeFilter()
		m.deleteNotice = ""
		if cached, ok := m.cache[m.path]; ok && cached.directory.changed(m.path) {
			delete(m.cache, m.path)
			m.entriesAll, m.entries = nil, nil
			m.largeFilesAll, m.largeFiles = nil, nil
			m.totalSize, m.totalFiles = 0, 0
		}
		if cached, ok := m.getCache(m.path); ok {
			m.entriesAll = slices.Clone(cached.Entries)
			m.entries = m.entriesAll
			m.largeFilesAll = slices.Clone(cached.LargeFiles)
			m.largeFiles = m.largeFilesAll
			m.totalSize = cached.TotalSize
			m.scanState = cached.State
			m.scanTransient = cached.NeedsRefresh
			m.totalFiles = cached.TotalFiles
			m.viewNeedsRefresh = cached.NeedsRefresh
			m.selected = cached.Selected
			m.offset = cached.EntryOffset
			m.largeSelected = cached.LargeSelected
			m.largeOffset = cached.LargeOffset
			m.clampEntrySelection()
			m.clampLargeSelection()
			if cached.NeedsRefresh {
				m.status = fmt.Sprintf("Loaded cached data for %s, refreshing...", displayPath(m.path))
				m.scanning = true
				if m.totalFiles > 0 {
					m.lastTotalFiles = m.totalFiles
				}
				cmd := tea.Batch(m.scanFreshCmd(m.path), m.startTick())
				return m, cmd
			}
			m.status = fmt.Sprintf("Cached view for %s", displayPath(m.path))
			m.scanning = false
			return m, nil
		}
		m.entriesAll = nil
		m.entries = nil
		m.largeFilesAll = nil
		m.largeFiles = nil
		m.totalSize = 0
		m.totalFiles = 0
		m.scanState = scanComplete
		m.scanTransient = false
		m.largeSelected = 0
		m.largeOffset = 0
		m.lastTotalFiles = 0
		if total, err := peekCacheTotalFiles(m.path); err == nil && total > 0 {
			m.lastTotalFiles = total
		}
		cmd := tea.Batch(m.scanCmd(m.path), m.startTick())
		return m, cmd
	}
	m.status = fmt.Sprintf("File: %s, %s", selected.Name, humanizeBytes(selected.Size))
	return m, nil
}

func scanOverviewPathCmd(path string, index int, publication *scanPublication) tea.Cmd {
	return func() tea.Msg {
		size, err := measureInsightSizeWithPublication(publication.ctx, path, publication)
		return overviewSizeMsg{
			publication: publication,
			Path:        path,
			Index:       index,
			Size:        size,
			Err:         err,
		}
	}
}

// Cancel before invalidating stored measurements, so an in-flight scan cannot
// publish pre-delete bytes after the invalidation has finished.
// stopMeasurementsForExit ends every running du before the process leaves.
// exec.CommandContext can only kill a child while its parent is alive, so a
// quit that does not wait would leave du walking the tree with no deadline.
func (m *model) stopMeasurementsForExit() {
	if m.simulatorCancel != nil {
		m.simulatorCancel()
	}
	m.cancelLiveScan()
	m.cancelOverviewScans(nil)
	m.cancelBackgroundCacheWrites(nil)
	for deadline := time.Now().Add(duExitWait); (activeDu.Load() > 0 || activeSimulatorCommands.Load() > 0) && time.Now().Before(deadline); {
		time.Sleep(5 * time.Millisecond)
	}
}

func (m *model) cancelOverviewScans(removedPaths []string) {
	if p := m.prefetch; p != nil {
		if len(removedPaths) == 0 {
			p.timer.Stop()
			m.prefetch = nil
		} else {
			p.paths = slices.DeleteFunc(p.paths, func(path string) bool { return pathTouchesRemoved(path, removedPaths) })
		}
	}
	for path, publication := range m.overviewScanningSet {
		if len(removedPaths) == 0 || pathTouchesRemoved(path, removedPaths) {
			publication.cancel()
			delete(m.overviewScanningSet, path)
		}
	}
}
