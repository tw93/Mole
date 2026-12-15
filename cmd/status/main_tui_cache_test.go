package main

import (
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/lipgloss"
)

// execAnimCmd runs a tea.Cmd (sleeping through tea.Tick) and returns the first
// animTickMsg it produces, descending into batches.
func execAnimCmd(t *testing.T, cmd tea.Cmd) (animTickMsg, bool) {
	t.Helper()
	if cmd == nil {
		return animTickMsg{}, false
	}
	switch msg := cmd().(type) {
	case animTickMsg:
		return msg, true
	case tea.BatchMsg:
		for _, c := range msg {
			if got, ok := execAnimCmd(t, c); ok {
				return got, true
			}
		}
	}
	return animTickMsg{}, false
}

// Hiding and showing the cat within one tick interval must not start a second
// animation chain while the first tick is still pending, or the cat runs at
// double speed (and faster with each extra toggle).
func TestModelQuickCatToggleKeepsOneAnimChain(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	k := tea.KeyPressMsg{Code: 'k', Text: "k"}

	var m tea.Model = model{bodyCache: &statusBodyCache{}}
	pending, ok := execAnimCmd(t, m.Init())
	if !ok {
		t.Fatal("Init() did not schedule an animation tick")
	}
	ticks := []animTickMsg{pending}

	// Two quick hide/show toggles while the Init tick is still in flight.
	for range 2 {
		m, _ = m.Update(k) // hide
		var cmd tea.Cmd
		m, cmd = m.Update(k) // show
		if msg, ok := execAnimCmd(t, cmd); ok {
			ticks = append(ticks, msg)
		}
	}

	// Deliver every tick that was in flight; each one that reschedules is a
	// live chain.
	live := 0
	startFrame := m.(model).animFrame
	for _, msg := range ticks {
		var cmd tea.Cmd
		m, cmd = m.Update(msg)
		if cmd != nil {
			live++
		}
	}
	if live != 1 {
		t.Fatalf("live animation chains after quick toggles = %d, want 1", live)
	}
	if got := m.(model).animFrame - startFrame; got != 1 {
		t.Fatalf("animation advanced %d frames for one tick interval, want 1", got)
	}
}

func TestModelStopsAnimTickWhenCatHidden(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	m := model{catHidden: true, bodyCache: &statusBodyCache{}}
	for _, msg := range []tea.Msg{
		animTickMsg{},
		tea.KeyReleaseMsg{Code: 'k', Text: "k"},
		tea.PasteMsg{Content: "k"},
		tea.KeyPressMsg{Code: 'k', Text: "k", Mod: tea.ModAlt},
	} {
		next, cmd := m.Update(msg)
		if !next.(model).catHidden || cmd != nil {
			t.Fatalf("%T should keep the cat hidden and animation stopped", msg)
		}
	}
	next, cmd := m.Update(tea.KeyPressMsg{Code: 'k', Text: "k"})
	if next.(model).catHidden || cmd == nil {
		t.Fatal("expected k to show the cat and schedule an animation tick")
	}
}

// An animation tick reuses the measured card body. Its frame must be the one
// a full render prints, byte for byte, with wide names, an alert bar, the cat
// shown or hidden, and a window that fits exactly or is too small.
func TestCachedAnimationFrameMatchesFullRender(t *testing.T) {
	m := planNarrowStatus()
	m.width, m.cpuCores = 120, 0
	m.metrics.CPU.PerCore = m.metrics.CPU.PerCore[:8]
	m.metrics.CPU.LogicalCPU = 8
	m.metrics.TopProcesses = []ProcessInfo{
		{PID: 1, Name: "睡眠", CPU: 90}, {PID: 2, Name: "node", CPU: 30}, {PID: 3, Name: "WindowServer", CPU: 12},
	}
	m.metrics.ProcessAlerts = []ProcessAlert{{PID: 1, Name: "睡眠", CPU: 90, Threshold: 80, Window: "5m", Status: "active"}}

	m.height = 0
	tall := len(strings.Split(m.renderView(), "\n"))
	for _, height := range []int{60, tall, tall - 1} {
		for _, catHidden := range []bool{false, true} {
			m.height, m.catHidden = height, catHidden
			m.bodyCache = &statusBodyCache{}
			m.renderView() // fills the cache
			for frame := range 40 {
				m.animFrame = frame
				full := m
				full.bodyCache = nil
				if got, want := m.renderView(), full.renderView(); got != want {
					t.Fatalf("height %d, cat hidden %v, frame %d: cached frame differs from a full render\ncached:\n%s\nfull:\n%s", height, catHidden, frame, got, want)
				}
			}
		}
	}
}

func TestJoinBlocksLeftMatchesLipgloss(t *testing.T) {
	cases := [][]string{
		{"header", "body"},
		{"", "a\nbb\n", "\x1b[1mbold\x1b[0m wide 睡眠"},
		{"one"},
		{"x\n", "\n\n", "é 👩‍💻"},
	}
	for _, parts := range cases {
		blocks := make([]textBlock, len(parts))
		for i, part := range parts {
			blocks[i] = newTextBlock(part)
		}
		got, lines := joinBlocksLeft(blocks...)
		want := lipgloss.JoinVertical(lipgloss.Left, parts...)
		if got != want || lines != lipgloss.Height(want) {
			t.Errorf("joinBlocksLeft(%q) = %q, %d lines; lipgloss gives %q, %d lines", parts, got, lines, want, lipgloss.Height(want))
		}
	}
}
