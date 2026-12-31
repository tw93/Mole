// Package main provides the mo ai command for auditing and safely cleaning
// caches, logs, orphaned temp files, conversation databases, AI memory, and
// zombie background processes across local AI IDEs, desktop apps, and agents.
package main

import "time"

// Tier classifies the safety and data-impact level of a cleanup target.
type Tier int

const (
	// TierCaches covers safe regenerable caches, logs, crash dumps, and stale temp files.
	TierCaches Tier = 1
	// TierSessions covers opt-in closed conversation DBs, history, artifacts, and old backups.
	TierSessions Tier = 2
	// TierMemory covers opt-in cross-session AI memory, scratch workspaces, and zombie RAM cleanup.
	TierMemory Tier = 3
)

// String returns the human-readable tier label.
func (t Tier) String() string {
	switch t {
	case TierCaches:
		return "cache"
	case TierSessions:
		return "sessions"
	case TierMemory:
		return "memory"
	default:
		return "unknown"
	}
}

// Title returns the display heading for a tier.
func (t Tier) Title() string {
	switch t {
	case TierCaches:
		return "Tier 1 · Safe Caches, Logs & Temp"
	case TierSessions:
		return "Tier 2 · Sessions, History & Artifacts"
	case TierMemory:
		return "Tier 3 · AI Memory, Scratch Work & RAM"
	default:
		return "Unknown Tier"
	}
}

// Action describes what the cleaner should do for a finding.
type Action string

const (
	ActionDelete        Action = "delete"
	ActionTruncate      Action = "truncate"
	ActionSkipLocked    Action = "skip_locked"
	ActionSkipAncestor  Action = "skip_ancestor"
	ActionSkipProtected Action = "skip_protected"
	ActionStopProcess   Action = "stop_process"
)

// RuleEntry defines one target path or pattern inside an AppRule.
type RuleEntry struct {
	Path                string   `json:"path"`
	Category            string   `json:"category,omitempty"`
	OS                  []string `json:"os,omitempty"`
	Action              string   `json:"action,omitempty"` // "delete" (default) or "truncate"
	RequiresUnlocked    bool     `json:"requires_unlocked,omitempty"`
	DeadPIDSocket       bool     `json:"dead_pid_socket,omitempty"`
	SkipTodayLog        bool     `json:"skip_today_log,omitempty"`
	SkipActiveConv      bool     `json:"skip_active_conversation,omitempty"`
	RequireProcessGone  string   `json:"require_process_gone,omitempty"`
	ProtectUserDocs     bool     `json:"protect_user_docs,omitempty"`
	Warning             string   `json:"warning,omitempty"`
	ExcludeSubpathNames []string `json:"exclude_subpath_names,omitempty"`
}

// AppRule defines cleanup and preservation rules for one AI tool or temp scope.
type AppRule struct {
	ID              string      `json:"id"`
	Name            string      `json:"name"`
	ProcessPatterns []string    `json:"process_patterns,omitempty"`
	QuitAppName     string      `json:"quit_app_name,omitempty"`
	Tier1Caches     []RuleEntry `json:"tier1_caches,omitempty"`
	Tier2Sessions   []RuleEntry `json:"tier2_sessions,omitempty"`
	Tier3Memory     []RuleEntry `json:"tier3_memory,omitempty"`
	Preserve        []string    `json:"preserve,omitempty"`
}

// Registry holds all declarative app cleanup rules.
type Registry struct {
	Apps []AppRule `json:"apps"`
}

// Finding represents a single discovered cleanup item from a scan.
type Finding struct {
	ID           string  `json:"id"`
	AppID        string  `json:"app"`
	AppName      string  `json:"app_name"`
	Path         string  `json:"path"`
	Category     string  `json:"category"`
	Tier         Tier    `json:"tier"`
	Bytes        int64   `json:"bytes"`
	FileCount    int     `json:"file_count"`
	LockedByPID  []int32 `json:"locked_by_pid,omitempty"`
	LockedByName string  `json:"locked_by_name,omitempty"`
	IsAncestor   bool    `json:"is_ancestor,omitempty"`
	Action       Action  `json:"action"`
	SkipReason   string  `json:"skip_reason,omitempty"`
	Warning      string  `json:"warning,omitempty"`
	QuitAppName  string  `json:"quit_app_name,omitempty"`
	IsDir        bool    `json:"is_dir"`
}

// ProcessInfo describes a running AI app, helper, daemon, or zombie process.
type ProcessInfo struct {
	PID                int32    `json:"pid"`
	PPID               int32    `json:"ppid"`
	Name               string   `json:"name"`
	Exe                string   `json:"exe,omitempty"`
	Cmdline            string   `json:"cmdline,omitempty"`
	AppID              string   `json:"app,omitempty"`
	AppName            string   `json:"app_name,omitempty"`
	QuitAppName        string   `json:"quit_app_name,omitempty"`
	RSSBytes           uint64   `json:"rss_bytes"`
	RSSMB              float64  `json:"rss_mb"`
	UptimeSec          int64    `json:"uptime_sec"`
	IsAncestorOfRunner bool     `json:"is_ancestor_of_cleaner"`
	IsZombieShipIt     bool     `json:"is_zombie_shipit"`
	IsStaleDaemon      bool     `json:"is_stale_daemon"`
	IsBloatedRenderer  bool     `json:"is_bloated_renderer"`
	OpenDBPaths        []string `json:"open_db_paths,omitempty"`
	Reason             string   `json:"reason,omitempty"`
}

// AppSummary aggregates findings or cleanup results for one app.
type AppSummary struct {
	AppID        string `json:"app"`
	AppName      string `json:"app_name"`
	BeforeBytes  int64  `json:"before_bytes"`
	AfterBytes   int64  `json:"after_bytes"`
	FreedBytes   int64  `json:"freed_bytes"`
	ItemCount    int    `json:"item_count"`
	CleanedItems int    `json:"cleaned_items"`
	SkippedItems int    `json:"skipped_items"`
	LockedItems  int    `json:"locked_items"`
}

// ScanReport is the structured result of a scan across registered AI apps.
type ScanReport struct {
	ScannedAt    time.Time     `json:"scanned_at"`
	OS           string        `json:"os"`
	Tiers        []Tier        `json:"tiers"`
	Apps         []string      `json:"apps,omitempty"`
	Findings     []Finding     `json:"findings"`
	Summaries    []AppSummary  `json:"summaries"`
	Processes    []ProcessInfo `json:"processes,omitempty"`
	TotalBytes   int64         `json:"total_bytes"`
	Actionable   int64         `json:"actionable_bytes"`
	SkippedBytes int64         `json:"skipped_bytes"`
	TotalRAMMB   float64       `json:"total_ram_mb"`
	DiskFree     int64         `json:"disk_free_bytes"`
	PlanID       string        `json:"plan_id,omitempty"`
}

// DiscoverEntry describes an unregistered directory found by discover_unknown_bloat.
type DiscoverEntry struct {
	Path      string `json:"path"`
	Source    string `json:"source"`
	Name      string `json:"name"`
	Bytes     int64  `json:"bytes"`
	FileCount int    `json:"file_count"`
	IsAIHint  bool   `json:"is_ai_hint"`
}

// InspectChild describes one child returned by inspect_path.
type InspectChild struct {
	Name      string `json:"name"`
	Path      string `json:"path"`
	Bytes     int64  `json:"bytes"`
	IsDir     bool   `json:"is_dir"`
	Kind      string `json:"kind"` // "document", "database", "cache", "config", "other"
	Protected bool   `json:"protected"`
}

// InspectResult is the bounded directory summary returned by inspect_path.
type InspectResult struct {
	Path           string         `json:"path"`
	TotalBytes     int64          `json:"total_bytes"`
	FileCount      int            `json:"file_count"`
	DocumentCount  int            `json:"document_count"`
	CacheCount     int            `json:"cache_count"`
	DatabaseCount  int            `json:"database_count"`
	MaxDepth       int            `json:"max_depth"`
	Truncated      bool           `json:"truncated,omitempty"`
	ProtectedNote  string         `json:"protected_note,omitempty"`
	TopChildren    []InspectChild `json:"top_children"`
	HasUserDocs    bool           `json:"has_user_docs"`
	SafeSuggestion string         `json:"safe_suggestion"`
}

// CleanupPlan is a signed, time-bounded cleanup manifest validated before execution.
type CleanupPlan struct {
	PlanID         string    `json:"plan_id"`
	CreatedAt      time.Time `json:"created_at"`
	ExpiresAt      time.Time `json:"expires_at"`
	Items          []Finding `json:"items"`
	Protected      []Finding `json:"protected,omitempty"`
	QuitApps       []string  `json:"quit_apps,omitempty"`
	EstimatedBytes int64     `json:"estimated_bytes"`
	DryRunOnly     bool      `json:"dry_run_only,omitempty"`
}

// ItemOutcome records what happened to a single finding during execution.
type ItemOutcome struct {
	ID         string `json:"id"`
	AppID      string `json:"app"`
	Path       string `json:"path"`
	Action     Action `json:"action"`
	Status     string `json:"status"` // "cleaned", "truncated", "dry_run", "skipped", "failed"
	FreedBytes int64  `json:"freed_bytes"`
	Reason     string `json:"reason,omitempty"`
}

// CleanupResult is the before/after report produced by executing a plan or cleanup.
type CleanupResult struct {
	RunID          string        `json:"run_id"`
	PlanID         string        `json:"plan_id,omitempty"`
	ExecutedAt     time.Time     `json:"executed_at"`
	DryRun         bool          `json:"dry_run"`
	Summaries      []AppSummary  `json:"summaries"`
	Outcomes       []ItemOutcome `json:"outcomes"`
	TotalBefore    int64         `json:"total_before_bytes"`
	TotalAfter     int64         `json:"total_after_bytes"`
	TotalFreed     int64         `json:"total_freed_bytes"`
	CleanedCount   int           `json:"cleaned_count"`
	SkippedCount   int           `json:"skipped_count"`
	FailedCount    int           `json:"failed_count"`
	RAMFreedBytes  uint64        `json:"ram_freed_bytes"`
	StoppedPIDs    []int32       `json:"stopped_pids,omitempty"`
	DiskFreeBefore int64         `json:"disk_free_before_bytes"`
	DiskFreeAfter  int64         `json:"disk_free_after_bytes"`
	AuditWarning   string        `json:"audit_warning,omitempty"`
}
