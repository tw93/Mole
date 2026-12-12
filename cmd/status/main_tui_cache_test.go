package main

import (
	"testing"

	tea "charm.land/bubbletea/v2"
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
