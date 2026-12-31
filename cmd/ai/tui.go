package main

import (
	"context"
	"fmt"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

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
	viewport := max(m.height-10, 5)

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

func (m aiTUIModel) View() tea.View {
	var b strings.Builder

	b.WriteString(paint(colorPurpleBold, "Mole AI Cleaner"))
	if m.report != nil {
		selCount, selBytes := m.selectedStats()
		headerMeta := fmt.Sprintf("  %s selected (%d) · Total: %s · AI RAM: %.0f MB",
			formatBytes(selBytes), selCount, formatBytes(m.report.Actionable), m.report.TotalRAMMB)
		b.WriteString(paint(colorGray, headerMeta))
	}
	b.WriteString("\n\n")

	if m.loading {
		frame := tuiSpinnerFrames[m.spinFrame%len(tuiSpinnerFrames)]
		elapsed := time.Since(m.startedAt).Seconds()
		fmt.Fprintf(&b, "%s Scanning local AI caches, databases, and processes... %s\n",
			paint(colorPurpleBold, frame), paint(colorGray, fmt.Sprintf("%.1fs · Q to quit", elapsed)))
		return tea.NewView(b.String())
	}
	if m.cleaning {
		frame := tuiSpinnerFrames[m.spinFrame%len(tuiSpinnerFrames)]
		fmt.Fprintf(&b, "%s Cleaning selected AI targets...\n", paint(colorPurpleBold, frame))
		return tea.NewView(b.String())
	}
	if m.errMsg != "" {
		b.WriteString(paint(colorRed, "Error: "+m.errMsg) + "\n")
		return tea.NewView(b.String())
	}
	if m.result != nil {
		renderCleanSummary(&b, m.result)
		b.WriteString("\n" + paint(colorGray, "R Rescan  |  Enter/Q Quit") + "\n")
		return tea.NewView(b.String())
	}
	if m.report == nil || len(m.report.Findings) == 0 {
		b.WriteString(paint(colorGreen, "✓ No AI bloat found across registered tools.") + "\n\n")
		b.WriteString(paint(colorGray, "R Rescan  |  Q Quit") + "\n")
		return tea.NewView(b.String())
	}

	viewport := max(m.height-10, 5)
	end := min(m.offset+viewport, len(m.report.Findings))
	pathWidth := max(m.width-44, 18)

	var lastTier Tier
	for i := m.offset; i < end; i++ {
		f := m.report.Findings[i]
		if f.Tier != lastTier {
			b.WriteString(paint(colorCyan, f.Tier.Title()) + "\n")
			lastTier = f.Tier
		}

		pointer := "  "
		if i == m.cursor {
			pointer = paint(colorPurpleBold, "➤ ")
		}

		box := "○"
		switch {
		case f.Action == ActionSkipAncestor || f.Action == ActionSkipLocked || f.Action == ActionSkipProtected:
			box = paint(colorYellow, "◎")
		case m.selected[f.ID]:
			box = paint(colorGreen, "●")
		}

		labelPath := f.Path
		if ansi.StringWidth(labelPath) > pathWidth {
			labelPath = ansi.TruncateLeft(labelPath, ansi.StringWidth(labelPath)-pathWidth+1, "…")
		}

		badge := ""
		switch f.Action {
		case ActionSkipAncestor:
			badge = " " + paint(colorYellow, "[HOSTING]")
		case ActionSkipLocked:
			badge = " " + paint(colorYellow, "[LOCKED]")
		case ActionSkipProtected:
			badge = " " + paint(colorGray, "[SAFE]")
		case ActionTruncate:
			badge = " " + paint(colorGray, "[TRUNC]")
		}

		fmt.Fprintf(&b, "%s%s %s  %s  %s%s\n",
			pointer,
			box,
			fitCell(f.AppID, 11),
			fitRight(formatBytes(f.Bytes), 9),
			labelPath,
			badge,
		)
	}

	b.WriteString("\n")
	if m.confirming {
		selCount, selBytes := m.selectedStats()
		b.WriteString(paint(colorYellow, fmt.Sprintf("Confirm cleanup of %d items (%s)? [Y/Enter confirm · N/Esc cancel]", selCount, formatBytes(selBytes))) + "\n")
	} else {
		if m.statusNote != "" {
			b.WriteString(paint(colorYellow, m.statusNote) + "\n")
		}
		b.WriteString(paint(colorGray, "↑↓ Move  |  Space Toggle  |  1/2/3 Tiers  |  A App  |  D Dry-run  |  Enter Clean  |  R Rescan  |  Q Quit") + "\n")
	}

	return tea.NewView(b.String())
}
