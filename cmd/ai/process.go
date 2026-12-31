package main

import (
	"context"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/shirou/gopsutil/v4/process"
)

const (
	bloatedRendererRSSBytes = 500 * 1024 * 1024 // 500 MB RSS threshold
	bloatedUptimeSec        = 3 * 24 * 3600     // 3 days
	staleHubUptimeSec       = 12 * 3600         // 12 hours for stale agy --hub / opencode serve
)

// RawProcess is the minimal process snapshot collected from the OS (or a mock
// in unit tests) for ancestor protection, zombie detection, and RAM accounting.
type RawProcess struct {
	PID        int32
	PPID       int32
	Name       string
	Exe        string
	Cmdline    string
	RSSBytes   uint64
	CreateTime int64 // Unix milliseconds
}

// ProcessProvider abstracts host OS process & open-handle inspection so unit
// tests can simulate ancestor chains, ShipIt zombies, and locked SQLite DBs
// deterministically on any OS.
type ProcessProvider interface {
	SelfPID() int32
	ListProcesses(ctx context.Context) ([]RawProcess, error)
	OpenFileLocks(ctx context.Context, paths []string) map[string][]int32
	OpenDBPathsForPIDs(ctx context.Context, pids []int32) map[int32][]string
	StopProcess(ctx context.Context, proc ProcessInfo, force bool) error
}

// SystemProcessProvider implements ProcessProvider against the live OS.
type SystemProcessProvider struct{}

func (SystemProcessProvider) SelfPID() int32 {
	return int32(os.Getpid())
}

func (SystemProcessProvider) ListProcesses(ctx context.Context) ([]RawProcess, error) {
	return listProcessesOS(ctx)
}

func listProcessesGopsutil(ctx context.Context) ([]RawProcess, error) {
	procs, err := process.ProcessesWithContext(ctx)
	if err != nil {
		return nil, err
	}
	out := make([]RawProcess, 0, len(procs))
	for _, p := range procs {
		if ctx.Err() != nil {
			break
		}
		name, _ := p.NameWithContext(ctx)
		ppid, _ := p.PpidWithContext(ctx)
		exe, _ := p.ExeWithContext(ctx)
		cmdline, _ := p.CmdlineWithContext(ctx)
		var rss uint64
		if mem, memErr := p.MemoryInfoWithContext(ctx); memErr == nil && mem != nil {
			rss = mem.RSS
		}
		ct, _ := p.CreateTimeWithContext(ctx)
		out = append(out, RawProcess{
			PID:        p.Pid,
			PPID:       ppid,
			Name:       name,
			Exe:        exe,
			Cmdline:    cmdline,
			RSSBytes:   rss,
			CreateTime: ct,
		})
	}
	return out, nil
}

func (SystemProcessProvider) OpenFileLocks(ctx context.Context, paths []string) map[string][]int32 {
	return detectOpenFileLocks(ctx, paths)
}

func (SystemProcessProvider) OpenDBPathsForPIDs(ctx context.Context, pids []int32) map[int32][]string {
	return detectOpenDBPathsForPIDs(ctx, pids)
}

func (SystemProcessProvider) StopProcess(ctx context.Context, proc ProcessInfo, force bool) error {
	return gracefulStopProcess(ctx, proc, force)
}

// ProcessGuard encapsulates ancestor-chain self-preservation, zombie process
// detection, active conversation tracking, and open-handle lock lookup.
type ProcessGuard struct {
	Provider ProcessProvider
	Now      func() time.Time
}

// NewProcessGuard constructs a ProcessGuard using the live OS provider.
func NewProcessGuard() *ProcessGuard {
	return &ProcessGuard{
		Provider: SystemProcessProvider{},
		Now:      time.Now,
	}
}

// AncestorPIDSet walks PPID from SelfPID up to PID 1 (with cycle protection)
// and returns the set of all ancestor PIDs hosting the current cleaner process.
func (pg *ProcessGuard) AncestorPIDSet(procs []RawProcess) map[int32]bool {
	ppidByPID := make(map[int32]int32, len(procs))
	for _, p := range procs {
		ppidByPID[p.PID] = p.PPID
	}

	ancestors := make(map[int32]bool)
	cur := pg.Provider.SelfPID()
	for steps := 0; steps < 256 && cur > 1; steps++ {
		if ancestors[cur] {
			break
		}
		ancestors[cur] = true
		parent, ok := ppidByPID[cur]
		if !ok || parent <= 0 || parent == cur {
			break
		}
		cur = parent
	}
	return ancestors
}

// AncestorAppIDs returns the set of registry App IDs whose running processes
// include an ancestor of the cleaner (e.g., running inside Antigravity or Trae
// integrated terminal).
func (pg *ProcessGuard) AncestorAppIDs(aiProcs []ProcessInfo) map[string]bool {
	out := make(map[string]bool)
	for _, p := range aiProcs {
		if p.IsAncestorOfRunner && p.AppID != "" {
			out[p.AppID] = true
		}
	}
	return out
}

// ListAIProcesses identifies running processes belonging to registered AI apps
// and classifies ancestor protection, ShipIt zombies, stale daemons, and
// bloated renderers.
func (pg *ProcessGuard) ListAIProcesses(ctx context.Context, reg *Registry, includeOpenDBs bool) ([]ProcessInfo, error) {
	rawProcs, err := pg.Provider.ListProcesses(ctx)
	if err != nil {
		return nil, err
	}
	return pg.ListAIProcessesFromRaw(ctx, reg, rawProcs, includeOpenDBs), nil
}

// ListAIProcessesFromRaw classifies AI processes from an already-collected
// process snapshot so callers never pay for two full OS process scans.
func (pg *ProcessGuard) ListAIProcessesFromRaw(ctx context.Context, reg *Registry, rawProcs []RawProcess, includeOpenDBs bool) []ProcessInfo {
	ancestors := pg.AncestorPIDSet(rawProcs)
	now := pg.now()

	var matched []ProcessInfo
	var matchedPIDs []int32
	for _, rp := range rawProcs {
		app := matchProcessToApp(rp, reg)
		isShipIt := isZombieShipItProcess(rp)
		if app == nil && !isShipIt {
			continue
		}

		uptimeSec := int64(0)
		if rp.CreateTime > 0 {
			diff := now.Unix() - (rp.CreateTime / 1000)
			if diff > 0 {
				uptimeSec = diff
			}
		}

		info := ProcessInfo{
			PID:                rp.PID,
			PPID:               rp.PPID,
			Name:               rp.Name,
			Exe:                rp.Exe,
			Cmdline:            rp.Cmdline,
			RSSBytes:           rp.RSSBytes,
			RSSMB:              float64(rp.RSSBytes) / (1024 * 1024),
			UptimeSec:          uptimeSec,
			IsAncestorOfRunner: ancestors[rp.PID],
			IsZombieShipIt:     isShipIt,
			IsStaleDaemon:      isStaleAIDaemon(rp, uptimeSec),
			IsBloatedRenderer:  isBloatedRendererProcess(rp, uptimeSec),
		}
		if app != nil {
			info.AppID = app.ID
			info.AppName = app.Name
			info.QuitAppName = app.QuitAppName
		}
		info.Reason = classifyProcessReason(info)
		matched = append(matched, info)
		matchedPIDs = append(matchedPIDs, rp.PID)
	}

	if includeOpenDBs && len(matchedPIDs) > 0 {
		openDBs := pg.Provider.OpenDBPathsForPIDs(ctx, matchedPIDs)
		for i := range matched {
			if paths := openDBs[matched[i].PID]; len(paths) > 0 {
				sort.Strings(paths)
				matched[i].OpenDBPaths = paths
			}
		}
	}

	sort.Slice(matched, func(i, j int) bool {
		if matched[i].RSSBytes != matched[j].RSSBytes {
			return matched[i].RSSBytes > matched[j].RSSBytes
		}
		return matched[i].PID < matched[j].PID
	})

	return matched
}

// HasRunningProcess checks whether any running process matches pattern
// (case-insensitive substring of name, exe, or cmdline).
func (pg *ProcessGuard) HasRunningProcess(procs []RawProcess, pattern string) bool {
	needle := strings.ToLower(strings.TrimSpace(pattern))
	if needle == "" {
		return false
	}
	for _, p := range procs {
		if strings.Contains(strings.ToLower(p.Name), needle) ||
			strings.Contains(strings.ToLower(p.Exe), needle) ||
			strings.Contains(strings.ToLower(p.Cmdline), needle) {
			return true
		}
	}
	return false
}

var uuidPattern = regexp.MustCompile(`[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}`)

// ActiveConversationIDs detects currently active conversation UUIDs from
// environment variables and open file handles so active chats are never deleted.
func ActiveConversationIDs(locks map[string][]int32, aiProcs []ProcessInfo) map[string]bool {
	active := make(map[string]bool)
	for _, envKey := range []string{
		"ANTIGRAVITY_CONVERSATION_ID",
		"AGY_CONVERSATION_ID",
		"CLAUDE_SESSION_ID",
		"MOLE_AI_ACTIVE_CONVERSATION",
	} {
		if val := strings.TrimSpace(os.Getenv(envKey)); val != "" {
			active[strings.ToLower(val)] = true
		}
	}
	extractFromPath := func(p string) {
		slash := filepath.ToSlash(p)
		for _, id := range uuidPattern.FindAllString(slash, -1) {
			active[strings.ToLower(id)] = true
		}
	}
	for p, pids := range locks {
		if len(pids) > 0 {
			extractFromPath(p)
		}
	}
	for _, proc := range aiProcs {
		for _, dbPath := range proc.OpenDBPaths {
			extractFromPath(dbPath)
		}
		for _, id := range uuidPattern.FindAllString(proc.Cmdline, -1) {
			active[strings.ToLower(id)] = true
		}
	}
	return active
}

// ExtractConversationID extracts a UUID conversation identifier from a path if present.
func ExtractConversationID(path string) string {
	match := uuidPattern.FindString(filepath.ToSlash(path))
	return strings.ToLower(match)
}

// StopZombies stops verified non-ancestor zombie/stale AI processes and
// returns stopped PIDs, reclaimed RAM bytes, and any per-PID skip notes.
func (pg *ProcessGuard) StopZombies(ctx context.Context, reg *Registry, targetPIDs []int32, dryRun, force bool) ([]int32, uint64, []string, error) {
	aiProcs, err := pg.ListAIProcesses(ctx, reg, false)
	if err != nil {
		return nil, 0, nil, err
	}
	byPID := make(map[int32]ProcessInfo, len(aiProcs))
	for _, p := range aiProcs {
		byPID[p.PID] = p
	}

	var candidates []ProcessInfo
	var notes []string
	if len(targetPIDs) == 0 {
		for _, p := range aiProcs {
			if p.IsZombieShipIt || p.IsStaleDaemon {
				candidates = append(candidates, p)
			}
		}
	} else {
		for _, pid := range targetPIDs {
			proc, ok := byPID[pid]
			if !ok {
				notes = append(notes, "PID "+formatPID(pid)+": skipped (not a verified AI process)")
				continue
			}
			candidates = append(candidates, proc)
		}
	}

	var stopped []int32
	var reclaimed uint64
	for _, proc := range candidates {
		if proc.IsAncestorOfRunner {
			notes = append(notes, "PID "+formatPID(proc.PID)+" ("+proc.Name+"): SKIPPED (hosting current terminal)")
			continue
		}
		if !dryRun {
			if err := pg.Provider.StopProcess(ctx, proc, force); err != nil {
				notes = append(notes, "PID "+formatPID(proc.PID)+" ("+proc.Name+"): failed ("+err.Error()+")")
				continue
			}
		}
		stopped = append(stopped, proc.PID)
		reclaimed += proc.RSSBytes
	}
	return stopped, reclaimed, notes, nil
}

func (pg *ProcessGuard) now() time.Time {
	if pg.Now != nil {
		return pg.Now()
	}
	return time.Now()
}

func matchProcessToApp(rp RawProcess, reg *Registry) *AppRule {
	if reg == nil {
		return nil
	}
	nameL := strings.ToLower(rp.Name)
	exeL := strings.ToLower(rp.Exe)
	cmdL := strings.ToLower(rp.Cmdline)

	for i := range reg.Apps {
		app := &reg.Apps[i]
		for _, pat := range app.ProcessPatterns {
			p := strings.ToLower(pat)
			if p == "" {
				continue
			}
			// Avoid matching our own mo ai binary when its args mention an app name.
			if rp.PID == int32(os.Getpid()) {
				continue
			}
			if strings.Contains(exeL, p) || strings.Contains(nameL, p) || matchCommandToken(cmdL, p) {
				return app
			}
		}
	}
	return nil
}

func matchCommandToken(cmdline, pattern string) bool {
	if strings.Contains(pattern, " ") || strings.Contains(pattern, "/") {
		return strings.Contains(cmdline, pattern)
	}
	for _, field := range strings.Fields(cmdline) {
		base := strings.ToLower(filepath.Base(field))
		if base == pattern || strings.HasPrefix(base, pattern+".") {
			return true
		}
	}
	return false
}

func isZombieShipItProcess(rp RawProcess) bool {
	combined := strings.ToLower(rp.Exe + " " + rp.Cmdline)
	return strings.Contains(combined, ".shipit.") ||
		strings.Contains(combined, "/t/com.deepseek.dsh.shipit") ||
		strings.Contains(combined, " (deleted)")
}

func isStaleAIDaemon(rp RawProcess, uptimeSec int64) bool {
	cmd := strings.ToLower(rp.Cmdline + " " + rp.Name)
	isOrphan := rp.PPID == 1
	if strings.Contains(cmd, "opencode serve") || strings.Contains(cmd, "opencode-pty") {
		return isOrphan || uptimeSec >= staleHubUptimeSec
	}
	if strings.Contains(cmd, "agy") && strings.Contains(cmd, "--hub") {
		return uptimeSec >= staleHubUptimeSec
	}
	return false
}

func isBloatedRendererProcess(rp RawProcess, uptimeSec int64) bool {
	if rp.RSSBytes >= bloatedRendererRSSBytes {
		return true
	}
	if uptimeSec >= bloatedUptimeSec && rp.RSSBytes >= 200*1024*1024 {
		return true
	}
	return false
}

func classifyProcessReason(info ProcessInfo) string {
	var reasons []string
	if info.IsAncestorOfRunner {
		reasons = append(reasons, "hosting current terminal")
	}
	if info.IsZombieShipIt {
		reasons = append(reasons, "zombie ShipIt/temp executable")
	}
	if info.IsStaleDaemon {
		reasons = append(reasons, "stale background daemon")
	}
	if info.IsBloatedRenderer {
		reasons = append(reasons, "high RAM or long uptime")
	}
	return strings.Join(reasons, ", ")
}

func formatPID(pid int32) string {
	if pid == 0 {
		return "0"
	}
	neg := pid < 0
	if neg {
		pid = -pid
	}
	var buf [12]byte
	i := len(buf)
	for pid > 0 {
		i--
		buf[i] = byte('0' + pid%10)
		pid /= 10
	}
	if neg {
		i--
		buf[i] = '-'
	}
	return string(buf[i:])
}
