// Package main provides the mo status command for real-time system monitoring.
package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/colorprofile"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

const (
	refreshInterval      = time.Second
	processWatchInterval = refreshInterval
	slowRefreshInterval  = 30 * time.Second
)

var (
	// Command-line flags
	jsonOutput       = flag.Bool("json", false, "output metrics as JSON instead of TUI")
	procCPUThreshold = flag.Float64("proc-cpu-threshold", 100, "alert when a process stays above this CPU percent")
	procCPUWindow    = flag.Duration("proc-cpu-window", 5*time.Minute, "continuous duration a process must exceed the CPU threshold")
	procCPUAlerts    = flag.Bool("proc-cpu-alerts", true, "enable persistent high-CPU process alerts")

	// Watch mode: stream NDJSON (one snapshot per line) from a single warm collector.
	watchMode     = flag.Bool("watch", false, "stream metrics continuously as newline-delimited JSON instead of the one-shot TUI/JSON")
	watchInterval = flag.String("interval", "", "with --watch, collection interval (e.g. 1s, 2s); defaults to 1s")
)

func shouldUseJSONOutput(forceJSON bool, stdout *os.File) bool {
	if forceJSON {
		return true
	}
	if stdout == nil {
		return false
	}
	info, err := stdout.Stat()
	if err != nil {
		return false
	}
	return (info.Mode() & os.ModeCharDevice) == 0
}

type tickMsg struct{}

// animTickMsg carries the generation of the chain that scheduled it, so a tick
// still in flight from before a hide/show toggle is dropped instead of
// running alongside the new chain.
type animTickMsg struct{ gen uint64 }

type model struct {
	collector     *Collector
	width         int
	height        int
	metrics       MetricsSnapshot
	errMessage    string
	schedule      collectionSchedule
	fullCollected bool
	lastUpdated   time.Time
	collecting    bool
	animFrame     int
	animGen       uint64 // current animation chain; ticks from older chains are dropped
	catHidden     bool   // true = hidden, false = visible
	cpuCores      int    // how many CPU cores to list; 0 = all
	metricsRev    uint64
	bodyCache     *statusBodyCache
}

type statusBodyCache struct {
	valid         bool
	rev           uint64
	width         int
	height        int
	cpuCores      int
	fullCollected bool
	catHidden     bool
	errMessage    string
	body          textBlock
}

// textBlock is rendered text split into lines, with each line's display
// width measured once. The card body is most of a frame, and an animation
// tick changes only the mascot above it.
type textBlock struct {
	lines  []string
	widths []int
	widest int
}

func newTextBlock(s string) textBlock {
	lines := strings.Split(s, "\n")
	block := textBlock{lines: lines, widths: make([]int, len(lines))}
	for i, line := range lines {
		block.widths[i] = ansi.StringWidth(line)
		block.widest = max(block.widest, block.widths[i])
	}
	return block
}

// joinBlocksLeft is lipgloss.JoinVertical(lipgloss.Left, ...) over measured
// blocks: every line padded with spaces to the widest. It also returns the
// line count, which lipgloss.Height would count again.
func joinBlocksLeft(blocks ...textBlock) (string, int) {
	if len(blocks) == 1 {
		return strings.Join(blocks[0].lines, "\n"), len(blocks[0].lines)
	}
	widest, lines, size := 0, 0, 0
	for _, block := range blocks {
		widest = max(widest, block.widest)
		lines += len(block.lines)
		for _, line := range block.lines {
			size += len(line) + 1
		}
	}
	var b strings.Builder
	b.Grow(size + lines*widest)
	for i, block := range blocks {
		for j, line := range block.lines {
			b.WriteString(line)
			for range widest - block.widths[j] {
				b.WriteByte(' ')
			}
			if i < len(blocks)-1 || j < len(block.lines)-1 {
				b.WriteByte('\n')
			}
		}
	}
	return b.String(), lines
}

// padViewToHeight ensures the rendered frame always overwrites the full
// terminal region by padding with empty lines up to the current height.
func padViewToHeight(view string, height int) string {
	if height <= 0 {
		return view
	}

	contentHeight := lipgloss.Height(view)
	if contentHeight >= height {
		return view
	}

	return view + strings.Repeat("\n", height-contentHeight)
}

func newModel() model {
	collector := NewCollector(processWatchOptionsFromFlags())
	collector.skipTUIUnused = true
	return model{
		collector: collector,
		catHidden: loadCatHidden(),
		cpuCores:  loadCPUCores(),
		bodyCache: &statusBodyCache{},
	}
}

func processWatchOptionsFromFlags() ProcessWatchOptions {
	return ProcessWatchOptions{
		Enabled:      *procCPUAlerts,
		CPUThreshold: *procCPUThreshold,
		Window:       *procCPUWindow,
	}
}

func validateFlags() error {
	if *procCPUThreshold < 0 {
		return fmt.Errorf("--proc-cpu-threshold must be >= 0")
	}
	if *procCPUWindow <= 0 {
		return fmt.Errorf("--proc-cpu-window must be > 0")
	}
	return nil
}

func (m model) Init() tea.Cmd {
	if m.catHidden {
		return tickAfter(0)
	}
	return tea.Batch(tickAfter(0), animTick(m.animGen))
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.KeyPressMsg:
		key := msg.String()
		// Enhanced terminals can send text even for modified key presses.
		if msg.Mod&(tea.ModCtrl|tea.ModAlt|tea.ModMeta|tea.ModHyper|tea.ModSuper) != 0 {
			key = msg.Keystroke()
		}
		switch key {
		case "q", "esc", "ctrl+c":
			return m, tea.Quit
		case "k":
			// Toggle cat visibility and persist preference
			m.catHidden = !m.catHidden
			saveCatHidden(m.catHidden)
			// Retire any tick still in flight; showing starts one fresh chain.
			m.animGen++
			if !m.catHidden {
				return m, animTick(m.animGen)
			}
			return m, nil
		case "c":
			// Cycle how many CPU cores the card lists (2 → 4 → 8 → all) and persist.
			m.cpuCores = nextCPUCores(m.cpuCores)
			saveCPUCores(m.cpuCores)
			return m, nil
		}
	case tea.WindowSizeMsg:
		m.width = msg.Width
		m.height = msg.Height
		return m, nil
	case tickMsg:
		if m.collecting {
			return m, nil
		}
		m.collecting = true
		return m, m.collectCmd(m.schedule.nextMode(time.Now()))
	case collectionResult:
		if msg.err != nil {
			m.errMessage = msg.err.Error()
		} else {
			m.errMessage = ""
		}
		if !msg.data.CollectedAt.IsZero() {
			m.metrics = msg.data
			m.lastUpdated = msg.data.CollectedAt
			m.metricsRev++
		}
		if msg.mode == collectionFull && msg.err == nil {
			m.fullCollected = true
		}
		m.collecting = false
		delay := m.schedule.recordCompletion(msg, refreshInterval)
		return m, tickAfter(delay)
	case animTickMsg:
		if m.catHidden || msg.gen != m.animGen {
			return m, nil
		}
		m.animFrame++
		return m, animTickWithSpeed(m.animGen, m.metrics.CPU.Usage)
	}
	return m, nil
}

func (m model) View() tea.View {
	view := tea.NewView(m.renderView())
	view.AltScreen = true
	return view
}

func (m model) renderView() string {
	if !m.schedule.hasSnapshot {
		return "Loading..."
	}

	termWidth := m.width
	if termWidth <= 0 {
		termWidth = 80
	}

	header, mole := renderHeader(m.metrics, m.errMessage, m.animFrame, termWidth, m.catHidden)
	alertBar := renderProcessAlertBar(
		m.metrics.ProcessAlerts,
		m.metrics.ProcessStale,
		m.metrics.ProcessCollectedAt,
		termWidth,
	)

	// Fast path for cat-animation ticks: cards, alert bar, and terminal size
	// stay fixed across frames, so reuse cached rendered card body.
	var body string
	if m.bodyCache != nil && m.bodyCache.valid &&
		m.bodyCache.rev == m.metricsRev &&
		m.bodyCache.width == termWidth &&
		m.bodyCache.height == m.height &&
		m.bodyCache.cpuCores == m.cpuCores &&
		m.bodyCache.fullCollected == m.fullCollected &&
		m.bodyCache.catHidden == m.catHidden &&
		m.bodyCache.errMessage == m.errMessage {
		blocks := []textBlock{newTextBlock(header)}
		if alertBar != "" {
			blocks = append(blocks, newTextBlock(alertBar))
		}
		if mole != "" {
			blocks = append(blocks, newTextBlock(mole))
		}
		blocks = append(blocks, m.bodyCache.body)
		output, lines := joinBlocksLeft(blocks...)
		if m.height > 0 && lines > m.height {
			return padViewToHeight(renderTerminalTooSmall(termWidth, m.height), m.height)
		}
		if lines < m.height {
			output += strings.Repeat("\n", m.height-lines)
		}
		return output
	}

	buildBody := func(cpuCores int) string {
		if termWidth <= 80 {
			cardWidth := termWidth
			if cardWidth > 2 {
				cardWidth -= 2
			}
			cards := buildCards(m.metrics, cardWidth, cpuCores, m.fullCollected)
			rendered := make([]string, 0, len(cards)*2)
			for i, c := range cards {
				if i > 0 {
					rendered = append(rendered, "")
				}
				rendered = append(rendered, renderCard(c, cardWidth))
			}
			return lipgloss.JoinVertical(lipgloss.Left, rendered...)
		}
		cardWidth := max(24, termWidth/2-4)
		cards := buildCards(m.metrics, cardWidth, cpuCores, m.fullCollected)
		return renderTwoColumns(cards, termWidth)
	}

	// Every extra core is another card row, and the frame has no scrollback: on
	// a 20-core Mac "all" adds ~18 lines and can overflow a short window.
	// Step the preference back down until the frame fits; the stored
	// preference is untouched, so a taller window gets it back.
	cpuCores := m.cpuCores
	body = buildBody(cpuCores)
	assembleOutput := func(cardBody string) string {
		parts := []string{header}
		if alertBar != "" {
			parts = append(parts, alertBar)
		}
		if mole != "" {
			parts = append(parts, mole)
		}
		parts = append(parts, cardBody)
		return lipgloss.JoinVertical(lipgloss.Left, parts...)
	}
	output := assembleOutput(body)
	for m.height > 0 && lipgloss.Height(output) > m.height && cpuCores != cpuCoresCycle[0] {
		cpuCores = smallerCPUCores(cpuCores)
		body = buildBody(cpuCores)
		output = assembleOutput(body)
	}
	if m.height > 0 && lipgloss.Height(output) > m.height {
		output = renderTerminalTooSmall(termWidth, m.height)
	}
	// The reduced body is reusable even when the frame shows the size hint.
	// The fast path still checks the assembled frame's height for each tick.
	if m.bodyCache != nil {
		m.bodyCache.valid = true
		m.bodyCache.rev = m.metricsRev
		m.bodyCache.width = termWidth
		m.bodyCache.height = m.height
		m.bodyCache.cpuCores = m.cpuCores
		m.bodyCache.fullCollected = m.fullCollected
		m.bodyCache.catHidden = m.catHidden
		m.bodyCache.errMessage = m.errMessage
		m.bodyCache.body = newTextBlock(body)
	}
	return padViewToHeight(output, m.height)
}

func (m model) collectCmd(mode collectionMode) tea.Cmd {
	return func() tea.Msg {
		return m.collector.collectMode(mode)
	}
}

func tickAfter(delay time.Duration) tea.Cmd {
	return tea.Tick(delay, func(time.Time) tea.Msg { return tickMsg{} })
}

func animTick(gen uint64) tea.Cmd {
	return tea.Tick(200*time.Millisecond, func(time.Time) tea.Msg { return animTickMsg{gen: gen} })
}

func animTickWithSpeed(gen uint64, cpuUsage float64) tea.Cmd {
	// Higher CPU = faster animation.
	interval := max(300-int(cpuUsage*2.5), 50)
	return tea.Tick(time.Duration(interval)*time.Millisecond, func(time.Time) tea.Msg { return animTickMsg{gen: gen} })
}

// runJSONMode collects metrics once and outputs as JSON.
func runJSONMode() {
	collector := NewCollector(processWatchOptionsFromFlags())

	data, err := collector.Collect()
	if code := writeJSONSnapshot(os.Stdout, os.Stderr, data, err); code != 0 {
		os.Exit(code)
	}
}

// writeJSONSnapshot follows the watch stream and the dashboard: one failed
// collector is reported on stderr, and the metrics that did succeed are still
// printed and exit 0. A snapshot with no core metrics, or an encoding error, fails.
func writeJSONSnapshot(stdout, stderr io.Writer, data MetricsSnapshot, err error) int {
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "status: collect failed: %v\n", err)
	}
	if !hasCoreMetrics(data) {
		if err == nil {
			_, _ = fmt.Fprintln(stderr, "status: collect failed: no metrics collected")
		}
		return 1
	}

	encoder := json.NewEncoder(stdout)
	encoder.SetIndent("", "  ")
	if err := encoder.Encode(data); err != nil {
		_, _ = fmt.Fprintf(stderr, "error encoding JSON: %v\n", err)
		return 1
	}
	return 0
}

// CollectedAt records the attempt even if every collector failed. Core metrics
// establish a usable sample; idle CPU and an empty process list are valid too.
func hasCoreMetrics(data MetricsSnapshot) bool {
	if data.CPU.LogicalCPU > 0 || data.Memory.Total > 0 || data.ProcessCollectedAt != nil {
		return true
	}
	for _, disk := range data.Disks {
		if disk.Total > 0 {
			return true
		}
	}
	return false
}

// runTUIMode runs the interactive terminal UI.
func runTUIMode() {
	// Lip Gloss already adapts the ANSI styles to the terminal's color profile.
	p := tea.NewProgram(newModel(), tea.WithColorProfile(colorprofile.TrueColor))
	if _, err := p.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "system status error: %v\n", err)
		os.Exit(1)
	}
}

func parseWatchInterval(raw string) (time.Duration, error) {
	if raw == "" {
		return refreshInterval, nil
	}

	d, err := time.ParseDuration(raw)
	if err != nil {
		return 0, fmt.Errorf("invalid --interval %q (want e.g. 1s, 2s): %w", raw, err)
	}
	if d <= 0 {
		return 0, fmt.Errorf("invalid --interval %q (must be > 0)", raw)
	}
	return d, nil
}

// usageText is the help every other Mole subcommand prints by hand. The Go flag
// package would otherwise render "Usage of /usr/local/bin/status-go:", naming a
// bundled binary the user never typed, so the text is written out here instead.
const usageText = `Usage: mo status [OPTIONS]

Monitor system health. Without options it opens the interactive dashboard, and
switches to a single JSON snapshot when stdout is not a terminal.

Options:
  --json                          Output one metrics snapshot as JSON
  --watch                         Stream snapshots as newline-delimited JSON
  --interval DURATION             With --watch, collection interval (default 1s)
  --proc-cpu-alerts               Enable high-CPU process alerts (default true)
  --proc-cpu-threshold PERCENT    Alert above this CPU percent (default 100)
  --proc-cpu-window DURATION      Time above the threshold before alerting (default 5m)
  -h, --help                      Show this help message

Examples:
  mo status                       Interactive dashboard
  mo status --json                One machine-readable snapshot
  mo status --watch --interval 2s Continuous NDJSON stream
`

// parseArgs applies Mole's CLI conventions to the flag package: help goes to
// stdout and exits 0, and a bad invocation goes to stderr and exits 1 the way
// every bash subcommand does, rather than the flag package's stderr-and-2.
// It returns the exit code and whether main should keep running.
func parseArgs(args []string, stdout, stderr io.Writer) (int, bool) {
	flag.CommandLine.Init("mo status", flag.ContinueOnError)
	// Parse must not print: this function decides which stream each message
	// belongs on, and the default handler writes usage to stderr for both.
	flag.CommandLine.SetOutput(io.Discard)
	flag.CommandLine.Usage = func() {}

	err := flag.CommandLine.Parse(args)
	// Parse stops at the first non-flag, so anything left over was never read.
	if err == nil && flag.CommandLine.NArg() > 0 {
		err = fmt.Errorf("unexpected argument: %s", flag.CommandLine.Arg(0))
	}
	switch {
	case errors.Is(err, flag.ErrHelp):
		_, _ = fmt.Fprint(stdout, usageText)
		return 0, false
	case err != nil:
		_, _ = fmt.Fprintln(stderr, err)
		_, _ = fmt.Fprintln(stderr, "Use 'mo status --help' for usage information")
		return 1, false
	}

	if err := validateFlags(); err != nil {
		_, _ = fmt.Fprintln(stderr, err)
		_, _ = fmt.Fprintln(stderr, "Use 'mo status --help' for usage information")
		return 1, false
	}
	return 0, true
}

// statusMaxProcs is the GOMAXPROCS mo status runs with. Its work is a burst
// of small collectors once a second, mostly waiting on the kernel and on
// child processes, which never hold a P. With one P per core (18 on an M5
// Pro) each burst wakes and parks many scheduler threads, a fifth of Mole's
// own CPU time; two keep a refresh as fast as with all cores, and one does
// not (collection and rendering then wait on each other). A GOMAXPROCS the
// user sets is kept.
func statusMaxProcs(fromEnv bool, current int) int {
	if fromEnv {
		return current
	}
	return min(current, 2)
}

func main() {
	runtime.GOMAXPROCS(statusMaxProcs(os.Getenv("GOMAXPROCS") != "", runtime.GOMAXPROCS(0)))
	if code, keepGoing := parseArgs(os.Args[1:], os.Stdout, os.Stderr); !keepGoing {
		os.Exit(code)
	}

	if *watchMode {
		interval, err := parseWatchInterval(*watchInterval)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			fmt.Fprintln(os.Stderr, "Use 'mo status --help' for usage information")
			os.Exit(1)
		}
		runWatchMode(interval)
		return
	}

	if shouldUseJSONOutput(*jsonOutput, os.Stdout) {
		runJSONMode()
	} else {
		runTUIMode()
	}
}

func activeAlerts(alerts []ProcessAlert) []ProcessAlert {
	var active []ProcessAlert
	for _, alert := range alerts {
		if alert.Status == "active" {
			active = append(active, alert)
		}
	}
	return active
}
