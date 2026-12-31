package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSafetyGuardNeverDeleteAllowlist(t *testing.T) {
	home := t.TempDir()
	env := PathEnvForOS("darwin", home, filepath.Join(home, "tmp"))
	guard := NewSafetyGuard(env)

	protectedPaths := []string{
		filepath.Join(home, "Library", "Application Support", "antigravity", "Cookies"),
		filepath.Join(home, "Library", "Application Support", "antigravity", "Local Storage", "leveldb"),
		filepath.Join(home, ".gemini", "antigravity", "antigravity-oauth-token"),
		filepath.Join(home, ".gemini", "antigravity", "credential-user-scope"),
		filepath.Join(home, ".dsh", ".credentials.yaml"),
		filepath.Join(home, ".trae-cn", "trae-jwt-token"),
		filepath.Join(home, ".claude.json"),
		filepath.Join(home, ".claude", "settings.json"),
		filepath.Join(home, ".claude", "settings.local.json"),
		filepath.Join(home, ".gemini", "config", "config.json"),
		filepath.Join(home, ".gemini", "antigravity", "mcp_config.json"),
		filepath.Join(home, ".config", "opencode", "opencode.json"),
		filepath.Join(home, ".trae-cn", "user_rules.md"),
		filepath.Join(home, "Library", "Application Support", "Codex", "Default", "Preferences"),
		filepath.Join(home, ".gemini", "bin", "agy"),
		filepath.Join(home, ".gemini", "antigravity", "plugin_bin", "helper"),
		filepath.Join(home, ".trae-cn", "extensions", "my-ext"),
		filepath.Join(home, ".claude", "skills", "custom-skill"),
		filepath.Join(home, ".claude", "commands", "deploy.md"),
		filepath.Join(home, ".claude", "agents", "reviewer.md"),
		filepath.Join(home, ".claude", "hooks", "pre-commit.sh"),
		filepath.Join(home, ".trae-cn", "mcps", "server.json"),
		filepath.Join(home, ".dsh", "dsh-runtimes", "node22"),
		filepath.Join(home, ".dsh", "profiles", "desktop", "node_modules"),
		filepath.Join(home, ".claude", "plugins", "installed_plugins.json"),
		filepath.Join(home, ".claude", "plugins", "marketplaces", "official"),
		filepath.Join(home, ".claude", "projects", "demo", "memory", "MEMORY.md"), // protected below Tier 3
	}

	for _, p := range protectedPaths {
		allowed, reason := guard.CheckPath(p, TierSessions, nil, false)
		if allowed {
			t.Errorf("CheckPath(%q) = allowed, want protected refusal", p)
		}
		if reason == "" {
			t.Errorf("CheckPath(%q) returned empty refusal reason", p)
		}
	}

	// Replaceable plugin caches and .tmp files MUST remain cleanable in Tier 1.
	allowedCaches := []string{
		filepath.Join(home, ".claude", "plugins", "plugin-catalog-cache.json"),
		filepath.Join(home, ".claude", "plugins", "plugin-directory-cache-v2.json.tmp"),
		filepath.Join(home, ".claude", "plugins", "catalog.tmp"),
		filepath.Join(home, ".gemini", "antigravity", "cache", "marketplaces", "index.json"),
		filepath.Join(home, "Library", "Application Support", "antigravity", "Cache", "entry_1"),
	}
	for _, p := range allowedCaches {
		if allowed, reason := guard.CheckPath(p, TierCaches, nil, false); !allowed {
			t.Errorf("CheckPath(%q) = refused (%s), want allowed", p, reason)
		}
	}

	// Tier 3 explicitly permits MEMORY.md under memory/.
	memPath := filepath.Join(home, ".claude", "projects", "demo", "memory", "MEMORY.md")
	if allowed, reason := guard.CheckPath(memPath, TierMemory, nil, false); !allowed {
		t.Errorf("CheckPath(%q, TierMemory) = refused (%s), want allowed at Tier 3", memPath, reason)
	}
}

func TestSafetyGuardUserDocumentProtection(t *testing.T) {
	home := t.TempDir()
	env := PathEnvForOS("darwin", home, filepath.Join(home, "tmp"))
	guard := NewSafetyGuard(env)

	wbRoot := filepath.Join(home, "WorkBuddy")
	projectOut := filepath.Join(wbRoot, "2026-q1", "output")
	cacheBackup := filepath.Join(projectOut, "cache-backup-20260401")
	mixedBackup := filepath.Join(projectOut, "cache-backup-with-doc")

	mustMkdirAll(t, cacheBackup)
	mustMkdirAll(t, mixedBackup)
	mustWriteFile(t, filepath.Join(projectOut, "report.docx"), "important doc")
	mustWriteFile(t, filepath.Join(projectOut, "spec.pdf"), "important pdf")
	mustWriteFile(t, filepath.Join(projectOut, "notes.md"), "# notes")
	mustWriteFile(t, filepath.Join(cacheBackup, "chunk.bin"), "cache bytes")
	mustWriteFile(t, filepath.Join(mixedBackup, "contract.docx"), "do not delete")

	// Top-level ~/WorkBuddy, document files, non-cache folders, and cache-backup containing .docx must all be refused.
	for _, p := range []string{
		wbRoot,
		filepath.Join(projectOut, "report.docx"),
		filepath.Join(projectOut, "spec.pdf"),
		filepath.Join(projectOut, "notes.md"),
		projectOut,
		mixedBackup,
	} {
		if allowed, _ := guard.CheckPath(p, TierSessions, nil, true); allowed {
			t.Errorf("CheckPath(%q) = allowed, want user document refusal", p)
		}
	}

	// Clean cache-backup-* folder with only binary cache artifacts is allowed.
	if allowed, reason := guard.CheckPath(cacheBackup, TierSessions, nil, true); !allowed {
		t.Errorf("CheckPath(%q) = refused (%s), want allowed", cacheBackup, reason)
	}
}

func TestSafetyGuardProtectedSocketsTCCAndTraversal(t *testing.T) {
	home := t.TempDir()
	env := PathEnvForOS("darwin", home, filepath.Join(home, "tmp"))
	guard := NewSafetyGuard(env)

	refused := []string{
		"/private/tmp/.s.PGSQL.5432",
		"/private/tmp/mysql.sock",
		"/private/tmp/mysqlx.sock",
		"/private/tmp/com.apple.launchd.abc",
		"/private/tmp/com.google.Keystone",
		"/private/tmp/powerlog",
		filepath.Join(home, "Library", "Mail", "V10"),
		filepath.Join(home, "Library", "Messages", "chat.db"),
		filepath.Join(home, "Library", "Safari", "Bookmarks.plist"),
		filepath.Join(home, "Library", "Photos", "library"),
		filepath.Join(home, "Library", "Containers", "com.apple.Notes"),
		filepath.Join(home, ".claude", "cache", "..", "settings.json"),
		"/",
		home,
	}
	for _, p := range refused {
		if allowed, _ := guard.CheckPath(p, TierCaches, nil, false); allowed {
			t.Errorf("CheckPath(%q) = allowed, want refusal", p)
		}
	}
}

func TestSafetyGuardDeadPIDSocket(t *testing.T) {
	env := PathEnvForOS("darwin", t.TempDir(), t.TempDir())
	guard := &SafetyGuard{
		Env: env,
		IsPIDAlive: func(pid int32) bool {
			return pid == 4242
		},
	}

	if ok, _ := guard.ValidateDeadPIDSocket("/private/tmp/zeb_def_ipc_4242"); ok {
		t.Error("live PID socket was allowed, want refused")
	}
	if ok, reason := guard.ValidateDeadPIDSocket("/private/tmp/zeb_def_ipc_99999"); !ok {
		t.Errorf("dead PID socket was refused (%s), want allowed", reason)
	}
	if ok, _ := guard.ValidateDeadPIDSocket("/private/tmp/zeb_def_ipc_1"); ok {
		t.Error("PID 1 socket was allowed, want refused")
	}
	if ok, _ := guard.ValidateDeadPIDSocket("/private/tmp/zeb_def_ipc_notanumber"); ok {
		t.Error("malformed PID socket was allowed, want refused")
	}
}

func TestAncestorProcessSelfPreservationAndZombieDetection(t *testing.T) {
	reg, err := ParseRegistryYAML(defaultRegistryYAML)
	if err != nil {
		t.Fatalf("ParseRegistryYAML: %v", err)
	}

	now := time.Date(2026, 12, 31, 12, 0, 0, 0, time.UTC)
	fourDaysAgo := now.Add(-4 * 24 * time.Hour).UnixMilli()
	oneHourAgo := now.Add(-1 * time.Hour).UnixMilli()

	mock := &mockProcessProvider{
		selfPID: 500,
		procs: []RawProcess{
			{PID: 1, PPID: 0, Name: "launchd"},
			// Ancestor chain: 500 (mo ai) -> 400 (zsh) -> 300 (Antigravity.app) -> 1
			{PID: 300, PPID: 1, Name: "Antigravity", Exe: "/Applications/Antigravity.app/Contents/MacOS/Antigravity", RSSBytes: 300 << 20, CreateTime: oneHourAgo},
			{PID: 400, PPID: 300, Name: "zsh", Exe: "/bin/zsh"},
			{PID: 500, PPID: 400, Name: "ai-go", Exe: "/usr/local/bin/ai-go"},
			// Zombie ShipIt DeepSeek Harness
			{PID: 700, PPID: 1, Name: "DeepSeek Harness", Exe: "/var/folders/mx/abc/T/com.deepseek.dsh.ShipIt.xyz/DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness", RSSBytes: 410 << 20, CreateTime: fourDaysAgo},
			// Stale orphaned opencode serve daemon
			{PID: 701, PPID: 1, Name: "opencode", Cmdline: "opencode serve --port 4096", RSSBytes: 180 << 20, CreateTime: fourDaysAgo},
			// Bloated Trae CN renderer (>500 MB)
			{PID: 702, PPID: 1, Name: "Trae CN Helper", Exe: "/Applications/Trae CN.app/Contents/Frameworks/Trae CN Helper.app", RSSBytes: 620 << 20, CreateTime: fourDaysAgo},
		},
	}

	pg := &ProcessGuard{Provider: mock, Now: func() time.Time { return now }}
	procs, err := pg.ListAIProcesses(context.Background(), reg, false)
	if err != nil {
		t.Fatalf("ListAIProcesses: %v", err)
	}

	byPID := make(map[int32]ProcessInfo, len(procs))
	for _, p := range procs {
		byPID[p.PID] = p
	}

	if !byPID[300].IsAncestorOfRunner {
		t.Errorf("Antigravity PID 300 IsAncestorOfRunner = false, want true")
	}
	if !byPID[700].IsZombieShipIt {
		t.Errorf("DeepSeek ShipIt PID 700 IsZombieShipIt = false, want true")
	}
	if !byPID[701].IsStaleDaemon {
		t.Errorf("opencode serve PID 701 IsStaleDaemon = false, want true")
	}
	if !byPID[702].IsBloatedRenderer {
		t.Errorf("Trae CN PID 702 IsBloatedRenderer = false, want true")
	}

	// StopZombies must refuse ancestor PID 300 and stop ShipIt PID 700.
	stopped, reclaimed, notes, err := pg.StopZombies(context.Background(), reg, []int32{300, 700}, false, false)
	if err != nil {
		t.Fatalf("StopZombies: %v", err)
	}
	if len(stopped) != 1 || stopped[0] != 700 {
		t.Fatalf("stopped = %v, want [700]", stopped)
	}
	if reclaimed != 410<<20 {
		t.Errorf("reclaimed = %d, want %d", reclaimed, 410<<20)
	}
	if len(mock.stopped) != 1 || mock.stopped[0] != 700 {
		t.Errorf("provider StopProcess called with %v, want [700]", mock.stopped)
	}
	foundHostSkip := false
	for _, n := range notes {
		if strings.Contains(n, "SKIPPED (hosting current terminal)") {
			foundHostSkip = true
		}
	}
	if !foundHostSkip {
		t.Errorf("notes = %v, want ancestor SKIPPED (hosting current terminal) note", notes)
	}
}

type mockProcessProvider struct {
	selfPID int32
	procs   []RawProcess
	locks   map[string][]int32
	openDBs map[int32][]string
	stopped []int32
}

func (m *mockProcessProvider) SelfPID() int32 { return m.selfPID }
func (m *mockProcessProvider) ListProcesses(_ context.Context) ([]RawProcess, error) {
	return m.procs, nil
}
func (m *mockProcessProvider) OpenFileLocks(_ context.Context, paths []string) map[string][]int32 {
	out := make(map[string][]int32)
	for _, p := range paths {
		clean := filepath.Clean(p)
		if pids, ok := m.locks[clean]; ok {
			out[clean] = pids
		}
	}
	return out
}
func (m *mockProcessProvider) OpenDBPathsForPIDs(_ context.Context, pids []int32) map[int32][]string {
	out := make(map[int32][]string)
	for _, pid := range pids {
		if dbs, ok := m.openDBs[pid]; ok {
			out[pid] = dbs
		}
	}
	return out
}
func (m *mockProcessProvider) StopProcess(_ context.Context, proc ProcessInfo, _ bool) error {
	m.stopped = append(m.stopped, proc.PID)
	// Simulate process releasing its locks once stopped.
	for k, pids := range m.locks {
		var kept []int32
		for _, pid := range pids {
			if pid != proc.PID {
				kept = append(kept, pid)
			}
		}
		if len(kept) == 0 {
			delete(m.locks, k)
		} else {
			m.locks[k] = kept
		}
	}
	return nil
}

func mustMkdirAll(t *testing.T, dir string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("MkdirAll(%q): %v", dir, err)
	}
}

func mustWriteFile(t *testing.T, path, body string) {
	t.Helper()
	mustMkdirAll(t, filepath.Dir(path))
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatalf("WriteFile(%q): %v", path, err)
	}
}
