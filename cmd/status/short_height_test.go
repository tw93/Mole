package main

import (
	"bytes"
	"fmt"
	"regexp"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

func TestStatusViewFitsShortViewport(t *testing.T) {
	cpu := CPUStatus{Usage: 25, LogicalCPU: 20}
	for i := range 20 {
		cpu.PerCore = append(cpu.PerCore, float64(i))
	}
	snapshot := MetricsSnapshot{CPU: cpu, Memory: MemoryStatus{Total: 16 << 30, Used: 8 << 30, Available: 8 << 30}, Disks: []DiskStatus{{Mount: "/", Device: "/dev/disk3s1", Total: 100 << 30, Used: 50 << 30, Fstype: "apfs"}}, Network: []NetworkStatus{{Name: "en0", RxRateMBs: 1, TxRateMBs: 0.5}}, Batteries: []BatteryStatus{{Percent: 70, Status: "Discharging"}}}
	for _, width := range []int{120, 80} {
		for _, height := range []int{1, 10, 12, 20, 60} {
			t.Run(fmt.Sprintf("%dx%d", width, height), func(t *testing.T) {
				m := model{width: width, height: 60, schedule: collectionSchedule{hasSnapshot: true}, metrics: snapshot, cpuCores: 0, fullCollected: true}
				next, _ := m.Update(tea.WindowSizeMsg{Width: width, Height: height})
				m = next.(model)
				view := m.View().Content
				got := lipgloss.Height(view)
				t.Logf("frame=%d terminal=%d", got, height)
				if !strings.Contains(stripANSI(view), "Network") && !strings.Contains(stripANSI(view), "Terminal too small") {
					t.Fatal("neither dashboard nor resize guidance visible")
				}
				for line := range strings.SplitSeq(view, "\n") {
					if lipgloss.Width(line) > width {
						t.Fatal("frame exceeds terminal width")
					}
				}
				if m.cpuCores != 0 {
					t.Fatal("resize changed saved core preference")
				}
				grown, _ := m.Update(tea.WindowSizeMsg{Width: width, Height: 100})
				restored := grown.(model).View().Content
				if countCoreRows(restored) != 20 || lipgloss.Height(restored) != 100 || !strings.Contains(stripANSI(restored), "Network") || strings.Contains(restored, "Terminal too small") {
					t.Fatal("tall resize did not recover")
				}
				if got > height {
					t.Fatalf("frame overflows: %d lines for %d-row terminal", got, height)
				}
			})
		}
	}
}

// countCoreRows counts CPU card rows (Core1, Core2, ...).
var coreRowPattern = regexp.MustCompile(`Core[0-9]+`)

func countCoreRows(view string) int {
	return len(coreRowPattern.FindAllString(stripANSI(view), -1))
}

// The dashboard is read-only and its keys are in the README, so no key hint
// footer is drawn even when spare rows exist (maintainer 2026-12-08).
func TestStatusViewDrawsNoKeyHintFooter(t *testing.T) {
	cpu := CPUStatus{Usage: 25, LogicalCPU: 8}
	for i := range 8 {
		cpu.PerCore = append(cpu.PerCore, float64(i))
	}
	for _, width := range []int{120, 80, 40} {
		m := model{width: width, height: 200, schedule: collectionSchedule{hasSnapshot: true}, metrics: MetricsSnapshot{CPU: cpu}, fullCollected: true}
		for _, catHidden := range []bool{false, true} {
			m.catHidden = catHidden
			view := stripANSI(m.View().Content)
			if !strings.Contains(view, "CPU") {
				t.Fatalf("width %d: dashboard not rendered", width)
			}
			for _, hint := range []string{"Esc/Q Quit", "K Cat", "C Cores"} {
				if strings.Contains(view, hint) {
					t.Fatalf("width %d cat hidden %v: footer hint %q still drawn", width, catHidden, hint)
				}
			}
		}
	}
}

func TestStatusHeightFallbackFitsTinyWidths(t *testing.T) {
	for _, width := range []int{1, 2, 10, 30} {
		for _, height := range []int{1, 2, 10} {
			m := model{width: width, height: height, schedule: collectionSchedule{hasSnapshot: true}, catHidden: true}
			view := m.View().Content
			if lipgloss.Height(view) != height {
				t.Fatalf("%dx%d: rendered %d rows", width, height, lipgloss.Height(view))
			}
			for line := range strings.SplitSeq(view, "\n") {
				if lipgloss.Width(line) > width {
					t.Fatalf("%dx%d: line exceeds width: %q", width, height, line)
				}
			}
		}
	}
}

type heightTestRuntime struct{ model }

func (heightTestRuntime) Init() tea.Cmd {
	return tea.Quit
}

func TestStatusRendererShowsHeightFallback(t *testing.T) {
	for _, height := range []int{10, 60} {
		t.Run(fmt.Sprint(height), func(t *testing.T) {
			cpu := CPUStatus{Usage: 25, LogicalCPU: 20}
			for range 20 {
				cpu.PerCore = append(cpu.PerCore, 25)
			}
			m := model{width: 120, height: height, schedule: collectionSchedule{hasSnapshot: true}, metrics: MetricsSnapshot{CPU: cpu}, fullCollected: true}
			var out bytes.Buffer
			p := tea.NewProgram(heightTestRuntime{m}, tea.WithInput(nil), tea.WithOutput(&out), tea.WithWindowSize(m.width, m.height), tea.WithoutSignalHandler())
			if _, err := p.Run(); err != nil {
				t.Fatal(err)
			}
			_, screen, entered := strings.Cut(out.String(), ansi.SetModeAltScreenSaveCursor)
			frame, _, exited := strings.Cut(screen, ansi.ResetModeAltScreenSaveCursor)
			if !entered || !exited {
				t.Fatalf("renderer did not enter and restore the alternate screen: %q", out.String())
			}
			plain := stripANSI(frame)
			hasCPU := strings.Contains(plain, "CPU")
			t.Logf("renderer terminal=%d CPU title visible=%v", height, hasCPU)
			if hasCPU != (height == 60) {
				t.Fatalf("unexpected CPU visibility at height %d: %q", height, plain)
			}
			if strings.Contains(plain, "Terminal too small") != (height == 10) {
				t.Fatalf("unexpected resize guidance at height %d: %q", height, plain)
			}
		})
	}
}
