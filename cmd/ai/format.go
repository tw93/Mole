package main

import (
	"fmt"
	"io"
	"os"
	"strings"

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
	colorCyan       = "\033[0;36m"
	colorReset      = "\033[0m"
	colorBold       = "\033[1m"
)

func useColor() bool {
	return os.Getenv("NO_COLOR") == ""
}

func paint(code, text string) string {
	if !useColor() {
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

func fitCell(s string, width int) string {
	if width <= 0 {
		return ""
	}
	if ansi.StringWidth(s) > width {
		s = ansi.Truncate(s, width, "…")
	}
	pad := width - ansi.StringWidth(s)
	if pad > 0 {
		return s + strings.Repeat(" ", pad)
	}
	return s
}

func fitRight(s string, width int) string {
	if width <= 0 {
		return ""
	}
	if ansi.StringWidth(s) > width {
		s = ansi.Truncate(s, width, "…")
	}
	pad := width - ansi.StringWidth(s)
	if pad > 0 {
		return strings.Repeat(" ", pad) + s
	}
	return s
}

func renderScanTable(w io.Writer, report *ScanReport) {
	_, _ = fmt.Fprintln(w, paint(colorPurpleBold, "AI Storage Audit"))
	_, _ = fmt.Fprintf(w, "%s\n\n", paint(colorGray, fmt.Sprintf("OS: %s · Actionable: %s · Locked/Skipped: %s · AI RAM: %.1f MB · Disk Free: %s",
		report.OS,
		formatBytes(report.Actionable),
		formatBytes(report.SkippedBytes),
		report.TotalRAMMB,
		formatBytes(report.DiskFree),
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
	_, _ = fmt.Fprintln(w, strings.Repeat("─", 53))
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
			icon := paint(colorGreen, "•")
			note := ""
			switch f.Action {
			case ActionSkipAncestor:
				icon = paint(colorYellow, "◎")
				note = " " + paint(colorYellow, "[SKIPPED: hosting current terminal]")
			case ActionSkipLocked:
				icon = paint(colorYellow, "◎")
				note = " " + paint(colorYellow, "["+f.SkipReason+"]")
			case ActionSkipProtected:
				icon = paint(colorGray, "○")
				note = " " + paint(colorGray, "["+f.SkipReason+"]")
			case ActionTruncate:
				note = " " + paint(colorGray, "[truncate]")
			}
			_, _ = fmt.Fprintf(w, "  %s %s  %s  %s%s\n",
				icon,
				fitCell(f.AppID, 12),
				fitRight(formatBytes(f.Bytes), 9),
				f.Path,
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
		_, _ = fmt.Fprintln(w, strings.Repeat("─", 67))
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
	_, _ = fmt.Fprintln(w, strings.Repeat("─", 70))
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
	_, _ = fmt.Fprintln(w, strings.Repeat("─", 70))
	for _, e := range entries {
		hint := ""
		if e.IsAIHint {
			hint = paint(colorCyan, "AI")
		}
		_, _ = fmt.Fprintf(w, "%s  %s  %s  %s\n",
			fitRight(formatBytes(e.Bytes), 10),
			fitCell(e.Source, 13),
			fitCell(hint, 5),
			e.Path,
		)
	}
}
