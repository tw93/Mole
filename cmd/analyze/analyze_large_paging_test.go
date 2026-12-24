//go:build darwin

package main

import (
	"testing"

	tea "charm.land/bubbletea/v2"
)

func TestLargeFilePagingUsesItsOwnViewport(t *testing.T) {
	// At height 15 Top files shows ten rows, while directories show nine.
	// Stay away from both ends so clamping cannot mask a wrong page step.
	m := model{height: 15, showLargeFiles: true, largeFiles: make([]fileEntry, 30), largeSelected: 10, largeOffset: 5}
	for _, step := range []struct {
		key  rune
		want int
	}{
		{tea.KeyPgDown, 15},
		{tea.KeyPgUp, 10},
	} {
		next, _ := m.updateKey(tea.KeyPressMsg{Code: step.key})
		m = next.(model)
		if m.largeSelected != step.want || step.want < m.largeOffset || step.want >= m.largeOffset+10 {
			t.Fatalf("key %d selected=%d offset=%d, want row %d visible", step.key, m.largeSelected, m.largeOffset, step.want)
		}
	}

}
