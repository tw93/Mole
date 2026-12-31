package main

import (
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"

	"github.com/charmbracelet/x/ansi"

	"github.com/tw93/mole/internal/units"
)

const (
	colorPurple     = "\033[0;35m"
	colorPurpleBold = "\033[1;35m"
	colorGray       = "\033[0;2m"
	colorRed        = "\033[0;31m"
	colorYellow     = "\033[0;33m"
	colorGreen      = "\033[0;32m"
	colorBlue       = "\033[0;34m"
	colorCyan       = "\033[0;36m"
	colorReset      = "\033[0m"
	colorBold       = "\033[1m"
	aiBarMaxWidth   = 18
)

// Left-aligned block elements matching cmd/analyze/format.go.
var subCellBlocks = [8]string{"", "▏", "▎", "▍", "▌", "▋", "▊", "▉"}

func useColor() bool {
	return os.Getenv("NO_COLOR") == ""
}

func paint(code, text string) string {
	if !useColor() || code == "" {
		return text
	}
	return code + text + colorReset
}

func formatBytes(n int64) string {
	return units.BytesSI(n)
}

func formatRAM(b uint64) string {
	return units.BytesBin(b)
}

func formatUptime(sec int64) string {
	if sec < 60 {
		return fmt.Sprintf("%ds", max(sec, 0))
	}
	mins := sec / 60
	if mins < 60 {
		return fmt.Sprintf("%dm", mins)
	}
	hours := mins / 60
	if hours < 24 {
		return fmt.Sprintf("%dh%dm", hours, mins%60)
	}
	days := hours / 24
	return fmt.Sprintf("%dd%dh", days, hours%24)
}

func displayWidth(s string) int {
	return ansi.StringWidth(s)
}

func displayPathWithHome(path, home string) string {
	if home == "" {
		return path
	}
	cleanHome := strings.TrimRight(filepath.ToSlash(filepath.Clean(home)), "/")
	cleanPath := filepath.ToSlash(filepath.Clean(path))
	if cleanPath == cleanHome {
		return "~"
	}
	if rest, ok := strings.CutPrefix(cleanPath, cleanHome+"/"); ok {
		return "~/" + rest
	}
	return path
}

// truncateMiddle trims the middle of a string using display cells so both the
// leading context and trailing filename stay distinct (matching cmd/analyze).
func truncateMiddle(s string, maxWidth int) string {
	maxWidth = max(0, maxWidth)
	if !utf8.ValidString(s) {
		s = strings.ToValidUTF8(s, "\uFFFD")
	}
	width := displayWidth(s)
	if width <= maxWidth {
		return s
	}
	if maxWidth < 10 {
		out := ansi.Truncate(s, maxWidth, "")
		if displayWidth(out) > maxWidth {
			return ansi.Truncate(ansi.Strip(s), maxWidth, "")
		}
		return out
	}
	head := (maxWidth - 3) / 3
	tail := maxWidth - 3 - head
	left := ansi.Truncate(s, head, "")
	for head > 0 && displayWidth(left) > head {
		head--
		left = ansi.Truncate(s, head, "")
	}
	cut := width - tail
	right := ansi.TruncateLeft(s, cut, "")
	for displayWidth(right) > tail {
		cut++
		right = ansi.TruncateLeft(s, cut, "")
	}
	out := left + "..." + right
	for displayWidth(out) > maxWidth && cut < width {
		cut++
		right = ansi.TruncateLeft(s, cut, "")
		out = left + "..." + right
	}
	if displayWidth(out) > maxWidth {
		return ansi.Truncate(ansi.Strip(out), maxWidth, "")
	}
	return out
}

// coloredProgressBar renders an 8-subcell proportional bar matching cmd/analyze.
func coloredProgressBar(value, maxValue int64, percent float64, width int) string {
	if width <= 0 {
		return ""
	}
	if value <= 0 || maxValue <= 0 {
		return strings.Repeat(" ", width)
	}

	var barColor string
	switch {
	case percent >= 50:
		barColor = colorRed
	case percent >= 20:
		barColor = colorYellow
	case percent >= 5:
		barColor = colorBlue
	default:
		barColor = colorGreen
	}

	eighths := max(int64(math.Round(float64(value)/float64(maxValue)*float64(width)*8)), 0)
	full := int(eighths / 8)
	remainder := int(eighths % 8)
	if full >= width {
		return paint(barColor, strings.Repeat("█", width))
	}
	if full == 0 && remainder == 0 {
		return paint(colorGray, subCellBlocks[1]+strings.Repeat(" ", width-1))
	}

	var bar strings.Builder
	bar.WriteString(strings.Repeat("█", full))
	drawn := full
	if remainder > 0 {
		bar.WriteString(subCellBlocks[remainder])
		drawn++
	}
	bar.WriteString(strings.Repeat(" ", width-drawn))
	return paint(barColor, bar.String())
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

func calculateAIBarWidth(termWidth int) int {
	if termWidth <= 0 {
		termWidth = 96
	}
	if termWidth < 74 {
		return 0
	}
	return min(aiBarMaxWidth, max(6, termWidth-68))
}

func fitCell(s string, width int) string {
	if width <= 0 {
		return ""
	}
	if displayWidth(s) > width {
		s = ansi.Truncate(s, width, "…")
	}
	pad := width - displayWidth(s)
	if pad > 0 {
		return s + strings.Repeat(" ", pad)
	}
	return s
}

func fitRight(s string, width int) string {
	if width <= 0 {
		return ""
	}
	if displayWidth(s) > width {
		s = ansi.Truncate(s, width, "…")
	}
	pad := width - displayWidth(s)
	if pad > 0 {
		return strings.Repeat(" ", pad) + s
	}
	return s
}

func renderScanTable(w io.Writer, report *ScanReport) {
	home, _ := os.UserHomeDir()
	_, _ = fmt.Fprintln(w)
	_, _ = fmt.Fprintf(w, "%s  %s\n",
		paint(colorPurpleBold, "AI Cleaner"),
		paint(colorGray, fmt.Sprintf("(%s free)", formatBytes(report.DiskFree))),
	)
	_, _ = fmt.Fprintf(w, "%s\n\n", paint(colorGray, fmt.Sprintf("OS: %s  |  Actionable: %s  |  Locked/Skipped: %s  |  AI RAM: %.1f MB",
		report.OS,
		formatBytes(report.Actionable),
		formatBytes(report.SkippedBytes),
		report.TotalRAMMB,
	)))

	if len(report.Summaries) == 0 {
		_, _ = fmt.Fprintln(w, paint(colorGreen, "✓ No AI cache or bloat found for the selected tiers"))
		return
	}

	_, _ = fmt.Fprintf(w, "%s  %s  %s  %s\n",
		fitCell("APP", 24),
		fitRight("SIZE", 10),
		fitRight("ITEMS", 6),
		fitRight("LOCKED", 7),
	)
	_, _ = fmt.Fprintln(w, paint(colorGray, strings.Repeat("─", 53)))
	for _, s := range report.Summaries {
		_, _ = fmt.Fprintf(w, "%s  %s  %s  %s\n",
			fitCell(s.AppName, 24),
			fitRight(formatBytes(s.BeforeBytes), 10),
			fitRight(fmt.Sprintf("%d", s.ItemCount), 6),
			fitRight(fmt.Sprintf("%d", s.LockedItems), 7),
		)
	}

	_, _ = fmt.Fprintln(w)
	for _, tier := range []Tier{TierCaches, TierSessions, TierMemory} {
		var tierItems []Finding
		for _, f := range report.Findings {
			if f.Tier == tier {
				tierItems = append(tierItems, f)
			}
		}
		if len(tierItems) == 0 {
			continue
		}
		_, _ = fmt.Fprintln(w, paint(colorCyan, "➤ "+tier.Title()))
		for _, f := range tierItems {
			icon := paint(colorGreen, "✓")
			note := ""
			switch f.Action {
			case ActionSkipAncestor:
				icon = paint(colorYellow, "◎")
				note = " " + paint(colorYellow, "(SKIPPED: hosting current terminal)")
			case ActionSkipLocked:
				icon = paint(colorYellow, "◎")
				note = " " + paint(colorYellow, "("+f.SkipReason+")")
			case ActionSkipProtected:
				icon = paint(colorGray, "○")
				note = " " + paint(colorGray, "("+f.SkipReason+")")
			case ActionTruncate:
				note = " " + paint(colorGray, "(truncate)")
			}
			_, _ = fmt.Fprintf(w, "  %s %s  %s  %s%s\n",
				icon,
				fitCell(f.AppID, 12),
				fitRight(formatBytes(f.Bytes), 9),
				displayPathWithHome(f.Path, home),
				note,
			)
		}
		_, _ = fmt.Fprintln(w)
	}
}

func renderCleanSummary(w io.Writer, res *CleanupResult) {
	title := "AI Cleanup Complete"
	if res.DryRun {
		title = "AI Cleanup Preview (Dry Run)"
	}
	_, _ = fmt.Fprintln(w)
	_, _ = fmt.Fprintln(w, paint(colorPurpleBold, title))
	_, _ = fmt.Fprintln(w)

	if len(res.Summaries) > 0 {
		_, _ = fmt.Fprintf(w, "%s  %s  %s  %s  %s\n",
			fitCell("APP", 22),
			fitRight("BEFORE", 10),
			fitRight("AFTER", 10),
			fitRight("FREED", 10),
			fitRight("LOCKED", 7),
		)
		_, _ = fmt.Fprintln(w, paint(colorGray, strings.Repeat("─", 67)))
		for _, s := range res.Summaries {
			_, _ = fmt.Fprintf(w, "%s  %s  %s  %s  %s\n",
				fitCell(s.AppName, 22),
				fitRight(formatBytes(s.BeforeBytes), 10),
				fitRight(formatBytes(s.AfterBytes), 10),
				fitRight(formatBytes(s.FreedBytes), 10),
				fitRight(fmt.Sprintf("%d", s.LockedItems), 7),
			)
		}
		_, _ = fmt.Fprintln(w)
	}

	_, _ = fmt.Fprintln(w, strings.Repeat("=", 70))
	if res.DryRun {
		_, _ = fmt.Fprintf(w, "Potential space freed: %s · %d items (%d skipped)\n",
			paint(colorGreen, formatBytes(res.TotalFreed)), res.CleanedCount, res.SkippedCount)
	} else {
		_, _ = fmt.Fprintf(w, "Freed: %s · %d items cleaned · %d skipped · %d failed\n",
			paint(colorGreen, formatBytes(res.TotalFreed)), res.CleanedCount, res.SkippedCount, res.FailedCount)
	}
	if res.RAMFreedBytes > 0 {
		_, _ = fmt.Fprintf(w, "RAM reclaimed: %s (%d processes stopped)\n", formatRAM(res.RAMFreedBytes), len(res.StoppedPIDs))
	}
	_, _ = fmt.Fprintf(w, "Disk free: %s -> %s\n", formatBytes(res.DiskFreeBefore), formatBytes(res.DiskFreeAfter))
	if res.AuditWarning != "" {
		_, _ = fmt.Fprintf(w, "%s\n", paint(colorYellow, "Warning: "+res.AuditWarning))
	}
	_, _ = fmt.Fprintln(w, strings.Repeat("=", 70))
}

func renderRAMTable(w io.Writer, procs []ProcessInfo) {
	_, _ = fmt.Fprintln(w)
	_, _ = fmt.Fprintln(w, paint(colorPurpleBold, "AI Processes & RAM"))
	_, _ = fmt.Fprintln(w)
	if len(procs) == 0 {
		_, _ = fmt.Fprintln(w, paint(colorGreen, "✓ No running AI tool processes detected"))
		return
	}
	_, _ = fmt.Fprintf(w, "%s  %s  %s  %s  %s\n",
		fitRight("PID", 7),
		fitCell("APP", 14),
		fitRight("RAM", 9),
		fitRight("UPTIME", 8),
		"STATUS",
	)
	_, _ = fmt.Fprintln(w, paint(colorGray, strings.Repeat("─", 70)))
	var totalRSS uint64
	for _, p := range procs {
		totalRSS += p.RSSBytes
		appLabel := p.AppID
		if appLabel == "" {
			appLabel = p.Name
		}
		status := p.Reason
		if status == "" {
			status = "active"
		}
		_, _ = fmt.Fprintf(w, "%s  %s  %s  %s  %s\n",
			fitRight(fmt.Sprintf("%d", p.PID), 7),
			fitCell(appLabel, 14),
			fitRight(formatRAM(p.RSSBytes), 9),
			fitRight(formatUptime(p.UptimeSec), 8),
			status,
		)
	}
	_, _ = fmt.Fprintf(w, "\nTotal AI process RAM: %s (%d processes)\n", formatRAM(totalRSS), len(procs))
}

func renderDiscoverTable(w io.Writer, entries []DiscoverEntry, minSize int64) {
	home, _ := os.UserHomeDir()
	_, _ = fmt.Fprintln(w)
	_, _ = fmt.Fprintln(w, paint(colorPurpleBold, "Unregistered Storage Discovery"))
	_, _ = fmt.Fprintf(w, "%s\n\n", paint(colorGray, fmt.Sprintf("Threshold: >= %s (TCC-safe depth-1 scan)", formatBytes(minSize))))
	if len(entries) == 0 {
		_, _ = fmt.Fprintln(w, paint(colorGreen, "✓ No large unregistered directories found"))
		return
	}
	_, _ = fmt.Fprintf(w, "%s  %s  %s  %s\n",
		fitRight("SIZE", 10),
		fitCell("SOURCE", 13),
		fitCell("HINT", 5),
		"PATH",
	)
	_, _ = fmt.Fprintln(w, paint(colorGray, strings.Repeat("─", 70)))
	for _, e := range entries {
		hint := ""
		if e.IsAIHint {
			hint = paint(colorCyan, "AI")
		}
		_, _ = fmt.Fprintf(w, "%s  %s  %s  %s\n",
			fitRight(formatBytes(e.Bytes), 10),
			fitCell(e.Source, 13),
			fitCell(hint, 5),
			displayPathWithHome(e.Path, home),
		)
	}
}
