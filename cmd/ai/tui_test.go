package main

import (
	"strings"
	"testing"
)

func TestAITUIModelSelectionAndRendering(t *testing.T) {
	home := t.TempDir()
	env := PathEnvForOS("darwin", home, home)
	reg, err := ParseRegistryYAML(defaultRegistryYAML)
	if err != nil {
		t.Fatalf("ParseRegistryYAML: %v", err)
	}
	scanner := NewScanner(env)
	cleaner := NewCleaner(env, scanner)
	m := newAITUIModel(env, reg, scanner, cleaner)

	report := &ScanReport{
		OS:         "darwin",
		Actionable: 3000,
		TotalRAMMB: 420.5,
		Findings: []Finding{
			{ID: "f1", AppID: "claude", AppName: "Claude", Path: "/tmp/claude/cache", Tier: TierCaches, Bytes: 1000, Action: ActionDelete},
			{ID: "f2", AppID: "trae-cn", AppName: "Trae CN", Path: "/tmp/trae/database.db", Tier: TierSessions, Bytes: 2000, Action: ActionSkipLocked, SkipReason: "locked by Trae CN"},
			{ID: "f3", AppID: "antigravity", AppName: "Antigravity", Path: "/tmp/agy/implicit", Tier: TierMemory, Bytes: 2000, Action: ActionDelete},
		},
	}

	updated, _ := m.Update(aiTUIScanMsg{report: report})
	m = updated.(aiTUIModel)

	// Tier 1 should be auto-selected; Tier 2 locked and Tier 3 should not.
	if !m.selected["f1"] || m.selected["f2"] || m.selected["f3"] {
		t.Fatalf("initial selection = %v, want only f1 selected", m.selected)
	}

	// Attempting to select locked item f2 must refuse with statusNote.
	m.cursor = 1
	updated, _ = m.handleKey(" ")
	m = updated.(aiTUIModel)
	if m.selected["f2"] {
		t.Error("locked finding f2 should not be selectable")
	}
	if !strings.Contains(m.statusNote, "locked") {
		t.Errorf("statusNote = %q, want lock explanation", m.statusNote)
	}

	// Pressing '3' toggles Tier 3 selection.
	updated, _ = m.handleKey("3")
	m = updated.(aiTUIModel)
	if !m.selected["f3"] {
		t.Error("pressing '3' should select actionable Tier 3 item f3")
	}

	view := m.View().Content
	if !strings.Contains(view, "Mole AI Cleaner") || !strings.Contains(view, "[LOCKED]") || !strings.Contains(view, "420 MB") {
		t.Errorf("TUI View missing expected content:\n%s", view)
	}
}
