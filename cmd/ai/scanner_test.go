package main

import (
	"context"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestRegistryParsesAllEightAppsAndMergesUserOverrides(t *testing.T) {
	home := t.TempDir()
	env := PathEnvForOS("darwin", home, filepath.Join(home, "tmp"))

	// Write a custom override adding Cursor without code changes.
	overridePath := filepath.Join(env.ConfigDir, "mole", "ai-rules.yaml")
	mustWriteFile(t, overridePath, `apps:
  - id: cursor
    name: "Cursor IDE"
    process_patterns:
      - "Cursor"
    tier1_caches:
      - path: "$APP_SUPPORT/Cursor/Cache/*"
        category: "cache"
    preserve:
      - "$APP_SUPPORT/Cursor/User/settings.json"
`)

	reg, raw, err := LoadRegistry(env)
	if err != nil {
		t.Fatalf("LoadRegistry: %v", err)
	}

	gotIDs := make(map[string]bool)
	for _, app := range reg.Apps {
		gotIDs[app.ID] = true
	}
	for _, want := range []string{"antigravity", "claude", "opencode", "trae-cn", "deepseek", "workbuddy", "codex", "tmp", "cursor"} {
		if !gotIDs[want] {
			t.Errorf("registry missing app %q", want)
		}
	}
	if !strings.Contains(raw, "Cursor IDE") {
		t.Error("combined raw registry YAML does not include user override")
	}
}

func TestExpandPathTemplateAcrossAllOperatingSystems(t *testing.T) {
	tmpl := "$APP_SUPPORT/antigravity/{Cache,GPUCache}/*"

	for _, tc := range []struct {
		osName     string
		wantSubstr string
	}{
		{"darwin", "Library/Application Support/antigravity/Cache"},
		{"linux", ".config/antigravity/Cache"},
		{"windows", "AppData/Roaming/antigravity/Cache"},
	} {
		t.Run(tc.osName, func(t *testing.T) {
			env := PathEnvForOS(tc.osName, "/fakehome", "/faketmp")
			paths := ExpandPathTemplate(tmpl, env)
			if len(paths) != 2 {
				t.Fatalf("ExpandPathTemplate(%s) returned %d paths, want 2: %v", tc.osName, len(paths), paths)
			}
			got := filepath.ToSlash(paths[0])
			if !strings.Contains(got, tc.wantSubstr) {
				t.Errorf("expanded path = %q, want substring %q", got, tc.wantSubstr)
			}
		})
	}
}

func TestScannerAllEightAppsWithLocksAndActiveConversation(t *testing.T) {
	home := t.TempDir()
	sysTmp := filepath.Join(home, "privtmp")
	env := PathEnvForOS("darwin", home, sysTmp)

	reg, err := ParseRegistryYAML(defaultRegistryYAML)
	if err != nil {
		t.Fatalf("ParseRegistryYAML: %v", err)
	}

	activeConvID := "11111111-2222-3333-4444-555555555555"
	closedConvID := "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

	// 1. Antigravity: Tier 1 cache + today log (skip) + old log (clean) + active & closed conversations + Tier 3 implicit.
	mustWriteFile(t, filepath.Join(env.AppSupport, "antigravity", "Cache", "blob1"), strings.Repeat("a", 2048))
	mustWriteFile(t, filepath.Join(home, ".gemini", "antigravity", "log", "2026-12-31.log"), "today log")
	oldLog := filepath.Join(home, ".gemini", "antigravity", "log", "2025-01-01.log")
	mustWriteFile(t, oldLog, "old log")
	mustWriteFile(t, filepath.Join(home, ".gemini", "antigravity", "conversations", activeConvID+".db"), "active db")
	mustWriteFile(t, filepath.Join(home, ".gemini", "antigravity", "conversations", closedConvID+".db"), "closed db")
	mustWriteFile(t, filepath.Join(home, ".gemini", "antigravity-cli", "history.jsonl"), "prompt1\nprompt2\n")
	mustWriteFile(t, filepath.Join(home, ".gemini", "antigravity", "implicit", "mem.bin"), "implicit")

	// 2. Claude: Tier 1 cache + plugin catalog cache + protected settings.json + Tier 2 sessions + Tier 3 memory.
	mustWriteFile(t, filepath.Join(home, ".claude", "cache", "c1"), "claude cache")
	mustWriteFile(t, filepath.Join(home, ".claude", "plugins", "plugin-catalog-cache.json"), "{}")
	mustWriteFile(t, filepath.Join(home, ".claude", "settings.json"), `{"secret":true}`)
	mustWriteFile(t, filepath.Join(home, ".claude", "projects", "proj1", "sess.jsonl"), "{}\n")
	mustWriteFile(t, filepath.Join(home, ".claude", "projects", "proj1", "memory", "MEMORY.md"), "memory")

	// 3. OpenCode: Tier 1 log + cache (excluding bin/) + locked opencode.db.
	mustWriteFile(t, filepath.Join(home, ".local", "share", "opencode", "log", "old.log"), "oc log")
	mustWriteFile(t, filepath.Join(home, ".cache", "opencode", "bin", "opencode"), "binary")
	mustWriteFile(t, filepath.Join(home, ".cache", "opencode", "tmpfile"), "temp")
	ocDB := filepath.Join(home, ".local", "share", "opencode", "opencode.db")
	mustWriteFile(t, ocDB, "sqlite")

	// 4. Trae CN: Tier 1 cache + locked AI agent DB + Tier 3 work/.
	mustWriteFile(t, filepath.Join(env.AppSupport, "Trae CN", "logs", "trae.log"), "trae log")
	traeDB := filepath.Join(env.AppSupport, "Trae CN", "ModularData", "ai-agent", "database.db")
	mustWriteFile(t, traeDB, "big db")
	mustWriteFile(t, filepath.Join(home, ".trae-cn", "work", "scratch1", "out.bin"), "scratch")

	// 5. DeepSeek Harness: Tier 1 cache + Tier 2 backup + history truncate.
	mustWriteFile(t, filepath.Join(env.AppSupport, "@deepseek-ai", "dsh-desktop", "Cache", "c1"), "dsh cache")
	mustWriteFile(t, filepath.Join(home, ".dsh.backup-20260101", "old"), "backup")
	mustWriteFile(t, filepath.Join(home, ".deepseek", "composer_history.txt"), "old prompt")

	// 6. WorkBuddy: Tier 1 telemetry + Tier 2 cache-backup (and protected sibling docx).
	mustWriteFile(t, filepath.Join(env.AppSupport, "WorkBuddy", "pending-telemetry", "t1.json"), "tel")
	mustWriteFile(t, filepath.Join(home, "WorkBuddy", "2026-01", "output", "cache-backup-1", "a.cache"), "wb cache")
	mustWriteFile(t, filepath.Join(home, "WorkBuddy", "2026-01", "output", "design.docx"), "keep me")

	// 7. Codex: Tier 1 cache + Tier 2 log.
	mustWriteFile(t, filepath.Join(env.AppSupport, "Codex", "Cache", "c1"), "codex cache")
	mustWriteFile(t, filepath.Join(home, ".codex", "log", "codex.log"), "codex log")

	// 8. System temp: dead PID socket (delete) + live PID socket (skip) + stale sandbox cache.
	deadSock := filepath.Join(sysTmp, "zeb_def_ipc_88888")
	liveSock := filepath.Join(sysTmp, "zeb_def_ipc_900")
	mustWriteFile(t, deadSock, "")
	mustWriteFile(t, liveSock, "")
	mustWriteFile(t, filepath.Join(sysTmp, ".sboxcache_123"), "sbox")

	now := time.Date(2026, 12, 31, 13, 0, 0, 0, time.UTC)
	mockProc := &mockProcessProvider{
		selfPID: 500,
		procs: []RawProcess{
			{PID: 1, PPID: 0, Name: "launchd"},
			{PID: 400, PPID: 1, Name: "Antigravity", Exe: "/Applications/Antigravity.app"},
			{PID: 500, PPID: 400, Name: "ai-go"},
			{PID: 800, PPID: 1, Name: "opencode", Cmdline: "opencode serve"},
			{PID: 900, PPID: 1, Name: "Trae CN", Exe: "/Applications/Trae CN.app"},
		},
		locks: map[string][]int32{
			filepath.Clean(ocDB):   {800},
			filepath.Clean(traeDB): {900},
		},
		openDBs: map[int32][]string{
			400: {filepath.Join(home, ".gemini", "antigravity", "conversations", activeConvID+".db")},
		},
	}

	scanner := &Scanner{
		Env: env,
		Guard: &SafetyGuard{
			Env: env,
			IsPIDAlive: func(pid int32) bool {
				return pid == 900
			},
		},
		Proc: &ProcessGuard{Provider: mockProc, Now: func() time.Time { return now }},
		Now:  func() time.Time { return now },
	}

	report, err := scanner.Scan(context.Background(), reg, ScanOptions{
		Tiers:      []Tier{TierCaches, TierSessions, TierMemory},
		IncludeTmp: true,
		Deep:       true,
	})
	if err != nil {
		t.Fatalf("Scan: %v", err)
	}

	// Verify every one of the 8 apps appears in Summaries.
	sumApps := make(map[string]bool)
	for _, s := range report.Summaries {
		sumApps[s.AppID] = true
	}
	for _, id := range []string{"antigravity", "claude", "opencode", "trae-cn", "deepseek", "workbuddy", "codex", "tmp"} {
		if !sumApps[id] {
			t.Errorf("Scan summaries missing app %q", id)
		}
	}

	byPath := make(map[string]Finding, len(report.Findings))
	for _, f := range report.Findings {
		byPath[filepath.Clean(f.Path)] = f
	}

	// Active conversation skipped; closed conversation deletable.
	if f, ok := byPath[filepath.Join(home, ".gemini", "antigravity", "conversations", activeConvID+".db")]; !ok || f.Action != ActionSkipLocked {
		t.Errorf("active conversation finding = %+v, want ActionSkipLocked", f)
	}
	if f, ok := byPath[filepath.Join(home, ".gemini", "antigravity", "conversations", closedConvID+".db")]; !ok || f.Action != ActionDelete {
		t.Errorf("closed conversation finding = %+v, want ActionDelete", f)
	}

	// Today's log skipped.
	if f, ok := byPath[filepath.Join(home, ".gemini", "antigravity", "log", "2026-12-31.log")]; !ok || f.Action != ActionSkipLocked {
		t.Errorf("today log finding = %+v, want ActionSkipLocked", f)
	}

	// Locked DBs marked skip_locked.
	if f, ok := byPath[filepath.Clean(ocDB)]; !ok || f.Action != ActionSkipLocked {
		t.Errorf("locked opencode.db finding = %+v, want ActionSkipLocked", f)
	}
	if f, ok := byPath[filepath.Clean(traeDB)]; !ok || f.Action != ActionSkipLocked {
		t.Errorf("locked trae database.db finding = %+v, want ActionSkipLocked", f)
	}

	// Dead socket deletable; live socket skipped.
	if f, ok := byPath[filepath.Clean(deadSock)]; !ok || f.Action != ActionDelete {
		t.Errorf("dead socket finding = %+v, want ActionDelete", f)
	}
	if f, ok := byPath[filepath.Clean(liveSock)]; !ok || f.Action != ActionSkipLocked {
		t.Errorf("live socket finding = %+v, want ActionSkipLocked", f)
	}

	// ~/.cache/opencode/bin excluded; settings.json never included; design.docx never included.
	if _, exists := byPath[filepath.Join(home, ".cache", "opencode", "bin")]; exists {
		t.Error("~/.cache/opencode/bin should be excluded from findings")
	}
	if _, exists := byPath[filepath.Join(home, ".claude", "settings.json")]; exists {
		t.Error("~/.claude/settings.json must never appear in findings")
	}
	if _, exists := byPath[filepath.Join(home, "WorkBuddy", "2026-01", "output", "design.docx")]; exists {
		t.Error("WorkBuddy design.docx must never appear in findings")
	}
}

func TestInspectPathAndDiscoverUnknownBloat(t *testing.T) {
	home := t.TempDir()
	env := PathEnvForOS("linux", home, filepath.Join(home, "tmp"))
	reg, err := ParseRegistryYAML(defaultRegistryYAML)
	if err != nil {
		t.Fatalf("ParseRegistryYAML: %v", err)
	}

	// Inspect mixed folder containing both user docs and cache-backup.
	mixed := filepath.Join(home, "WorkBuddy", "proj", "output")
	mustWriteFile(t, filepath.Join(mixed, "proposal.docx"), strings.Repeat("x", 1024))
	mustWriteFile(t, filepath.Join(mixed, "cache-backup-1", "blob.bin"), strings.Repeat("y", 4096))

	// Unregistered AI dotdir (~/.qwen) + TCC-protected dir (~/Library/Mail) + registered (~/.claude).
	mustWriteFile(t, filepath.Join(home, ".qwen", "cache", "weights.bin"), strings.Repeat("q", 4096))
	mustWriteFile(t, filepath.Join(home, ".claude", "cache", "c1"), strings.Repeat("c", 4096))
	mustWriteFile(t, filepath.Join(home, "Library", "Mail", "secret.mbox"), strings.Repeat("m", 8192))

	scanner := NewScanner(env)
	inspected, err := scanner.InspectPath(context.Background(), mixed, 3, 10)
	if err != nil {
		t.Fatalf("InspectPath: %v", err)
	}
	if !inspected.HasUserDocs || inspected.DocumentCount == 0 {
		t.Errorf("InspectPath did not flag user documents: %+v", inspected)
	}

	discovered, err := scanner.DiscoverUnknownBloat(context.Background(), reg, 1024)
	if err != nil {
		t.Fatalf("DiscoverUnknownBloat: %v", err)
	}
	foundQwen := false
	for _, d := range discovered {
		if d.Name == ".qwen" {
			foundQwen = true
			if !d.IsAIHint {
				t.Errorf(".qwen IsAIHint = false, want true")
			}
		}
		if d.Name == ".claude" {
			t.Errorf("registered .claude should not appear in unknown bloat")
		}
		if d.Name == "Mail" {
			t.Errorf("TCC-protected Mail must never appear in unknown bloat")
		}
	}
	if !foundQwen {
		t.Errorf("DiscoverUnknownBloat missed unregistered .qwen directory: %+v", discovered)
	}
}

func TestScannerCrossPlatformLinuxAndWindowsFiltering(t *testing.T) {
	reg, err := ParseRegistryYAML(defaultRegistryYAML)
	if err != nil {
		t.Fatalf("ParseRegistryYAML: %v", err)
	}

	for _, targetOS := range []string{"linux", "windows"} {
		t.Run(targetOS, func(t *testing.T) {
			home := t.TempDir()
			sysTmp := filepath.Join(home, "tmp")
			env := PathEnvForOS(targetOS, home, sysTmp)

			// Seed cross-OS caches (Claude, Antigravity AppSupport, Trae CN) AND a darwin-only path.
			mustWriteFile(t, filepath.Join(home, ".claude", "cache", "c1.bin"), "claude")
			mustWriteFile(t, filepath.Join(env.AppSupport, "antigravity", "Cache", "a1.bin"), "agy")
			mustWriteFile(t, filepath.Join(env.AppSupport, "Trae CN", "logs", "t1.log"), "trae")
			darwinOnly := filepath.Join(home, "Library", "WebKit", "com.google.GeminiMacOS", "WebsiteData", "w1")
			mustWriteFile(t, darwinOnly, "darwin-only")

			scanner := &Scanner{
				Env:   env,
				Guard: NewSafetyGuard(env),
				Proc:  &ProcessGuard{Provider: &mockProcessProvider{selfPID: 100}, Now: time.Now},
				Now:   time.Now,
			}
			report, err := scanner.Scan(context.Background(), reg, ScanOptions{
				Tiers:      []Tier{TierCaches},
				IncludeTmp: false,
			})
			if err != nil {
				t.Fatalf("Scan(%s): %v", targetOS, err)
			}
			if report.OS != targetOS {
				t.Errorf("report.OS = %q, want %q", report.OS, targetOS)
			}

			found := make(map[string]bool)
			for _, f := range report.Findings {
				found[f.AppID] = true
				if filepath.Clean(f.Path) == filepath.Clean(darwinOnly) {
					t.Errorf("%s scan matched darwin-only WebKit path %q", targetOS, darwinOnly)
				}
			}
			for _, app := range []string{"claude", "antigravity", "trae-cn"} {
				if !found[app] {
					t.Errorf("%s scan missed %q cache", targetOS, app)
				}
			}
		})
	}
}
