package main

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
)

// Match the shell and analyze spinner's centered 2x2 shape in lib/core/ui.sh.
var tuiSpinnerFrames = []string{"⠖", "⠲", "⠴", "⠦"}

type aiTUITickMsg time.Time

type aiTUIScanMsg struct {
	report *ScanReport
	err    error
}

type aiTUICleanMsg struct {
	result *CleanupResult
	err    error
}

type aiTUIModel struct {
	env        PathEnv
	reg        *Registry
	scanner    *Scanner
	cleaner    *Cleaner
	report     *ScanReport
	result     *CleanupResult
	selected   map[string]bool
	cursor     int
	offset     int
	width      int
	height     int
	loading    bool
	cleaning   bool
	confirming bool
	dryRun     bool
	errMsg     string
	statusNote string
	spinFrame  int
	startedAt  time.Time
}

func newAITUIModel(env PathEnv, reg *Registry, scanner *Scanner, cleaner *Cleaner) aiTUIModel {
	return aiTUIModel{
		env:       env,
		reg:       reg,
		scanner:   scanner,
		cleaner:   cleaner,
		selected:  make(map[string]bool),
		loading:   true,
		startedAt: time.Now(),
		width:     96,
		height:    28,
	}
}

func (m aiTUIModel) Init() tea.Cmd {
	return tea.Batch(m.scanCmd(), aiTUITickCmd())
}

func aiTUITickCmd() tea.Cmd {
	return tea.Tick(100*time.Millisecond, func(t time.Time) tea.Msg {
		return aiTUITickMsg(t)
	})
}

func (m aiTUIModel) scanCmd() tea.Cmd {
	scanner := m.scanner
	reg := m.reg
	return func() tea.Msg {
		ctx, cancel := context.WithTimeout(context.Background(), defaultScanTimeout)
		defer cancel()
		report, err := scanner.Scan(ctx, reg, ScanOptions{
			Tiers:      []Tier{TierCaches, TierSessions, TierMemory},
			IncludeTmp: true,
		})
		return aiTUIScanMsg{report: report, err: err}
	}
}

func (m aiTUIModel) executeCleanCmd(dryRun bool) tea.Cmd {
	cleaner := m.cleaner
	reg := m.reg
	report := m.report
	var ids []string
	for id, on := range m.selected {
		if on {
			ids = append(ids, id)
		}
	}
	return func() tea.Msg {
		plan, err := cleaner.CreatePlan(context.Background(), reg, report, ids, nil, nil)
		if err != nil {
			return aiTUICleanMsg{err: err}
		}
		res, err := cleaner.ExecutePlan(context.Background(), reg, plan, CleanOptions{DryRun: dryRun})
		return aiTUICleanMsg{result: res, err: err}
	}
}

func (m aiTUIModel) listViewport() int {
	// Reserve rows for leading blank line, title, subtitle, blank line,
	// blank line, footer, and optional confirm/status notice so the frame
	// never overflows the terminal height.
	reserved := 8
	if m.confirming || m.statusNote != "" {
		reserved += 2
	}
	return max(m.height-reserved, 5)
}

func (m aiTUIModel) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width = max(msg.Width, 40)
		m.height = max(msg.Height, 12)
		return m, nil

	case aiTUITickMsg:
		if m.loading || m.cleaning {
			m.spinFrame = (m.spinFrame + 1) % len(tuiSpinnerFrames)
			return m, aiTUITickCmd()
		}
		return m, nil

	case aiTUIScanMsg:
		m.loading = false
		if msg.err != nil {
			m.errMsg = msg.err.Error()
			return m, nil
		}
		m.report = msg.report
		m.result = nil
		m.errMsg = ""
		m.cursor = 0
		m.offset = 0
		m.selected = make(map[string]bool)
		// Default selection: safe actionable Tier 1 items only.
		for _, f := range msg.report.Findings {
			if f.Tier == TierCaches && (f.Action == ActionDelete || f.Action == ActionTruncate) {
				m.selected[f.ID] = true
			}
		}
		return m, nil

	case aiTUICleanMsg:
		m.cleaning = false
		m.confirming = false
		if msg.err != nil {
			m.errMsg = msg.err.Error()
			return m, nil
		}
		m.result = msg.result
		return m, nil

	case tea.KeyPressMsg:
		return m.handleKey(msg.String())
	}
	return m, nil
}

func (m aiTUIModel) handleKey(key string) (tea.Model, tea.Cmd) {
	if key == "ctrl+c" || key == "q" {
		return m, tea.Quit
	}
	if m.loading || m.cleaning {
		return m, nil
	}
	if m.result != nil {
		if key == "r" {
			m.loading = true
			m.startedAt = time.Now()
			m.result = nil
			return m, tea.Batch(m.scanCmd(), aiTUITickCmd())
		}
		if key == "esc" || key == "enter" {
			return m, tea.Quit
		}
		return m, nil
	}
	if m.confirming {
		switch key {
		case "y", "Y", "enter":
			m.cleaning = true
			m.startedAt = time.Now()
			return m, tea.Batch(m.executeCleanCmd(m.dryRun), aiTUITickCmd())
		case "n", "N", "esc":
			m.confirming = false
			m.statusNote = "Cancelled"
			return m, nil
		}
		return m, nil
	}

	if m.report == nil || len(m.report.Findings) == 0 {
		if key == "esc" {
			return m, tea.Quit
		}
		if key == "r" {
			m.loading = true
			m.startedAt = time.Now()
			return m, tea.Batch(m.scanCmd(), aiTUITickCmd())
		}
		return m, nil
	}

	total := len(m.report.Findings)
	viewport := m.listViewport()

	switch key {
	case "esc":
		return m, tea.Quit
	case "up", "k":
		if m.cursor > 0 {
			m.cursor--
			if m.cursor < m.offset {
				m.offset = m.cursor
			}
		}
	case "down", "j":
		if m.cursor < total-1 {
			m.cursor++
			if m.cursor >= m.offset+viewport {
				m.offset = m.cursor - viewport + 1
			}
		}
	case "pgup", "b":
		m.cursor = max(0, m.cursor-viewport)
		if m.cursor < m.offset {
			m.offset = m.cursor
		}
	case "pgdown", "f":
		m.cursor = min(total-1, m.cursor+viewport)
		if m.cursor >= m.offset+viewport {
			m.offset = m.cursor - viewport + 1
		}
	case " ", "space":
		f := m.report.Findings[m.cursor]
		if f.Action == ActionDelete || f.Action == ActionTruncate {
			m.selected[f.ID] = !m.selected[f.ID]
			m.statusNote = ""
		} else {
			m.statusNote = "Cannot select: " + f.SkipReason
		}
	case "1":
		m.toggleTier(TierCaches)
	case "2":
		m.toggleTier(TierSessions)
	case "3":
		m.toggleTier(TierMemory)
	case "a":
		curApp := m.report.Findings[m.cursor].AppID
		m.toggleApp(curApp)
	case "r":
		m.loading = true
		m.startedAt = time.Now()
		m.statusNote = ""
		return m, tea.Batch(m.scanCmd(), aiTUITickCmd())
	case "d":
		if m.selectedCount() > 0 {
			m.cleaning = true
			m.startedAt = time.Now()
			m.dryRun = true
			return m, tea.Batch(m.executeCleanCmd(true), aiTUITickCmd())
		}
		m.statusNote = "Select at least one item first"
	case "enter":
		if m.selectedCount() > 0 {
			m.confirming = true
			m.dryRun = false
			m.statusNote = ""
		} else {
			m.statusNote = "Select at least one item first"
		}
	}
	return m, nil
}

func (m *aiTUIModel) toggleTier(tier Tier) {
	if m.report == nil {
		return
	}
	allSelected := true
	anyActionable := false
	for _, f := range m.report.Findings {
		if f.Tier == tier && (f.Action == ActionDelete || f.Action == ActionTruncate) {
			anyActionable = true
			if !m.selected[f.ID] {
				allSelected = false
			}
		}
	}
	if !anyActionable {
		return
	}
	next := !allSelected
	for _, f := range m.report.Findings {
		if f.Tier == tier && (f.Action == ActionDelete || f.Action == ActionTruncate) {
			m.selected[f.ID] = next
		}
	}
}

func (m *aiTUIModel) toggleApp(appID string) {
	if m.report == nil {
		return
	}
	allSelected := true
	for _, f := range m.report.Findings {
		if f.AppID == appID && (f.Action == ActionDelete || f.Action == ActionTruncate) {
			if !m.selected[f.ID] {
				allSelected = false
			}
		}
	}
	next := !allSelected
	for _, f := range m.report.Findings {
		if f.AppID == appID && (f.Action == ActionDelete || f.Action == ActionTruncate) {
			m.selected[f.ID] = next
		}
	}
}

func (m aiTUIModel) selectedStats() (int, int64) {
	if m.report == nil {
		return 0, 0
	}
	var count int
	var total int64
	for _, f := range m.report.Findings {
		if m.selected[f.ID] {
			count++
			total += f.Bytes
		}
	}
	return count, total
}

func (m aiTUIModel) selectedCount() int {
	n, _ := m.selectedStats()
	return n
}

func (m aiTUIModel) footerLine() string {
	full := "↑↓ Move  |  Space Toggle  |  1/2/3 Tiers  |  A App  |  D Dry-run  |  Enter Clean  |  R Rescan  |  Q Quit"
	medium := "↑↓ Move | Space Toggle | 1/2/3 Tiers | D Dry-run | Enter Clean | Q Quit"
	compact := "↑↓ | Space | 1/2/3 | D Dry | Enter | Q Quit"
	switch {
	case m.width <= 0 || displayWidth(full) <= m.width:
		return full
	case displayWidth(medium) <= m.width:
		return medium
	default:
		return compact
	}
}

// View renders the TUI using Mole's full-screen alternate buffer convention
// (matching cmd/analyze/view.go and cmd/status/view.go).
func (m aiTUIModel) View() tea.View {
	view := tea.NewView(m.viewContent())
	view.AltScreen = true
	return view
}

func (m aiTUIModel) viewContent() string {
	var b strings.Builder
	fmt.Fprintln(&b)

	// Header matching cmd/analyze/view.go ("Analyze Disk  (302.1 GB free)").
	fmt.Fprint(&b, paint(colorPurpleBold, "AI Cleaner"))
	if m.report != nil {
		if m.report.DiskFree > 0 {
			fmt.Fprintf(&b, "  %s", paint(colorGray, fmt.Sprintf("(%s free)", formatBytes(m.report.DiskFree))))
		}
		selCount, selBytes := m.selectedStats()
		meta := fmt.Sprintf("  |  Selected: %s (%d)  |  AI RAM: %.0f MB",
			formatBytes(selBytes), selCount, m.report.TotalRAMMB)
		if m.width <= 0 || displayWidth("AI Cleaner  (999.9 GB free)"+meta) <= m.width {
			fmt.Fprint(&b, paint(colorGray, meta))
		} else {
			shortMeta := fmt.Sprintf("  |  %s (%d) · %.0f MB RAM", formatBytes(selBytes), selCount, m.report.TotalRAMMB)
			fmt.Fprint(&b, paint(colorGray, shortMeta))
		}
	}
	fmt.Fprintln(&b)

	if m.loading {
		frame := tuiSpinnerFrames[m.spinFrame%len(tuiSpinnerFrames)]
		elapsed := time.Since(m.startedAt).Seconds()
		fmt.Fprintf(&b, "%s Scanning local AI caches, databases, and processes... %s\n",
			paint(colorCyan+colorBold, frame),
			paint(colorGray, fmt.Sprintf("%.1fs", elapsed)),
		)
		fmt.Fprintln(&b)
		fmt.Fprintln(&b, paint(colorGray, "Q Quit"))
		return b.String()
	}

	if m.cleaning {
		frame := tuiSpinnerFrames[m.spinFrame%len(tuiSpinnerFrames)]
		actionLabel := "Cleaning selected AI targets"
		if m.dryRun {
			actionLabel = "Building dry-run preview"
		}
		fmt.Fprintf(&b, "%s %s, please wait...\n", paint(colorCyan+colorBold, frame), actionLabel)
		return b.String()
	}

	if m.errMsg != "" {
		fmt.Fprintf(&b, "\n  %s\n\n", paint(colorRed, "Error: "+m.errMsg))
		fmt.Fprintln(&b, paint(colorGray, "R Rescan  |  Q Quit"))
		return b.String()
	}

	if m.result != nil {
		renderCleanSummary(&b, m.result)
		fmt.Fprintln(&b)
		fmt.Fprintln(&b, paint(colorGray, "R Rescan  |  Enter/Q Quit"))
		return b.String()
	}

	if m.report == nil || len(m.report.Findings) == 0 {
		fmt.Fprintf(&b, "%s\n\n", paint(colorGray, "Select items to clean:"))
		fmt.Fprintf(&b, "  %s\n\n", paint(colorGreen, "✓ No AI cache or bloat found across registered tools"))
		fmt.Fprintln(&b, paint(colorGray, "R Rescan  |  Q Quit"))
		return b.String()
	}

	total := len(m.report.Findings)
	viewport := m.listViewport()
	start := max(m.offset, 0)
	end := min(start+viewport, total)

	subtitle := fmt.Sprintf("Select items to clean (%d–%d of %d · Total: %s):",
		start+1, end, total, formatBytes(m.report.TotalBytes))
	fmt.Fprintf(&b, "%s\n\n", paint(colorGray, subtitle))

	maxBytes := int64(1)
	for _, f := range m.report.Findings {
		if f.Bytes > maxBytes {
			maxBytes = f.Bytes
		}
	}

	indexWidth := max(2, len(strconv.Itoa(total)))
	barW := calculateAIBarWidth(m.width)
	divider := paint(colorGray, "|")

	// Fixed row columns:
	// entryPrefix(3) + selectIcon(1) + space(1) + index(indexWidth) + "."(1) + space(1)
	// + [bar(barW) + "  "(2)] + "|  "(3) + tierTag(3) + name(availName) + space(1) + size(10)
	fixedCols := 24 + indexWidth
	if barW > 0 {
		fixedCols += barW + 2
	}
	nameWidth := max(12, m.width-fixedCols)

	for idx := start; idx < end; idx++ {
		f := m.report.Findings[idx]
		isSelected := m.selected[f.ID]
		isCursor := idx == m.cursor
		isActionable := f.Action == ActionDelete || f.Action == ActionTruncate

		percent := 0.0
		if m.report.TotalBytes > 0 && f.Bytes > 0 {
			percent = float64(f.Bytes) / float64(m.report.TotalBytes) * 100
		}

		// Selection icon matching cmd/analyze/view.go.
		selectIcon := paint(colorGray, "○")
		nameColor := ""
		switch {
		case !isActionable:
			selectIcon = paint(colorYellow, "◎")
			nameColor = colorGray
		case isSelected:
			selectIcon = paint(colorGreen, "●")
			nameColor = colorGreen
		}

		entryPrefix := "   "
		numColor := ""
		sizeColor := sizeColorForPercent(percent)
		if isCursor {
			entryPrefix = " " + paint(colorCyan+colorBold, "▶") + " "
			if !isSelected {
				nameColor = colorCyan
			}
			numColor = colorCyan
			sizeColor = colorCyan
		}

		tierTag := fmt.Sprintf("T%d ", int(f.Tier))
		tierColor := colorGray
		switch f.Tier {
		case TierSessions:
			tierColor = colorBlue
		case TierMemory:
			tierColor = colorYellow
		}

		shortPath := displayPathWithHome(f.Path, m.env.Home)
		label := f.AppID + " · " + shortPath

		badgeText := ""
		badgeColor := colorGray
		switch f.Action {
		case ActionSkipAncestor:
			badgeText = "hosting"
			badgeColor = colorYellow
		case ActionSkipLocked:
			badgeText = "locked"
			badgeColor = colorYellow
		case ActionSkipProtected:
			badgeText = "protected"
			badgeColor = colorGray
		case ActionTruncate:
			badgeText = "truncate"
			badgeColor = colorGray
		}

		availName := nameWidth
		if badgeText != "" && availName > displayWidth(badgeText)+18 {
			availName -= displayWidth(badgeText) + 2
		} else {
			badgeText = ""
		}

		trimmedName := truncateMiddle(label, availName)
		paddedName := fitCell(trimmedName, availName)
		sizeText := fitRight(formatBytes(f.Bytes), 10)

		var row strings.Builder
		row.WriteString(entryPrefix)
		row.WriteString(selectIcon)
		row.WriteByte(' ')
		row.WriteString(paint(numColor, fmt.Sprintf("%*d.", indexWidth, idx+1)))
		row.WriteByte(' ')
		if barW > 0 {
			row.WriteString(coloredProgressBar(f.Bytes, maxBytes, percent, barW))
			row.WriteString("  ")
		}
		row.WriteString(divider)
		row.WriteString("  ")
		row.WriteString(paint(tierColor, tierTag))
		row.WriteString(paint(nameColor, paddedName))
		row.WriteByte(' ')
		row.WriteString(paint(sizeColor, sizeText))
		if badgeText != "" {
			row.WriteString("  ")
			row.WriteString(paint(badgeColor, badgeText))
		}
		b.WriteString(row.String())
		b.WriteByte('\n')
	}

	fmt.Fprintln(&b)
	fmt.Fprintln(&b, paint(colorGray, m.footerLine()))

	if m.confirming {
		selCount, selBytes := m.selectedStats()
		fmt.Fprintln(&b)
		fmt.Fprintf(&b, "%s  %s\n",
			paint(colorYellow, fmt.Sprintf("Clean %d selected items (%s)?", selCount, formatBytes(selBytes))),
			paint(colorGray, "Enter confirm  |  Esc cancel"),
		)
	} else if m.statusNote != "" {
		fmt.Fprintln(&b)
		fmt.Fprintln(&b, paint(colorYellow, m.statusNote))
	}

	return b.String()
}
