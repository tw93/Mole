//go:build darwin

package main

import (
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"unicode"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// View renders the TUI.
func (m model) View() tea.View {
	view := tea.NewView(m.viewContent())
	view.AltScreen = true
	return view
}

func (m model) viewContent() string {
	var b strings.Builder
	fmt.Fprintln(&b)

	// A warm cache already loaded for the current path keeps rendering while the
	// background refresh runs, instead of blanking to a scan-only screen. Fresh
	// scans (no cached entries yet) still fall back to the scan-only view.
	showingCachedView := m.scanning && !m.inOverviewMode() && m.viewNeedsRefresh && len(m.entries) > 0
	showingLiveScanView := m.scanning && !m.inOverviewMode() && len(m.entries) > 0 &&
		(m.liveScanEvents != nil || len(m.liveScanningPaths) > 0)

	if m.inOverviewMode() {
		freeLabel := ""
		if m.diskFree > 0 {
			freeLabel = fmt.Sprintf("  %s(%s free)%s", colorGray, humanizeBytes(m.diskFree), colorReset)
		}
		fmt.Fprintf(&b, "%sAnalyze Disk%s%s\n", colorPurpleBold, colorReset, freeLabel)
		if m.localSnapshotCount > 0 {
			snapshotLabel := "snapshot"
			if m.localSnapshotCount != 1 {
				snapshotLabel = "snapshots"
			}
			freshnessLabel := ""
			if !m.localSnapshotFresh {
				freshnessLabel = " · last successful check"
			}
			fmt.Fprintf(&b, "%s%d local %s · snapshot-only space is not listed below%s%s\n",
				colorGray, m.localSnapshotCount, snapshotLabel, freshnessLabel, colorReset)
		}
		if m.overviewScanning {
			if allOverviewEntriesPending(m.entries) {
				fmt.Fprintf(&b, "%sSelect a location to explore:%s  ", colorGray, colorReset)
				fmt.Fprintf(&b, "%s%s%s%s Analyzing disk usage...\n\n",
					colorCyan, colorBold, spinnerFrames[m.spinner], colorReset)
			} else {
				m.writeOverviewStatus(&b)
			}
		} else {
			if hasPendingOverviewEntries(m.entries) {
				m.writeOverviewStatus(&b)
			} else {
				fmt.Fprintf(&b, "%sSelect a location to explore:%s\n\n", colorGray, colorReset)
			}
		}
	} else {
		shownPath := displayPath(m.path)
		totalLabel := ""
		if !m.scanning || m.totalSize > 0 {
			totalLabel = measuredSizeLabel(m.totalSize, m.scanState)
		}
		if m.width > 0 {
			suffixWidth := 0
			if totalLabel != "" {
				suffixWidth = displayWidth("  |  Total: ") + displayWidth(totalLabel)
			}
			if avail := m.width - displayWidth("Analyze Disk  ") - suffixWidth; avail >= 12 {
				shownPath = truncateMiddle(shownPath, avail)
			}
		}
		fmt.Fprintf(&b, "%sAnalyze Disk%s  %s%s%s", colorPurpleBold, colorReset, colorGray, shownPath, colorReset)
		if totalLabel != "" {
			fmt.Fprintf(&b, "  %s|%s  Total: %s", colorGray, colorReset, totalLabel)
		}
		fmt.Fprintf(&b, "\n\n")
	}

	if m.deleting {
		count := int64(0)
		if m.deleteCount != nil {
			count = atomic.LoadInt64(m.deleteCount)
		}

		// The counter is path-level and only advances once a move completes, so a
		// single large directory sits at zero for the whole operation. Printing
		// "0 items removed" there reads as a stalled delete; say what is happening
		// instead, and show the tally only once it means something.
		if count > 0 {
			fmt.Fprintf(&b, "%s%s%s%s Moving to Trash: %s%s items%s moved, please wait...\n",
				colorCyan, colorBold,
				spinnerFrames[m.spinner],
				colorReset,
				colorYellow, formatNumber(count), colorReset)
		} else {
			fmt.Fprintf(&b, "%s%s%s%s Moving to Trash, please wait...\n",
				colorCyan, colorBold,
				spinnerFrames[m.spinner],
				colorReset)
		}

		return b.String()
	}

	if m.scanning {
		filesScanned, dirsScanned, bytesScanned := m.getScanProgress()

		progressPrefix := ""
		if m.lastTotalFiles > 0 {
			percent := float64(filesScanned) / float64(m.lastTotalFiles) * 100
			// Cap at 100% generally
			if percent > 100 {
				percent = 100
			}
			// While strictly scanning, cap at 99% to avoid "100% but still working" confusion
			if m.scanning && percent >= 100 {
				percent = 99
			}
			progressPrefix = fmt.Sprintf(" %s%.0f%%%s", colorCyan, percent, colorReset)
		}

		statusLine := fmt.Sprintf("%s%s%s%s Scanning%s: %s%s files%s, %s%s dirs%s, %s%s%s",
			colorCyan, colorBold,
			spinnerFrames[m.spinner],
			colorReset,
			progressPrefix,
			colorYellow, formatNumber(filesScanned), colorReset,
			colorYellow, formatNumber(dirsScanned), colorReset,
			colorGreen, humanizeBytes(bytesScanned), colorReset)

		currentPath := ""
		if m.currentPath != nil {
			currentPath, _ = m.currentPath.Load().(string)
		}

		if currentPath == "" {
			fmt.Fprintf(&b, "%s\n", statusLine)
		} else {
			// Keep the path on the status line whenever the terminal is wide
			// enough to show a useful piece of it, instead of always spending a
			// second row on it. The old code also truncated to a fixed 50
			// columns, which cut paths short on wide terminals and could still
			// overflow narrow ones.
			shortPath := displayPath(currentPath)
			const pathSeparator = "  "
			remaining := m.width - displayWidth(statusLine) - len(pathSeparator)
			if remaining >= scanPathInlineMinWidth {
				fmt.Fprintf(&b, "%s%s%s%s%s\n", statusLine, pathSeparator,
					colorGray, truncateMiddle(shortPath, remaining), colorReset)
			} else {
				pathWidth := max(m.width, scanPathInlineMinWidth)
				fmt.Fprintf(&b, "%s\n%s%s%s\n", statusLine,
					colorGray, truncateMiddle(shortPath, pathWidth), colorReset)
			}
		}

		if !showingCachedView && !showingLiveScanView {
			return b.String()
		}
		if showingCachedView {
			fmt.Fprintf(&b, "%sShowing cached results while refreshing...%s\n\n", colorGray, colorReset)
		} else {
			fmt.Fprintln(&b)
		}
	}

	if m.showLargeFiles {
		if m.largeFiltering || m.largeFilter != "" {
			cursor := ""
			if m.largeFiltering {
				cursor = "▌"
			}
			fmt.Fprintf(&b, "  %sFilter:%s %s%s  %s(%d matches)%s\n\n",
				colorCyan, colorReset, m.largeFilter, cursor,
				colorGray, len(m.largeFiles), colorReset)
		}
		if len(m.largeFiles) == 0 {
			if m.largeFilter != "" {
				fmt.Fprintf(&b, "  No matches for %q\n", m.largeFilter)
			} else if m.scanErr != "" {
				m.writeScanErr(&b)
			} else {
				fmt.Fprintln(&b, "  No large files found")
			}
		} else {
			viewport := m.listViewport(true)
			start := max(m.largeOffset, 0)
			end := min(start+viewport, len(m.largeFiles))
			maxLargeSize := maxLargeFileSize(m.largeFiles)
			barW := calculateBarWidth(m.width)
			nameWidth := calculateNameWidth(m.width)
			divider := fmt.Sprintf("%s|%s", colorGray, colorReset)
			for idx := start; idx < end; idx++ {
				file := m.largeFiles[idx]
				shortPath := displayPath(file.Path)
				shortPath = truncateMiddle(shortPath, nameWidth)
				paddedPath := padName(shortPath, nameWidth)
				entryPrefix := "   "
				nameColor := ""
				sizeColor := colorGray
				numColor := ""

				isMultiSelected := m.largeMultiSelected != nil && m.largeMultiSelected[file.Path]
				selectIcon := fmt.Sprintf("%s○%s", colorGray, colorReset)
				if isMultiSelected {
					selectIcon = fmt.Sprintf("%s●%s", colorGreen, colorReset)
					nameColor = colorGreen
				}

				if idx == m.largeSelected {
					entryPrefix = fmt.Sprintf(" %s%s▶%s ", colorCyan, colorBold, colorReset)
					if !isMultiSelected {
						nameColor = colorCyan
					}
					sizeColor = colorCyan
					numColor = colorCyan
				}
				size := humanizeBytes(file.Size)
				bar := coloredProgressBar(file.Size, maxLargeSize, 0, barW)
				fmt.Fprintf(&b, "%s%s %s%2d.%s %s  %s  📄 %s%s%s  %s%10s%s\n",
					entryPrefix, selectIcon, numColor, idx+1, colorReset, bar, divider, nameColor, paddedPath, colorReset, sizeColor, size, colorReset)
			}
		}
	} else {
		if !m.inOverviewMode() && (m.entryFiltering || m.entryFilter != "") {
			cursor := ""
			if m.entryFiltering {
				cursor = "▌"
			}
			fmt.Fprintf(&b, "  %sFilter:%s %s%s  %s(%d matches)%s\n\n",
				colorCyan, colorReset, m.entryFilter, cursor,
				colorGray, len(m.entries), colorReset)
		}
		if len(m.entries) == 0 {
			if !m.inOverviewMode() && m.entryFilter != "" {
				fmt.Fprintf(&b, "  No matches for %q\n", m.entryFilter)
			} else if !m.inOverviewMode() && m.scanErr != "" {
				m.writeScanErr(&b)
			} else {
				fmt.Fprintln(&b, "  Empty directory")
			}
		} else {
			if m.inOverviewMode() {
				maxSize := maxDirEntrySize(m.entries)
				totalSize := m.totalSize
				barW := calculateBarWidth(m.width)
				// Overview labels are short; fixed width keeps layout stable.
				nameWidth := 22
				if m.width > 0 {
					nameWidth = min(nameWidth, max(1, m.width-30-barW))
				}
				divider := fmt.Sprintf("%s|%s", colorGray, colorReset)
				displayNum := 0
				for idx, entry := range m.entries {
					sizeVal := entry.Size
					// Hide entries that have been scanned and are empty (standard dirs
					// are never 0 bytes; only insight dirs in unused tool paths are).
					if entry.hiddenWhenEmpty() {
						continue
					}
					barValue := max(sizeVal, 0)
					var percent float64
					if totalSize > 0 && sizeVal >= 0 {
						percent = float64(sizeVal) / float64(totalSize) * 100
					} else {
						percent = 0
					}
					percentKnown := totalSize > 0 && sizeVal >= 0 && entry.State == scanComplete && m.scanState == scanComplete
					percentStr := formatPercent(percent, percentKnown)
					bar := coloredProgressBar(barValue, maxSize, percent, barW)
					// Pending rows reuse the list view's scanning idiom: the
					// animated spinner keeps the row visibly alive, and the
					// string is exactly 10 display columns, flush with the
					// right-aligned sizes (a static placeholder read as stuck).
					sizeText := fmt.Sprintf("%s scanning", spinnerFrames[m.spinner])
					sizeColor := colorCyan
					if sizeVal >= 0 {
						sizeText = sizeColumn(measuredSizeLabel(sizeVal, entry.State))
						sizeColor = colorGray
						if totalSize > 0 {
							sizeColor = sizeColorForPercent(percent)
						}
					}
					entryPrefix := "   "
					name := truncateMiddle(entry.Name, nameWidth)
					paddedName := padName(name, nameWidth)
					nameSegment := paddedName
					numColor := ""
					percentColor := ""
					if !percentKnown {
						percentColor = colorGray
					}
					if idx == m.selected {
						entryPrefix = fmt.Sprintf(" %s%s▶%s ", colorCyan, colorBold, colorReset)
						nameSegment = fmt.Sprintf("%s%s%s", colorCyan, paddedName, colorReset)
						numColor = colorCyan
						percentColor = colorCyan
						sizeColor = colorCyan
					}
					displayNum++
					displayIndex := displayNum

					// Keep the overview text-only. Emoji width and baselines vary
					// across terminals, while every row has the same navigation.
					hintLabel := ""
					if unusedTime := formatUnusedTime(entry.LastAccess); unusedTime != "" {
						hintLabel = fmt.Sprintf("%s%s%s", colorGray, unusedTime, colorReset)
						if m.width > 0 && m.width < nameWidth+barW+32+displayWidth(hintLabel) {
							hintLabel = ""
						}
					}

					if hintLabel == "" {
						fmt.Fprintf(&b, "%s%s%2d.%s %s %s%s%s  %s  %s %s%10s%s\n",
							entryPrefix, numColor, displayIndex, colorReset, bar, percentColor, percentStr, colorReset,
							divider, nameSegment, sizeColor, sizeText, colorReset)
					} else {
						fmt.Fprintf(&b, "%s%s%2d.%s %s %s%s%s  %s  %s %s%10s%s  %s\n",
							entryPrefix, numColor, displayIndex, colorReset, bar, percentColor, percentStr, colorReset,
							divider, nameSegment, sizeColor, sizeText, colorReset, hintLabel)
					}
				}
			} else {
				maxSize := maxDirEntrySize(m.entries)

				viewport := m.listViewport(false)
				indexWidth := max(2, len(strconv.Itoa(len(m.entries))))
				barW := calculateBarWidth(m.width)
				nameWidth := max(1, calculateNameWidth(m.width)-(indexWidth-2))
				start := max(m.offset, 0)
				end := min(start+viewport, len(m.entries))
				// On medium terminals (90-121 cols), calculateNameWidth expands
				// up to 60 cols before leaving room for trailing hints (🧹/>1yr).
				// Reserve just enough space for visible hints while keeping at
				// least 24 cols for the name column.
				var hintBuf [64]string
				var visibleHints []string
				if m.width >= 90 {
					visibleCount := end - start
					if visibleCount <= len(hintBuf) {
						visibleHints = hintBuf[:visibleCount]
					} else {
						visibleHints = make([]string, visibleCount)
					}
					maxHintWidth := 0
					for idx := start; idx < end; idx++ {
						label := entryHintLabel(m.entries[idx])
						visibleHints[idx-start] = label
						if hw := displayWidth(label); hw > maxHintWidth {
							maxHintWidth = hw
						}
					}
					if maxHintWidth > 0 {
						overflow := (indexWidth - 2) + nameWidth + barW + 37 + maxHintWidth - m.width
						if overflow > 0 {
							nameWidth = max(24, nameWidth-overflow)
						}
					}
				}

				for idx := start; idx < end; idx++ {
					entry := m.entries[idx]
					icon := "📄"
					if entry.IsDir {
						icon = "📁"
					}
					name := truncateMiddle(m.entryDisplayName(entry), nameWidth)
					paddedName := padName(name, nameWidth)

					sizeValue := max(entry.Size, 0)
					percent := 0.0
					if m.totalSize > 0 && entry.Size >= 0 {
						percent = float64(entry.Size) / float64(m.totalSize) * 100
					}
					percentKnown := entry.Size >= 0 && m.totalSize > 0 && entry.State == scanComplete && m.scanState == scanComplete
					percentStr := formatPercent(percent, percentKnown)

					bar := coloredProgressBar(sizeValue, maxSize, percent, barW)

					sizeColor := sizeColorForPercent(percent)
					size := sizeColumn(measuredSizeLabel(entry.Size, entry.State))
					if entry.Size < 0 {
						size = fmt.Sprintf("%s %s", spinnerFrames[m.spinner], "scanning")
						sizeColor = colorCyan
					}

					isMultiSelected := m.multiSelected != nil && m.multiSelected[entry.Path]
					selectIcon := fmt.Sprintf("%s○%s", colorGray, colorReset)
					nameColor := ""
					if isMultiSelected {
						selectIcon = fmt.Sprintf("%s●%s", colorGreen, colorReset)
						nameColor = colorGreen
					}

					entryPrefix := "   "
					nameSegment := fmt.Sprintf("%s %s", icon, paddedName)
					if nameColor != "" {
						nameSegment = fmt.Sprintf("%s%s %s%s", nameColor, icon, paddedName, colorReset)
					}
					numColor := ""
					percentColor := ""
					if !percentKnown {
						percentColor = colorGray
					}
					if idx == m.selected {
						entryPrefix = fmt.Sprintf(" %s%s▶%s ", colorCyan, colorBold, colorReset)
						if !isMultiSelected {
							nameSegment = fmt.Sprintf("%s%s %s%s", colorCyan, icon, paddedName, colorReset)
						}
						numColor = colorCyan
						percentColor = colorCyan
						sizeColor = colorCyan
					}

					displayIndex := idx + 1

					var hintLabel string
					if visibleHints != nil {
						hintLabel = visibleHints[idx-start]
					} else {
						hintLabel = entryHintLabel(entry)
					}
					if m.width > 0 && m.width < (indexWidth-2)+nameWidth+barW+37+displayWidth(hintLabel) {
						hintLabel = ""
					}
					activityMarker := fmt.Sprintf("%s|%s", colorGray, colorReset)
					if entry.IsDir && m.liveScanningPaths != nil && m.liveScanningPaths[entry.Path] {
						activityMarker = fmt.Sprintf("%s%s%s%s", colorCyan, colorBold, spinnerFrames[m.spinner], colorReset)
					}

					if hintLabel == "" {
						fmt.Fprintf(&b, "%s%s %s%*d.%s %s %s%s%s  %s  %s %s%10s%s\n",
							entryPrefix, selectIcon, numColor, indexWidth, displayIndex, colorReset, bar, percentColor, percentStr, colorReset,
							activityMarker, nameSegment, sizeColor, size, colorReset)
					} else {
						fmt.Fprintf(&b, "%s%s %s%*d.%s %s %s%s%s  %s  %s %s%10s%s  %s\n",
							entryPrefix, selectIcon, numColor, indexWidth, displayIndex, colorReset, bar, percentColor, percentStr, colorReset,
							activityMarker, nameSegment, sizeColor, size, colorReset, hintLabel)
					}
				}
			}
		}
	}

	fmt.Fprintln(&b)
	fmt.Fprintf(&b, "%s%s%s\n", colorGray, m.footerLine(), colorReset)
	if lines := m.deleteConfirmLines(); len(lines) > 0 {
		// The viewport keeps at least one list row. Even that can push the
		// confirmation below the screen, so let it use the whole terminal.
		if !m.deletePromptFits(lines) {
			return "Esc cancel | Resize"
		}
		if strings.Count(b.String(), "\n")+1+len(lines) > m.height {
			return strings.Join(lines, "\n")
		}
		fmt.Fprintln(&b)
		for _, line := range lines {
			fmt.Fprintln(&b, line)
		}
	} else if lines := m.deleteNoticeLines(); len(lines) > 0 {
		fmt.Fprintln(&b)
		for _, line := range lines {
			fmt.Fprintf(&b, "%s%s%s\n", colorYellow, line, colorReset)
		}
	}
	return b.String()
}

// A wide character needs two cells even on a line of its own.
func (m model) deletePromptFits(lines []string) bool {
	return m.width >= 2 && m.height > 0 && len(lines) <= m.height
}

// deleteConfirmLines formats the delete confirmation prompt (and any app
// bundle hint) wrapped to the terminal width so listViewport reserves the
// exact rows it takes on short or narrow terminals.
func (m model) deleteConfirmLines() []string {
	if !m.deleteConfirm || m.deleteTarget == nil || m.inOverviewMode() {
		return nil
	}
	var deleteCount int
	var totalDeleteSize int64
	deleteState := scanComplete
	hasAppBundle := false
	if m.showLargeFiles && len(m.largeMultiSelected) > 0 {
		deleteCount = len(m.largeMultiSelected)
		for path := range m.largeMultiSelected {
			for _, file := range m.largeFiles {
				if file.Path == path {
					totalDeleteSize += file.Size
					break
				}
			}
		}
	} else if !m.showLargeFiles && len(m.multiSelected) > 0 {
		deleteCount = len(m.multiSelected)
		totalDeleteSize, deleteState = m.selectedEntryMeasurement()
		for _, entry := range m.entries {
			if m.multiSelected[entry.Path] && isAppBundleEntry(entry) {
				hasAppBundle = true
				break
			}
		}
	}

	var prompt string
	if deleteCount > 1 {
		prompt = fmt.Sprintf("%sMove to Trash:%s %d items, %s  %sPress Enter to confirm  |  ESC cancel%s",
			colorRed, colorReset,
			deleteCount, measuredSizeLabel(totalDeleteSize, deleteState),
			colorGray, colorReset)
	} else {
		prompt = fmt.Sprintf("%sMove to Trash:%s %s, %s  %sPress Enter to confirm  |  ESC cancel%s",
			colorRed, colorReset,
			m.entryDisplayName(*m.deleteTarget), measuredSizeLabel(m.deleteTarget.Size, m.deleteTarget.State),
			colorGray, colorReset)
	}

	var hint string
	if deleteCount > 1 && hasAppBundle {
		hint = fmt.Sprintf("%sOnly the app bundle moves to Trash. Use mo uninstall <App> to also remove support files.%s",
			colorYellow, colorReset)
	} else if deleteCount <= 1 && isAppBundleEntry(*m.deleteTarget) {
		hint = fmt.Sprintf("%sApp bundle: only the bundle moves to Trash. Use %s to also remove its support files.%s",
			colorYellow, uninstallCommandForApp(m.deleteTarget.Name), colorReset)
	}

	wrap := func(text string) []string {
		if m.width > 0 {
			text = ansi.Wrap(text, m.width, "/")
			// A hyphen after a space that filled the row can land one cell
			// past the edge. Keep it in the name and count the extra row.
			text = ansi.Hardwrap(text, m.width, true)
		}
		return strings.Split(text, "\n")
	}

	lines := wrap(prompt)
	if hint != "" {
		lines = append(lines, wrap(hint)...)
	}
	return lines
}

// deleteNoticeLines wraps the Trash result notice to the terminal width. The
// renderer clips each line at the right edge, so one long line hid the refusal
// reason or log warning that follows a long path.
func (m model) deleteNoticeLines() []string {
	if m.deleteNotice == "" || m.inOverviewMode() || (m.deleteConfirm && m.deleteTarget != nil) {
		return nil
	}
	notice := m.deleteNotice
	if m.width > 0 {
		notice = ansi.Wrap(notice, m.width, "/")
	}
	return strings.Split(notice, "\n")
}

// listViewport is calculateViewport less the rows spent on active bottom
// prompts (delete confirmation or notice) and filter bars, so short terminals
// never push the confirmation line off-screen.
func (m model) listViewport(isLargeFiles bool) int {
	height := m.height
	if height > 0 {
		if lines := len(m.deleteConfirmLines()); lines > 0 {
			height = max(height-lines-1, 1)
		} else if lines := len(m.deleteNoticeLines()); lines > 0 {
			height = max(height-lines-1, 1)
		}
		if (isLargeFiles && (m.largeFiltering || m.largeFilter != "")) ||
			(!isLargeFiles && !m.inOverviewMode() && (m.entryFiltering || m.entryFilter != "")) {
			height = max(height-2, 1)
		}
	}
	return calculateViewport(height, isLargeFiles)
}

func (m model) writeOverviewStatus(b *strings.Builder) {
	const prompt = "Select a location to explore:"
	status := m.status
	inlineWidth := displayWidth(prompt) + 2 + displayWidth(spinnerFrames[m.spinner]) + 1 + displayWidth(status)
	if m.width > 0 && inlineWidth > m.width {
		fmt.Fprintf(b, "%s%s%s\n", colorGray, prompt, colorReset)
		status = truncateMiddle(status, max(0, m.width-displayWidth(spinnerFrames[m.spinner])-1))
	} else {
		fmt.Fprintf(b, "%s%s%s  ", colorGray, prompt, colorReset)
	}
	fmt.Fprintf(b, "%s%s%s%s %s\n\n", colorCyan, colorBold, spinnerFrames[m.spinner], colorReset, status)
}

// isAppBundleEntry reports whether a scanned entry is a macOS application
// bundle: a directory whose name ends in ".app". Contents are not inspected;
// the hint this powers is informational, so a false positive on a plain
// folder named like a bundle is harmless.
func isAppBundleEntry(entry dirEntry) bool {
	return entry.IsDir && strings.EqualFold(filepath.Ext(entry.Name), ".app")
}

// uninstallCommandForApp renders a shell-safe mo uninstall invocation for an
// app bundle name. Simple names stay unquoted; other printable names use POSIX
// single-quote escaping. Names that look like flags or contain control
// characters fall back to the generic placeholder.
func uninstallCommandForApp(name string) string {
	appName := strings.TrimSuffix(name, filepath.Ext(name))
	if appName == "" {
		appName = name
	}
	if appName == "" || strings.HasPrefix(appName, "-") || strings.IndexFunc(appName, unicode.IsControl) >= 0 {
		return "mo uninstall <App>"
	}
	if isShellSafeUnquotedAppName(appName) {
		return "mo uninstall " + appName
	}
	return "mo uninstall '" + strings.ReplaceAll(appName, "'", `'\''`) + "'"
}

func isShellSafeUnquotedAppName(name string) bool {
	for _, r := range name {
		if r >= 'a' && r <= 'z' ||
			r >= 'A' && r <= 'Z' ||
			r >= '0' && r <= '9' {
			continue
		}
		switch r {
		case '_', '-', '.', '+':
			continue
		default:
			return false
		}
	}
	return name != ""
}

func allOverviewEntriesPending(entries []dirEntry) bool {
	for _, entry := range entries {
		if entry.Size >= 0 {
			return false
		}
	}
	return true
}

func maxLargeFileSize(files []fileEntry) int64 {
	var maxSize int64 = 1
	for _, file := range files {
		if file.Size > maxSize {
			maxSize = file.Size
		}
	}
	return maxSize
}

func maxDirEntrySize(entries []dirEntry) int64 {
	var maxSize int64 = 1
	for _, entry := range entries {
		if entry.Size > maxSize {
			maxSize = entry.Size
		}
	}
	return maxSize
}

func sizeColorForPercent(percent float64) string {
	switch {
	case percent >= 50:
		return colorRed
	case percent >= 20:
		return colorYellow
	case percent >= 5:
		return colorBlue
	default:
		return colorGray
	}
}

func entryHintLabel(entry dirEntry) string {
	if entry.IsDir && isCleanableDir(entry.Path) {
		return fmt.Sprintf("%s🧹%s", colorYellow, colorReset)
	}
	if unusedTime := formatUnusedTime(entry.LastAccess); unusedTime != "" {
		return fmt.Sprintf("%s%s%s", colorGray, unusedTime, colorReset)
	}
	return ""
}

type footerHint struct {
	label    string
	priority int // 0 stays unless even core controls overflow; 1, 2, ... drop first when narrow
}

func fitFooterHints(maxWidth int, hints []footerHint) string {
	join := func(active []footerHint) string {
		parts := make([]string, len(active))
		for i, h := range active {
			parts[i] = h.label
		}
		return strings.Join(parts, " | ")
	}
	active := append([]footerHint(nil), hints...)
	if maxWidth <= 0 {
		return join(active)
	}
	for displayWidth(join(active)) > maxWidth {
		dropIdx := -1
		for i, h := range active {
			if h.priority <= 0 {
				continue
			}
			if dropIdx == -1 || h.priority < active[dropIdx].priority {
				dropIdx = i
			}
		}
		if dropIdx == -1 {
			break
		}
		active = append(active[:dropIdx], active[dropIdx+1:]...)
	}
	return join(active)
}

// The confirmation outlasts every optional hint, because the directory view
// has no other place that confirms a copy. It is not priority 0: a footer
// that has no room must drop it and not wrap.
const copyNoticePriority = 100

// Lowest priority, so the footer at 80 columns stays as it was before the
// copy key.
func (m model) copyHint() footerHint {
	if m.copyNotice != "" {
		return footerHint{m.copyNotice, copyNoticePriority}
	}
	return footerHint{"C Copy", 1}
}

func (m model) footerLine() string {
	if m.inOverviewMode() {
		if len(m.history) > 0 {
			return fitFooterHints(m.width, []footerHint{
				{"↑↓←→", 0},
				{"Enter", 5},
				{"R Refresh", 4},
				{"O Open", 3},
				{"P Preview", 2},
				m.copyHint(),
				{"F File", 1},
				{"Esc Back", 0},
				{"Q/Ctrl+C Quit", 0},
			})
		}
		return fitFooterHints(m.width, []footerHint{
			{"↑↓→", 0},
			{"Enter", 5},
			{"R Refresh", 4},
			{"O Open", 3},
			{"P Preview", 2},
			m.copyHint(),
			{"F File", 1},
			{"Esc/Q Quit", 0},
		})
	}
	if m.showLargeFiles {
		if m.largeFiltering {
			return fitFooterHints(m.width, []footerHint{
				{"Type to filter", 2},
				{"Enter Apply", 0},
				{"Esc Clear", 0},
				{"Ctrl+C Quit", 1},
			})
		}
		if m.largeFilter != "" {
			return fitFooterHints(m.width, []footerHint{
				{"↑↓←", 0},
				{"Space Select", 0},
				{"/ Edit", 4},
				{"Esc Clear filter", 0},
				{"O Open", 3},
				{"P Preview", 2},
				m.copyHint(),
				{"F File", 1},
				{"⌫ Del", 0},
				{"Q Quit", 0},
			})
		}
		delLabel := "⌫ Del"
		escLabel := "Esc Back"
		if selectCount := len(m.largeMultiSelected); selectCount > 0 {
			delLabel = fmt.Sprintf("⌫ Del %d", selectCount)
			escLabel = "Esc Clear"
		}
		return fitFooterHints(m.width, []footerHint{
			{"↑↓←", 0},
			{"Space Select", 0},
			{"/ Filter", 5},
			{"R Refresh", 4},
			{"O Open", 3},
			{"P Preview", 2},
			m.copyHint(),
			{"F File", 1},
			{delLabel, 0},
			{escLabel, 0},
			{"Q/Ctrl+C Quit", 0},
		})
	}
	if m.entryFiltering {
		return fitFooterHints(m.width, []footerHint{
			{"Type to filter", 2},
			{"Enter Apply", 0},
			{"Esc Clear", 0},
			{"Ctrl+C Quit", 1},
		})
	}
	if m.entryFilter != "" {
		return fitFooterHints(m.width, []footerHint{
			{"↑↓←→", 0},
			{"Enter", 4},
			{"Space Select", 0},
			{"/ Edit", 5},
			{"Esc Clear filter", 0},
			{"O Open", 3},
			{"P Preview", 2},
			m.copyHint(),
			{"F File", 1},
			{"⌫ Del", 0},
			{"Q Quit", 0},
		})
	}
	delLabel := "⌫ Del"
	escLabel := "Esc Back"
	if selectCount := len(m.multiSelected); selectCount > 0 {
		delLabel = fmt.Sprintf("⌫ Del %d", selectCount)
		escLabel = "Esc Clear"
	}
	hints := []footerHint{
		{"↑↓←→", 0},
		{"Space Select", 0},
		{"Enter", 5},
		{"/ Filter", 6},
		{"R Refresh", 4},
		{"O Open", 3},
		{"P Preview", 2},
		m.copyHint(),
		{"F File", 1},
		{delLabel, 0},
	}
	if largeFileCount := len(m.largeFiles); largeFileCount > 0 {
		hints = append(hints, footerHint{fmt.Sprintf("T Top %d", largeFileCount), 0})
	}
	hints = append(hints,
		footerHint{escLabel, 0},
		footerHint{"Q/Ctrl+C Quit", 0},
	)
	return fitFooterHints(m.width, hints)
}

// calculateViewport returns visible rows for the current terminal height.
func calculateViewport(termHeight int, isLargeFiles bool) int {
	if termHeight <= 0 {
		return defaultViewport
	}

	reserved := 6 // Header + footer
	if isLargeFiles {
		reserved = 5
	}

	available := termHeight - reserved

	if available < 1 {
		return 1
	}
	if available > 30 {
		return 30
	}

	return available
}

// writeScanErr wraps the scan error under its indent. The renderer clips each
// line at the right edge, which hid the reason that follows a long path.
func (m model) writeScanErr(b *strings.Builder) {
	msg := m.scanErr
	if m.width > 2 {
		msg = ansi.Wrap(msg, m.width-2, "/")
	}
	for line := range strings.SplitSeq(msg, "\n") {
		fmt.Fprintf(b, "  %s%s%s\n", colorYellow, line, colorReset)
	}
}
