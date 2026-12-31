package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	defaultScanMaxDepth   = 8
	scannerWorkers        = 8
	defaultScanTimeout    = 8 * time.Second
	maxWalkEntriesPerItem = 25000
)

// ScanOptions configures what Scan evaluates.
type ScanOptions struct {
	Apps       []string // Empty means all registered apps.
	Tiers      []Tier   // Empty defaults to Tier 1 only.
	IncludeTmp bool     // Include the "tmp" registry group.
	Deep       bool     // Measure deeper subdirectories and attach open DB info.
	MaxDepth   int
}

// Scanner walks registered AI targets concurrently while enforcing TCC-safe
// exclusions, never-delete allowlists, open-handle locks, and ancestor protection.
type Scanner struct {
	Env     PathEnv
	Guard   *SafetyGuard
	Proc    *ProcessGuard
	Now     func() time.Time
	MaxWalk int
}

// NewScanner constructs a Scanner backed by the live OS environment.
func NewScanner(env PathEnv) *Scanner {
	return &Scanner{
		Env:   env,
		Guard: NewSafetyGuard(env),
		Proc:  NewProcessGuard(),
		Now:   time.Now,
	}
}

type rawCandidate struct {
	app   AppRule
	rule  RuleEntry
	tier  Tier
	path  string
	isDir bool
}

// Scan inspects all matching AI apps and tiers and produces a structured ScanReport.
func (s *Scanner) Scan(ctx context.Context, reg *Registry, opts ScanOptions) (*ScanReport, error) {
	tiers := opts.Tiers
	if len(tiers) == 0 {
		tiers = []Tier{TierCaches}
	}
	tierSet := make(map[Tier]bool, len(tiers))
	for _, t := range tiers {
		tierSet[t] = true
	}

	appFilter := make(map[string]bool, len(opts.Apps))
	for _, a := range opts.Apps {
		if trimmed := strings.ToLower(strings.TrimSpace(a)); trimmed != "" {
			appFilter[trimmed] = true
		}
	}

	maxDepth := opts.MaxDepth
	if maxDepth <= 0 {
		maxDepth = defaultScanMaxDepth
	}
	if opts.Deep {
		maxDepth = max(maxDepth, 12)
	}

	if _, hasDeadline := ctx.Deadline(); !hasDeadline {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, defaultScanTimeout)
		defer cancel()
	}

	// Collect running processes ONCE for ancestor self-preservation, zombie RAM,
	// and require_process_gone checks.
	rawProcs, _ := s.Proc.Provider.ListProcesses(ctx)
	aiProcs := s.Proc.ListAIProcessesFromRaw(ctx, reg, rawProcs, opts.Deep || tierSet[TierSessions] || tierSet[TierMemory])
	ancestorApps := s.Proc.AncestorAppIDs(aiProcs)
	ancestors := s.Proc.AncestorPIDSet(rawProcs)

	var candidates []rawCandidate
	seenPaths := make(map[string]struct{})
	var lockQueryPaths []string

	for _, app := range reg.Apps {
		if len(appFilter) > 0 && !appFilter[strings.ToLower(app.ID)] {
			continue
		}
		if len(appFilter) == 0 && !opts.IncludeTmp && app.ID == "tmp" {
			continue
		}

		collectRules := func(tier Tier, rules []RuleEntry) {
			if !tierSet[tier] {
				return
			}
			for _, rule := range rules {
				if !RuleMatchesOS(rule, s.Env.OS) {
					continue
				}
				for _, globPat := range ExpandPathTemplate(rule.Path, s.Env) {
					matches := expandGlobMatches(globPat)
					for _, match := range matches {
						clean := filepath.Clean(match)
						if _, dup := seenPaths[clean]; dup {
							continue
						}
						if isExcludedSubpath(clean, rule.ExcludeSubpathNames) {
							continue
						}
						info, err := os.Lstat(clean)
						if err != nil {
							continue
						}
						seenPaths[clean] = struct{}{}
						candidates = append(candidates, rawCandidate{
							app:   app,
							rule:  rule,
							tier:  tier,
							path:  clean,
							isDir: info.IsDir(),
						})
						if rule.RequiresUnlocked || rule.SkipActiveConv || isSQLitePath(clean) {
							lockQueryPaths = append(lockQueryPaths, clean)
						}
					}
				}
			}
		}

		collectRules(TierCaches, app.Tier1Caches)
		collectRules(TierSessions, app.Tier2Sessions)
		collectRules(TierMemory, app.Tier3Memory)
	}

	// Query open-file locks quickly: first merge any open DB paths already
	// discovered from AI processes (fast single lsof -p), then query only the
	// remaining explicit lock-sensitive paths.
	locks := make(map[string][]int32)
	for _, proc := range aiProcs {
		for _, openPath := range proc.OpenDBPaths {
			cleanOpen := filepath.Clean(openPath)
			for _, qp := range lockQueryPaths {
				cqp := filepath.Clean(qp)
				if cleanOpen == cqp || strings.HasPrefix(cleanOpen, cqp+string(os.PathSeparator)) {
					locks[cqp] = append(locks[cqp], proc.PID)
				}
			}
		}
	}
	var directLockPaths []string
	for _, qp := range lockQueryPaths {
		if _, already := locks[filepath.Clean(qp)]; already {
			continue
		}
		// Only run path-level lsof on SQLite files and temp targets; large
		// directories like brain/* are already covered by AI PID open handles.
		if isSQLitePath(qp) || s.Guard.isUnderTempRoot(qp) {
			directLockPaths = append(directLockPaths, qp)
		}
	}
	if len(directLockPaths) > 0 {
		for k, pids := range s.Proc.Provider.OpenFileLocks(ctx, directLockPaths) {
			locks[k] = append(locks[k], pids...)
		}
	}
	activeConvs := ActiveConversationIDs(locks, aiProcs)

	// Measure candidate sizes concurrently with bounded workers.
	type measured struct {
		bytes int64
		files int
	}
	sizes := make([]measured, len(candidates))
	sem := make(chan struct{}, scannerWorkers)
	var wg sync.WaitGroup
	for i, cand := range candidates {
		wg.Go(func() {
			sem <- struct{}{}
			defer func() { <-sem }()
			if ctx.Err() != nil {
				return
			}
			b, f := measurePathBounded(ctx, cand.path, maxDepth)
			sizes[i] = measured{bytes: b, files: f}
		})
	}
	wg.Wait()

	// Map PID -> process name for readable lock diagnostics.
	pidName := make(map[int32]string, len(rawProcs))
	for _, rp := range rawProcs {
		pidName[rp.PID] = rp.Name
	}

	todayPrefix := s.now().Format("2006-01-02")
	findings := make([]Finding, 0, len(candidates))
	summaryMap := make(map[string]*AppSummary)

	for i, cand := range candidates {
		m := sizes[i]
		// Skip empty zero-byte truncate files so reports stay actionable.
		if cand.rule.Action == "truncate" && m.bytes == 0 {
			continue
		}

		category := cand.rule.Category
		if category == "" {
			category = cand.tier.String()
		}

		f := Finding{
			ID:          findingID(cand.app.ID, cand.tier, cand.path),
			AppID:       cand.app.ID,
			AppName:     cand.app.Name,
			Path:        cand.path,
			Category:    category,
			Tier:        cand.tier,
			Bytes:       m.bytes,
			FileCount:   m.files,
			Warning:     cand.rule.Warning,
			QuitAppName: cand.app.QuitAppName,
			IsDir:       cand.isDir,
			Action:      ActionDelete,
		}
		if cand.rule.Action == "truncate" {
			f.Action = ActionTruncate
		}

		// Apply safety checks in strict priority order.
		allowed, reason := s.Guard.CheckPath(cand.path, cand.tier, cand.app.Preserve, cand.rule.ProtectUserDocs)
		if !allowed {
			f.Action = ActionSkipProtected
			f.SkipReason = reason
		} else if cand.rule.DeadPIDSocket {
			if ok, sockReason := s.Guard.ValidateDeadPIDSocket(cand.path); !ok {
				f.Action = ActionSkipLocked
				f.SkipReason = sockReason
			}
		} else if cand.rule.SkipTodayLog && isTodayLogFile(cand.path, todayPrefix, s.now()) {
			f.Action = ActionSkipLocked
			f.SkipReason = "today's active log"
		} else if cand.rule.RequireProcessGone != "" && s.Proc.HasRunningProcess(rawProcs, cand.rule.RequireProcessGone) {
			f.Action = ActionSkipLocked
			f.SkipReason = cand.rule.RequireProcessGone + " is currently running"
		} else if cand.rule.SkipActiveConv && isActiveConversationPath(cand.path, activeConvs) {
			f.Action = ActionSkipLocked
			f.SkipReason = "active conversation session"
		}

		// Open-file / SQLite lock + ancestor self-preservation check.
		if f.Action == ActionDelete || f.Action == ActionTruncate {
			if lockPIDs := locks[cand.path]; len(lockPIDs) > 0 {
				f.LockedByPID = lockPIDs
				f.LockedByName = pidName[lockPIDs[0]]
				if ancestorApps[cand.app.ID] || anyPIDInAncestors(lockPIDs, ancestors) {
					f.IsAncestor = true
					f.Action = ActionSkipAncestor
					f.SkipReason = "SKIPPED (hosting current terminal)"
				} else {
					f.Action = ActionSkipLocked
					if f.LockedByName != "" {
						f.SkipReason = "locked by " + f.LockedByName
					} else {
						f.SkipReason = "locked by open handle"
					}
				}
			} else if isSQLitePath(cand.path) {
				// Also check WAL/SHM companions for open locks.
				for _, suffix := range []string{"-wal", "-shm"} {
					if compPIDs := locks[cand.path+suffix]; len(compPIDs) > 0 {
						f.LockedByPID = compPIDs
						f.LockedByName = pidName[compPIDs[0]]
						f.Action = ActionSkipLocked
						f.SkipReason = "SQLite companion file is open"
						break
					}
				}
			}
		}

		// Mark findings belonging to an ancestor app so UI/plan shows hosting status.
		if ancestorApps[cand.app.ID] {
			f.IsAncestor = true
		}

		findings = append(findings, f)

		sum, ok := summaryMap[cand.app.ID]
		if !ok {
			sum = &AppSummary{AppID: cand.app.ID, AppName: cand.app.Name}
			summaryMap[cand.app.ID] = sum
		}
		sum.BeforeBytes += f.Bytes
		sum.ItemCount++
		if f.Action == ActionSkipLocked || f.Action == ActionSkipAncestor {
			sum.LockedItems++
			sum.SkippedItems++
		} else if f.Action == ActionSkipProtected {
			sum.SkippedItems++
		}
	}

	// Deterministic sort: tier ASC, bytes DESC, path ASC.
	sort.Slice(findings, func(i, j int) bool {
		if findings[i].Tier != findings[j].Tier {
			return findings[i].Tier < findings[j].Tier
		}
		if findings[i].Bytes != findings[j].Bytes {
			return findings[i].Bytes > findings[j].Bytes
		}
		return findings[i].Path < findings[j].Path
	})

	summaries := make([]AppSummary, 0, len(summaryMap))
	for _, sum := range summaryMap {
		summaries = append(summaries, *sum)
	}
	sort.Slice(summaries, func(i, j int) bool {
		if summaries[i].BeforeBytes != summaries[j].BeforeBytes {
			return summaries[i].BeforeBytes > summaries[j].BeforeBytes
		}
		return summaries[i].AppID < summaries[j].AppID
	})

	var totalBytes, actionableBytes, skippedBytes int64
	for _, f := range findings {
		totalBytes += f.Bytes
		if f.Action == ActionDelete || f.Action == ActionTruncate {
			actionableBytes += f.Bytes
		} else {
			skippedBytes += f.Bytes
		}
	}

	var totalRAMMB float64
	for _, p := range aiProcs {
		totalRAMMB += p.RSSMB
	}

	diskFree, _ := diskFreeBytes(s.Env.Home)

	return &ScanReport{
		ScannedAt:    s.now().UTC(),
		OS:           s.Env.OS,
		Tiers:        tiers,
		Apps:         opts.Apps,
		Findings:     findings,
		Summaries:    summaries,
		Processes:    aiProcs,
		TotalBytes:   totalBytes,
		Actionable:   actionableBytes,
		SkippedBytes: skippedBytes,
		TotalRAMMB:   totalRAMMB,
		DiskFree:     diskFree,
	}, nil
}

// InspectPath returns a bounded, TCC-safe inspection of a directory so a user
// or LLM can distinguish user documents from caches before planning a deletion.
func (s *Scanner) InspectPath(ctx context.Context, rawPath string, maxDepth, topN int) (*InspectResult, error) {
	if maxDepth <= 0 {
		maxDepth = 3
	}
	if maxDepth > 8 {
		maxDepth = 8
	}
	if topN <= 0 {
		topN = 20
	}

	expanded := expandVars(rawPath, s.Env)
	if expanded == "" {
		expanded = rawPath
	}
	cleaned := filepath.Clean(filepath.FromSlash(expanded))

	res := &InspectResult{
		Path:     cleaned,
		MaxDepth: maxDepth,
	}

	if isTCCProtectedPath(cleaned, s.Env) {
		res.ProtectedNote = "TCC-protected directory; recursive traversal refused"
		res.SafeSuggestion = "Do not delete TCC-protected user data"
		return res, nil
	}

	entries, err := os.ReadDir(cleaned)
	if err != nil {
		return nil, err
	}

	children := make([]InspectChild, 0, len(entries))
	for _, entry := range entries {
		if ctx.Err() != nil {
			res.Truncated = true
			break
		}
		if entry.Type()&os.ModeSymlink != 0 {
			continue
		}
		childPath := filepath.Join(cleaned, entry.Name())
		b, fCount := measurePathBounded(ctx, childPath, maxDepth-1)
		res.TotalBytes += b
		res.FileCount += fCount

		kind := classifyPathKind(childPath, entry.IsDir())
		switch kind {
		case "document":
			res.DocumentCount++
		case "database":
			res.DatabaseCount++
		case "cache":
			res.CacheCount++
		}
		allowed, _ := s.Guard.CheckPath(childPath, TierSessions, nil, true)
		children = append(children, InspectChild{
			Name:      entry.Name(),
			Path:      childPath,
			Bytes:     b,
			IsDir:     entry.IsDir(),
			Kind:      kind,
			Protected: !allowed,
		})
	}

	sort.Slice(children, func(i, j int) bool {
		if children[i].Bytes != children[j].Bytes {
			return children[i].Bytes > children[j].Bytes
		}
		return children[i].Name < children[j].Name
	})

	if len(children) > topN {
		children = children[:topN]
		res.Truncated = true
	}
	res.TopChildren = children
	res.HasUserDocs = res.DocumentCount > 0 || dirContainsUserDocument(cleaned, min(maxDepth, 3))

	switch {
	case res.HasUserDocs:
		res.SafeSuggestion = "Contains user documents; target only explicit cache-backup-* or temp subdirectories"
	case res.DatabaseCount > 0:
		res.SafeSuggestion = "Contains databases; verify locks via list_ai_processes before cleaning"
	case res.CacheCount > 0:
		res.SafeSuggestion = "Appears to be regenerable cache/temp data"
	default:
		res.SafeSuggestion = "Review children before adding to a cleanup plan"
	}

	return res, nil
}

// DiscoverUnknownBloat scans depth-1 directories under ~.*, AppSupport/Config,
// Caches, and $DARWIN_C (strictly TCC-safe) for large folders not yet covered
// by registry.yaml.
func (s *Scanner) DiscoverUnknownBloat(ctx context.Context, reg *Registry, minSizeBytes int64) ([]DiscoverEntry, error) {
	if minSizeBytes <= 0 {
		minSizeBytes = 50 * 1024 * 1024 // 50 MB default
	}

	knownRoots := collectKnownRegistryRoots(reg, s.Env)

	type scanRoot struct {
		dir      string
		source   string
		dotOnly  bool
		maxDepth int
	}
	roots := []scanRoot{
		{dir: s.Env.Home, source: "home-dotdir", dotOnly: true, maxDepth: 4},
		{dir: s.Env.AppSupport, source: "app-support", maxDepth: 4},
		{dir: s.Env.LocalAppData, source: "caches", maxDepth: 4},
	}
	if s.Env.DarwinCacheDir != "" && !sameNormalizedPath(s.Env.DarwinCacheDir, s.Env.LocalAppData) {
		roots = append(roots, scanRoot{dir: s.Env.DarwinCacheDir, source: "darwin-cache", maxDepth: 3})
	}

	var candidates []DiscoverEntry
	seen := make(map[string]struct{})
	for _, r := range roots {
		if r.dir == "" {
			continue
		}
		entries, err := os.ReadDir(r.dir)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if ctx.Err() != nil {
				break
			}
			if !entry.IsDir() || entry.Type()&os.ModeSymlink != 0 {
				continue
			}
			name := entry.Name()
			if r.dotOnly && (!strings.HasPrefix(name, ".") || name == "." || name == ".." || name == ".Trash" || name == ".ssh" || name == ".gnupg") {
				continue
			}
			if IsTCCProtectedDir(name) {
				continue
			}
			full := filepath.Clean(filepath.Join(r.dir, name))
			if _, dup := seen[full]; dup {
				continue
			}
			seen[full] = struct{}{}
			if isPathAlreadyRegistered(full, knownRoots) {
				continue
			}
			candidates = append(candidates, DiscoverEntry{
				Path:     full,
				Source:   r.source,
				Name:     name,
				IsAIHint: looksLikeAIToolName(name),
			})
		}
	}

	var mu sync.Mutex
	var results []DiscoverEntry
	sem := make(chan struct{}, scannerWorkers)
	var wg sync.WaitGroup
	for _, cand := range candidates {
		wg.Go(func() {
			sem <- struct{}{}
			defer func() { <-sem }()
			if ctx.Err() != nil {
				return
			}
			bytes, files := measurePathBounded(ctx, cand.Path, 4)
			if bytes >= minSizeBytes {
				cand.Bytes = bytes
				cand.FileCount = files
				mu.Lock()
				results = append(results, cand)
				mu.Unlock()
			}
		})
	}
	wg.Wait()

	sort.Slice(results, func(i, j int) bool {
		if results[i].IsAIHint != results[j].IsAIHint {
			return results[i].IsAIHint
		}
		if results[i].Bytes != results[j].Bytes {
			return results[i].Bytes > results[j].Bytes
		}
		return results[i].Path < results[j].Path
	})
	return results, nil
}

func (s *Scanner) now() time.Time {
	if s.Now != nil {
		return s.Now()
	}
	return time.Now()
}

func expandGlobMatches(pattern string) []string {
	if !strings.ContainsAny(pattern, "*?[") {
		if _, err := os.Lstat(pattern); err == nil {
			return []string{pattern}
		}
		return nil
	}
	matches, err := filepath.Glob(pattern)
	if err != nil {
		return nil
	}
	return matches
}

func measurePathBounded(ctx context.Context, path string, maxDepth int) (int64, int) {
	budget := maxWalkEntriesPerItem
	return measurePathWithBudget(ctx, path, maxDepth, &budget)
}

func measurePathWithBudget(ctx context.Context, path string, maxDepth int, budget *int) (int64, int) {
	if *budget <= 0 || ctx.Err() != nil {
		return 0, 0
	}
	*budget--
	info, err := os.Lstat(path)
	if err != nil {
		return 0, 0
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return 0, 0
	}
	if !info.IsDir() {
		return info.Size(), 1
	}
	if maxDepth <= 0 {
		return 0, 0
	}
	entries, err := os.ReadDir(path)
	if err != nil {
		return 0, 0
	}
	var totalBytes int64
	var totalFiles int
	for _, entry := range entries {
		if *budget <= 0 || ctx.Err() != nil {
			break
		}
		if entry.Type()&os.ModeSymlink != 0 {
			continue
		}
		child := filepath.Join(path, entry.Name())
		if entry.IsDir() {
			if IsTCCProtectedDir(entry.Name()) {
				continue
			}
			b, f := measurePathWithBudget(ctx, child, maxDepth-1, budget)
			totalBytes += b
			totalFiles += f
		} else if fi, fiErr := entry.Info(); fiErr == nil {
			*budget--
			totalBytes += fi.Size()
			totalFiles++
		}
	}
	return totalBytes, totalFiles
}

func isExcludedSubpath(path string, names []string) bool {
	if len(names) == 0 {
		return false
	}
	base := filepath.Base(path)
	for _, n := range names {
		if strings.EqualFold(base, n) {
			return true
		}
	}
	return false
}

func isTodayLogFile(path, todayPrefix string, now time.Time) bool {
	base := filepath.Base(path)
	if strings.Contains(base, todayPrefix) || strings.Contains(base, strings.ReplaceAll(todayPrefix, "-", "")) {
		return true
	}
	if info, err := os.Lstat(path); err == nil && !info.IsDir() {
		if info.ModTime().Format("2006-01-02") == todayPrefix && now.Sub(info.ModTime()) < 24*time.Hour {
			return true
		}
	}
	return false
}

func isActiveConversationPath(path string, activeConvs map[string]bool) bool {
	if len(activeConvs) == 0 {
		return false
	}
	id := ExtractConversationID(path)
	if id != "" && activeConvs[id] {
		return true
	}
	base := strings.ToLower(strings.TrimSuffix(filepath.Base(path), filepath.Ext(path)))
	return activeConvs[base]
}

func isSQLitePath(path string) bool {
	lower := strings.ToLower(path)
	return strings.HasSuffix(lower, ".db") ||
		strings.HasSuffix(lower, ".db-wal") ||
		strings.HasSuffix(lower, ".db-shm") ||
		strings.HasSuffix(lower, ".sqlite")
}

func anyPIDInAncestors(pids []int32, ancestors map[int32]bool) bool {
	for _, pid := range pids {
		if ancestors[pid] {
			return true
		}
	}
	return false
}

func findingID(appID string, tier Tier, path string) string {
	sum := sha256.Sum256([]byte(appID + ":" + tier.String() + ":" + filepath.ToSlash(path)))
	return appID + "-" + hex.EncodeToString(sum[:6])
}

func classifyPathKind(path string, isDir bool) string {
	lower := strings.ToLower(filepath.Base(path))
	if !isDir {
		ext := strings.ToLower(filepath.Ext(lower))
		if userDocumentExtensions[ext] {
			return "document"
		}
		if isSQLitePath(lower) {
			return "database"
		}
		if neverDeleteExactNames[lower] {
			return "config"
		}
	}
	for _, hint := range []string{"cache", "tmp", "temp", "log", "crash", "backup", "snapshot", "gpu"} {
		if strings.Contains(lower, hint) {
			return "cache"
		}
	}
	return "other"
}

func collectKnownRegistryRoots(reg *Registry, env PathEnv) map[string]bool {
	known := make(map[string]bool)
	if reg == nil {
		return known
	}
	addRule := func(tmpl string) {
		for _, p := range ExpandPathTemplate(tmpl, env) {
			cur := filepath.Clean(p)
			// Walk up to the depth-1 child under Home, AppSupport, LocalAppData, or DarwinCacheDir.
			for range 10 {
				parent := filepath.Dir(cur)
				if sameNormalizedPath(parent, env.Home) ||
					sameNormalizedPath(parent, env.AppSupport) ||
					sameNormalizedPath(parent, env.LocalAppData) ||
					(env.DarwinCacheDir != "" && sameNormalizedPath(parent, env.DarwinCacheDir)) {
					known[strings.ToLower(filepath.ToSlash(cur))] = true
					break
				}
				if parent == cur {
					break
				}
				cur = parent
			}
		}
	}
	for _, app := range reg.Apps {
		for _, r := range app.Tier1Caches {
			addRule(r.Path)
		}
		for _, r := range app.Tier2Sessions {
			addRule(r.Path)
		}
		for _, r := range app.Tier3Memory {
			addRule(r.Path)
		}
		for _, p := range app.Preserve {
			addRule(p)
		}
	}
	return known
}

func isPathAlreadyRegistered(path string, known map[string]bool) bool {
	return known[strings.ToLower(filepath.ToSlash(filepath.Clean(path)))]
}

func looksLikeAIToolName(name string) bool {
	lower := strings.ToLower(name)
	for _, kw := range []string{
		"cursor", "windsurf", "qwen", "hermes", "aider", "cline", "roo",
		"copilot", "ollama", "lmstudio", "lm-studio", "jan", "gpt4all",
		"continue", "codeium", "tabnine", "anthropic", "openai", "gemini",
		"deepseek", "claude", "codex", "trae", "opencode", "antigravity",
		"workbuddy", "kiro", "zed", "bolt", "lovable", "mcp",
	} {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	return false
}
