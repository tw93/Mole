package main

import (
	"os"
	"path/filepath"
	"runtime"
)

// PathEnv holds OS-resolved roots used to expand declarative registry rules
// across macOS, Linux, and Windows. Tests populate PathEnv directly to run
// completely inside temporary fixtures without touching the real home folder.
type PathEnv struct {
	OS             string
	Home           string
	AppSupport     string
	LocalAppData   string
	ConfigDir      string
	CacheDir       string
	DataDir        string
	StateDir       string
	DarwinCacheDir string
	DarwinTempDir  string
	SysTempDir     string
	MoleLogDir     string
}

// DefaultPathEnv resolves the platform directories for the running OS.
func DefaultPathEnv() PathEnv {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		home = os.Getenv("HOME")
	}
	if home == "" {
		home = os.Getenv("USERPROFILE")
	}
	return resolvePlatformPathEnv(home)
}

// PathEnvForOS builds a PathEnv for a specific target OS rooted at home and
// sysTmp. Useful for cross-OS registry expansion tests on any host OS.
func PathEnvForOS(goos, home, sysTmp string) PathEnv {
	if goos == "" {
		goos = runtime.GOOS
	}
	env := PathEnv{
		OS:         goos,
		Home:       home,
		SysTempDir: sysTmp,
	}
	switch goos {
	case "darwin":
		env.AppSupport = filepath.Join(home, "Library", "Application Support")
		env.LocalAppData = filepath.Join(home, "Library", "Caches")
		env.ConfigDir = filepath.Join(home, ".config")
		env.CacheDir = filepath.Join(home, ".cache")
		env.DataDir = filepath.Join(home, ".local", "share")
		env.StateDir = filepath.Join(home, ".local", "state")
		env.DarwinCacheDir = filepath.Join(sysTmp, "darwin-c")
		env.DarwinTempDir = filepath.Join(sysTmp, "darwin-t")
		env.MoleLogDir = filepath.Join(home, "Library", "Logs", "mole")
	case "windows":
		appData := filepath.Join(home, "AppData", "Roaming")
		localData := filepath.Join(home, "AppData", "Local")
		env.AppSupport = appData
		env.LocalAppData = localData
		env.ConfigDir = filepath.Join(home, ".config")
		env.CacheDir = filepath.Join(localData, "cache")
		env.DataDir = localData
		env.StateDir = localData
		env.DarwinCacheDir = filepath.Join(localData, "Temp")
		env.DarwinTempDir = sysTmp
		env.MoleLogDir = filepath.Join(localData, "mole", "logs")
	default: // linux and other unix
		env.AppSupport = filepath.Join(home, ".config")
		env.LocalAppData = filepath.Join(home, ".cache")
		env.ConfigDir = filepath.Join(home, ".config")
		env.CacheDir = filepath.Join(home, ".cache")
		env.DataDir = filepath.Join(home, ".local", "share")
		env.StateDir = filepath.Join(home, ".local", "state")
		env.DarwinCacheDir = env.CacheDir
		env.DarwinTempDir = sysTmp
		env.MoleLogDir = filepath.Join(env.StateDir, "mole")
	}
	return env
}

// UserRuleOverridePaths returns candidate user override registry files in
// preference order.
func (e PathEnv) UserRuleOverridePaths() []string {
	if e.ConfigDir == "" {
		return nil
	}
	return []string{
		filepath.Join(e.ConfigDir, "mole", "ai-rules.yaml"),
		filepath.Join(e.ConfigDir, "ai-cleaner", "rules.yaml"),
	}
}

// AuditLogPath returns the rotating JSONL audit log path.
func (e PathEnv) AuditLogPath() string {
	if custom := os.Getenv("MOLE_AI_AUDIT_LOG"); custom != "" {
		return custom
	}
	if e.StateDir != "" {
		return filepath.Join(e.StateDir, "mole", "ai-audit.jsonl")
	}
	return filepath.Join(e.MoleLogDir, "ai-audit.jsonl")
}

// LastReportPath returns the persisted JSON snapshot path read by the MCP
// last-report resource.
func (e PathEnv) LastReportPath() string {
	if e.StateDir != "" {
		return filepath.Join(e.StateDir, "mole", "ai-last-report.json")
	}
	return filepath.Join(e.MoleLogDir, "ai-last-report.json")
}
