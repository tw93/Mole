package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestCleanerDryRunRealExecutionTruncateAndLogs(t *testing.T) {
	home := t.TempDir()
	env := PathEnvForOS("darwin", home, filepath.Join(home, "tmp"))
	reg, err := ParseRegistryYAML(defaultRegistryYAML)
	if err != nil {
		t.Fatalf("ParseRegistryYAML: %v", err)
	}

	cacheFile := filepath.Join(home, ".claude", "cache", "entry.bin")
	histFile := filepath.Join(home, ".claude", "history.jsonl")
	settingsFile := filepath.Join(home, ".claude", "settings.json")
	mustWriteFile(t, cacheFile, strings.Repeat("a", 4096))
	mustWriteFile(t, histFile, "{\"prompt\":\"hello\"}\n{\"prompt\":\"world\"}\n")
	mustWriteFile(t, settingsFile, `{"theme":"dark"}`)

	mockProc := &mockProcessProvider{selfPID: 100}
	scanner := &Scanner{
		Env:   env,
		Guard: NewSafetyGuard(env),
		Proc:  &ProcessGuard{Provider: mockProc, Now: time.Now},
		Now:   time.Now,
	}
	cleaner := NewCleaner(env, scanner)

	report, err := scanner.Scan(context.Background(), reg, ScanOptions{
		Apps:  []string{"claude"},
		Tiers: []Tier{TierCaches, TierSessions},
	})
	if err != nil {
		t.Fatalf("Scan: %v", err)
	}

	var scannedIDs []string
	for _, f := range report.Findings {
		scannedIDs = append(scannedIDs, f.ID)
	}

	// Extra path trying to sneak in protected settings.json must be moved to plan.Protected.
	plan, err := cleaner.CreatePlan(context.Background(), reg, report, scannedIDs, []string{settingsFile}, nil)
	if err != nil {
		t.Fatalf("CreatePlan: %v", err)
	}
	if plan.PlanID == "" {
		t.Fatal("CreatePlan returned empty PlanID")
	}
	if len(plan.Protected) == 0 {
		t.Fatal("expected settings.json in plan.Protected")
	}

	// 1. Dry run leaves all files intact and writes ai-dry-run to operations.log.
	dryRes, err := cleaner.ExecutePlan(context.Background(), reg, plan, CleanOptions{DryRun: true})
	if err != nil {
		t.Fatalf("ExecutePlan(dryRun): %v", err)
	}
	if !dryRes.DryRun || dryRes.TotalFreed == 0 {
		t.Errorf("dry-run result unexpected: %+v", dryRes)
	}
	if _, err := os.Stat(cacheFile); err != nil {
		t.Errorf("dry-run deleted cache file: %v", err)
	}

	opLogBytes, err := os.ReadFile(filepath.Join(env.MoleLogDir, "operations.log"))
	if err != nil {
		t.Fatalf("read operations.log: %v", err)
	}
	if !strings.Contains(string(opLogBytes), "[ai-dry-run run=") {
		t.Errorf("operations.log missing ai-dry-run marker: %s", string(opLogBytes))
	}

	// 2. Real execution removes cache file, truncates history.jsonl to 0 bytes, preserves settings.json.
	realRes, err := cleaner.ExecutePlan(context.Background(), reg, plan, CleanOptions{DryRun: false})
	if err != nil {
		t.Fatalf("ExecutePlan(real): %v", err)
	}
	if realRes.CleanedCount < 2 || realRes.TotalFreed <= 0 {
		t.Errorf("real cleanup result unexpected: %+v", realRes)
	}
	if _, err := os.Stat(cacheFile); !os.IsNotExist(err) {
		t.Errorf("cache file still exists after cleanup")
	}
	histInfo, err := os.Stat(histFile)
	if err != nil {
		t.Fatalf("history.jsonl should still exist after truncation: %v", err)
	}
	if histInfo.Size() != 0 {
		t.Errorf("history.jsonl size = %d, want 0 after truncation", histInfo.Size())
	}
	if _, err := os.Stat(settingsFile); err != nil {
		t.Errorf("protected settings.json was removed: %v", err)
	}

	opLogBytes, err = os.ReadFile(filepath.Join(env.MoleLogDir, "operations.log"))
	if err != nil {
		t.Fatalf("read operations.log after real run: %v", err)
	}
	if !strings.Contains(string(opLogBytes), "REMOVED") || !strings.Contains(string(opLogBytes), "SKIPPED") {
		t.Errorf("operations.log missing REMOVED/SKIPPED rows: %s", string(opLogBytes))
	}
}

func TestPlanStoreSignatureAndExpiry(t *testing.T) {
	now := time.Date(2026, 12, 31, 10, 0, 0, 0, time.UTC)
	ps := NewPlanStore()
	ps.now = func() time.Time { return now }

	plan := ps.Save(&CleanupPlan{
		Items: []Finding{{ID: "id1", Path: "/tmp/a", Action: ActionDelete}},
	})
	if _, err := ps.Get(plan.PlanID); err != nil {
		t.Fatalf("Get valid plan failed: %v", err)
	}
	if _, err := ps.Get("plan-000000-tampered"); err == nil {
		t.Error("expected error for unknown/tampered plan_id")
	}

	// Advance past 5-minute TTL.
	now = now.Add(6 * time.Minute)
	if _, err := ps.Get(plan.PlanID); err == nil || !strings.Contains(err.Error(), "expired") {
		t.Errorf("expected expiry error after 6m, got %v", err)
	}
}

func TestAuditJSONLAutoRotatesAt1MB(t *testing.T) {
	home := t.TempDir()
	env := PathEnvForOS("linux", home, filepath.Join(home, "tmp"))
	auditPath := env.AuditLogPath()
	mustWriteFile(t, auditPath, strings.Repeat("x", auditMaxBytes+128))

	err := WriteAuditJSONL(env, AuditRecord{
		Timestamp:       time.Now().UTC(),
		RunID:           "test-rotate",
		TotalBytesFreed: 42,
	})
	if err != nil {
		t.Fatalf("WriteAuditJSONL: %v", err)
	}

	if _, err := os.Stat(auditPath + ".1"); err != nil {
		t.Fatalf("expected rotated %s.1 file: %v", auditPath, err)
	}
	newContent, err := os.ReadFile(auditPath)
	if err != nil {
		t.Fatalf("read new audit log: %v", err)
	}
	if !strings.Contains(string(newContent), "test-rotate") {
		t.Errorf("new audit.jsonl missing appended record: %s", string(newContent))
	}
}
