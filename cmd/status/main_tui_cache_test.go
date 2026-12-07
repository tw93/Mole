package main

import (
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func TestModelStopsAnimTickWhenCatHidden(t *testing.T) {
	m := model{catHidden: true, bodyCache: &statusBodyCache{}}
	if _, cmd := m.Update(animTickMsg{}); cmd != nil {
		t.Fatal("expected nil animTick cmd when catHidden is true")
	}
	next, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("k")})
	_ = next
	if cmd == nil {
		t.Fatal("expected animTick cmd when cat becomes visible")
	}
}
