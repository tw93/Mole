package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const planDefaultTTL = 5 * time.Minute

// PlanStore holds short-lived HMAC-signed cleanup plans so destructive MCP and
// two-phase CLI calls can only execute an explicitly validated preview.
type PlanStore struct {
	mu     sync.Mutex
	secret []byte
	plans  map[string]*CleanupPlan
	ttl    time.Duration
	now    func() time.Time
}

// NewPlanStore creates a PlanStore with a fresh random HMAC secret.
func NewPlanStore() *PlanStore {
	secret := make([]byte, 32)
	_, _ = rand.Read(secret)
	return &PlanStore{
		secret: secret,
		plans:  make(map[string]*CleanupPlan),
		ttl:    planDefaultTTL,
		now:    time.Now,
	}
}

// Save signs and registers plan, assigning a verified PlanID and expiration.
func (ps *PlanStore) Save(plan *CleanupPlan) *CleanupPlan {
	ps.mu.Lock()
	defer ps.mu.Unlock()

	now := ps.currentTime()
	plan.CreatedAt = now.UTC()
	plan.ExpiresAt = now.Add(ps.ttl).UTC()
	plan.PlanID = ps.signPlan(plan)
	ps.plans[plan.PlanID] = plan
	ps.pruneExpiredLocked(now)
	return plan
}

// Get validates planID's signature, existence, and TTL.
func (ps *PlanStore) Get(planID string) (*CleanupPlan, error) {
	ps.mu.Lock()
	defer ps.mu.Unlock()

	if strings.TrimSpace(planID) == "" {
		return nil, errors.New("plan_id is required; run scan_ai_storage or create_cleanup_plan first")
	}
	plan, ok := ps.plans[planID]
	if !ok {
		return nil, fmt.Errorf("unknown or invalid plan_id %q", planID)
	}
	if ps.currentTime().After(plan.ExpiresAt) {
		delete(ps.plans, planID)
		return nil, fmt.Errorf("plan_id %q has expired (plans expire after %s)", planID, ps.ttl)
	}
	expected := ps.signPlan(plan)
	if !hmac.Equal([]byte(planID), []byte(expected)) {
		return nil, errors.New("plan_id signature verification failed")
	}
	return plan, nil
}

// Consume removes a plan after successful execution so it cannot be replayed.
func (ps *PlanStore) Consume(planID string) {
	ps.mu.Lock()
	defer ps.mu.Unlock()
	delete(ps.plans, planID)
}

func (ps *PlanStore) currentTime() time.Time {
	if ps.now != nil {
		return ps.now()
	}
	return time.Now()
}

func (ps *PlanStore) pruneExpiredLocked(now time.Time) {
	for id, p := range ps.plans {
		if now.After(p.ExpiresAt) {
			delete(ps.plans, id)
		}
	}
}

func (ps *PlanStore) signPlan(plan *CleanupPlan) string {
	mac := hmac.New(sha256.New, ps.secret)
	_, _ = fmt.Fprintf(mac, "%d|%d|", plan.CreatedAt.UnixNano(), plan.ExpiresAt.UnixNano())
	for _, it := range plan.Items {
		_, _ = fmt.Fprintf(mac, "%s:%s:%s;", it.ID, it.Path, it.Action)
	}
	for _, q := range plan.QuitApps {
		_, _ = fmt.Fprintf(mac, "quit:%s;", q)
	}
	sig := hex.EncodeToString(mac.Sum(nil))[:20]
	return fmt.Sprintf("plan-%s-%s", plan.CreatedAt.Format("150405"), sig)
}

// CleanOptions configures cleanup execution.
type CleanOptions struct {
	DryRun     bool
	QuitLocked bool
	ForceKill  bool
}

// Cleaner validates and executes cleanup plans while enforcing final-sink
// safety checks, lock checks, graceful app quit, and structured audit logging.
type Cleaner struct {
	Env     PathEnv
	Guard   *SafetyGuard
	Proc    *ProcessGuard
	Scanner *Scanner
	Plans   *PlanStore
}

// NewCleaner constructs a Cleaner wired to the given environment and scanner.
func NewCleaner(env PathEnv, scanner *Scanner) *Cleaner {
	if scanner == nil {
		scanner = NewScanner(env)
	}
	return &Cleaner{
		Env:     env,
		Guard:   scanner.Guard,
		Proc:    scanner.Proc,
		Scanner: scanner,
		Plans:   NewPlanStore(),
	}
}

// CreatePlan builds a validated, signed CleanupPlan from a ScanReport's item
// IDs plus any optional extra paths and quit_apps. Every item is checked
// against the Never-Delete Allowlist, open locks, and ancestor protection.
func (c *Cleaner) CreatePlan(ctx context.Context, reg *Registry, report *ScanReport, itemIDs []string, extraPaths []string, quitApps []string) (*CleanupPlan, error) {
	byID := make(map[string]Finding)
	if report != nil {
		for _, f := range report.Findings {
			byID[f.ID] = f
		}
	}

	appByID := make(map[string]AppRule)
	if reg != nil {
		for _, a := range reg.Apps {
			appByID[a.ID] = a
		}
	}

	aiProcs, _ := c.Proc.ListAIProcesses(ctx, reg, false)
	ancestorApps := c.Proc.AncestorAppIDs(aiProcs)

	// Filter requested quit apps so ancestor apps are never quit.
	var safeQuitApps []string
	quitSet := make(map[string]bool)
	for _, q := range quitApps {
		ql := strings.ToLower(strings.TrimSpace(q))
		if ql == "" {
			continue
		}
		if isQuitAppAncestor(ql, aiProcs) {
			continue
		}
		if !quitSet[ql] {
			quitSet[ql] = true
			safeQuitApps = append(safeQuitApps, q)
		}
	}

	plan := &CleanupPlan{
		QuitApps: safeQuitApps,
	}

	seen := make(map[string]struct{})
	addCandidate := func(f Finding) {
		key := filepath.Clean(f.Path)
		if _, dup := seen[key]; dup {
			return
		}
		seen[key] = struct{}{}

		var preserve []string
		if app, ok := appByID[f.AppID]; ok {
			preserve = app.Preserve
		}
		allowed, reason := c.Guard.CheckPath(f.Path, f.Tier, preserve, f.AppID == "workbuddy")
		if !allowed {
			f.Action = ActionSkipProtected
			f.SkipReason = reason
			plan.Protected = append(plan.Protected, f)
			return
		}
		if f.Action == ActionSkipAncestor || (f.Action == ActionSkipLocked && ancestorApps[f.AppID]) {
			f.IsAncestor = true
			f.Action = ActionSkipAncestor
			f.SkipReason = "SKIPPED (hosting current terminal)"
			plan.Protected = append(plan.Protected, f)
			return
		}
		if f.Action == ActionSkipLocked {
			// Allow locked item into plan only if its app is explicitly in safeQuitApps.
			if !quitSet[strings.ToLower(f.AppID)] && !quitSet[strings.ToLower(f.QuitAppName)] {
				plan.Protected = append(plan.Protected, f)
				return
			}
			f.Action = ActionDelete
		}
		plan.Items = append(plan.Items, f)
		plan.EstimatedBytes += f.Bytes
	}

	if len(itemIDs) == 0 && len(extraPaths) == 0 && report != nil {
		for _, f := range report.Findings {
			if f.Action == ActionDelete || f.Action == ActionTruncate {
				addCandidate(f)
			} else if f.Action == ActionSkipLocked && (quitSet[strings.ToLower(f.AppID)] || quitSet[strings.ToLower(f.QuitAppName)]) {
				addCandidate(f)
			}
		}
	} else {
		for _, id := range itemIDs {
			if f, ok := byID[id]; ok {
				addCandidate(f)
			}
		}
	}

	if len(extraPaths) > 0 {
		expandedPaths := make([]string, 0, len(extraPaths))
		for _, raw := range extraPaths {
			exp := expandVars(raw, c.Env)
			if exp == "" {
				exp = raw
			}
			expandedPaths = append(expandedPaths, filepath.Clean(filepath.FromSlash(exp)))
		}
		locks := c.Proc.Provider.OpenFileLocks(ctx, expandedPaths)
		for _, p := range expandedPaths {
			b, fc := measurePathBounded(ctx, p, 4)
			info, statErr := os.Lstat(p)
			f := Finding{
				ID:        findingID("custom", TierSessions, p),
				AppID:     "custom",
				AppName:   "Custom Path",
				Path:      p,
				Category:  "custom",
				Tier:      TierSessions,
				Bytes:     b,
				FileCount: fc,
				IsDir:     statErr == nil && info.IsDir(),
				Action:    ActionDelete,
			}
			if pids := locks[p]; len(pids) > 0 {
				f.LockedByPID = pids
				f.Action = ActionSkipLocked
				f.SkipReason = "locked by open handle"
			}
			addCandidate(f)
		}
	}

	return c.Plans.Save(plan), nil
}

// ExecutePlan runs a signed CleanupPlan (or dry-run preview) with final-sink
// verification, before/after sizing, operations.log, and rotating audit.jsonl.
func (c *Cleaner) ExecutePlan(ctx context.Context, reg *Registry, plan *CleanupPlan, opts CleanOptions) (*CleanupResult, error) {
	if plan == nil {
		return nil, errors.New("cleanup plan is nil")
	}

	diskBefore, _ := diskFreeBytes(c.Env.Home)
	oplog := newAIOperationLog(c.Env, opts.DryRun)
	oplog.begin()

	res := &CleanupResult{
		RunID:          oplog.runID,
		PlanID:         plan.PlanID,
		ExecutedAt:     time.Now().UTC(),
		DryRun:         opts.DryRun,
		DiskFreeBefore: diskBefore,
	}

	appByID := make(map[string]AppRule)
	if reg != nil {
		for _, a := range reg.Apps {
			appByID[a.ID] = a
		}
	}

	// Step 1: Gracefully quit non-ancestor locked apps when explicitly requested.
	if !opts.DryRun && (opts.QuitLocked || len(plan.QuitApps) > 0) {
		stopped, ramFreed := c.quitRequestedApps(ctx, reg, plan, opts.ForceKill)
		res.StoppedPIDs = stopped
		res.RAMFreedBytes = ramFreed
	}

	// Step 2: Re-check open-file locks at execution time (final-sink discipline).
	itemPaths := make([]string, 0, len(plan.Items))
	for _, it := range plan.Items {
		itemPaths = append(itemPaths, it.Path)
	}
	freshLocks := c.Proc.Provider.OpenFileLocks(ctx, itemPaths)

	rawProcs, _ := c.Proc.Provider.ListProcesses(ctx)
	ancestors := c.Proc.AncestorPIDSet(rawProcs)

	summaryMap := make(map[string]*AppSummary)
	getSummary := func(appID, appName string) *AppSummary {
		if appName == "" {
			appName = appID
		}
		sum, ok := summaryMap[appID]
		if !ok {
			sum = &AppSummary{AppID: appID, AppName: appName}
			summaryMap[appID] = sum
		}
		return sum
	}

	// Account for protected/skipped items recorded in the plan preview.
	var auditRec AuditRecord
	auditRec.Timestamp = res.ExecutedAt
	auditRec.RunID = res.RunID
	auditRec.PlanID = res.PlanID
	auditRec.DryRun = opts.DryRun

	for _, p := range plan.Protected {
		sum := getSummary(p.AppID, p.AppName)
		sum.BeforeBytes += p.Bytes
		sum.AfterBytes += p.Bytes
		sum.ItemCount++
		sum.SkippedItems++
		if p.Action == ActionSkipLocked || p.Action == ActionSkipAncestor {
			sum.LockedItems++
			auditRec.SkippedLocks = append(auditRec.SkippedLocks, p.Path)
		}
		outcome := ItemOutcome{
			ID:     p.ID,
			AppID:  p.AppID,
			Path:   p.Path,
			Action: p.Action,
			Status: "skipped",
			Reason: p.SkipReason,
		}
		res.Outcomes = append(res.Outcomes, outcome)
		res.TotalBefore += p.Bytes
		res.TotalAfter += p.Bytes
		res.SkippedCount++
		oplog.recordOutcome(outcome)
	}

	// Step 3: Execute each planned item with final-sink safety re-validation.
	for _, it := range plan.Items {
		sum := getSummary(it.AppID, it.AppName)
		beforeBytes, _ := measurePathBounded(ctx, it.Path, 8)
		if beforeBytes == 0 && it.Bytes > 0 {
			beforeBytes = it.Bytes
		}
		sum.BeforeBytes += beforeBytes
		sum.ItemCount++
		res.TotalBefore += beforeBytes

		var preserve []string
		if app, ok := appByID[it.AppID]; ok {
			preserve = app.Preserve
		}

		// Final-sink safety check (never rely on scan-time validation alone).
		if allowed, reason := c.Guard.CheckPath(it.Path, it.Tier, preserve, it.AppID == "workbuddy"); !allowed {
			outcome := ItemOutcome{
				ID:     it.ID,
				AppID:  it.AppID,
				Path:   it.Path,
				Action: ActionSkipProtected,
				Status: "skipped",
				Reason: reason,
			}
			sum.AfterBytes += beforeBytes
			sum.SkippedItems++
			res.TotalAfter += beforeBytes
			res.SkippedCount++
			res.Outcomes = append(res.Outcomes, outcome)
			oplog.recordOutcome(outcome)
			continue
		}

		// Final-sink open-handle & ancestor lock check.
		if lockPIDs := freshLocks[filepath.Clean(it.Path)]; len(lockPIDs) > 0 {
			reason := "locked by open handle"
			action := ActionSkipLocked
			if anyPIDInAncestors(lockPIDs, ancestors) {
				reason = "SKIPPED (hosting current terminal)"
				action = ActionSkipAncestor
			}
			outcome := ItemOutcome{
				ID:     it.ID,
				AppID:  it.AppID,
				Path:   it.Path,
				Action: action,
				Status: "skipped",
				Reason: reason,
			}
			sum.AfterBytes += beforeBytes
			sum.SkippedItems++
			sum.LockedItems++
			res.TotalAfter += beforeBytes
			res.SkippedCount++
			res.Outcomes = append(res.Outcomes, outcome)
			auditRec.SkippedLocks = append(auditRec.SkippedLocks, it.Path)
			oplog.recordOutcome(outcome)
			continue
		}

		if opts.DryRun {
			outcome := ItemOutcome{
				ID:         it.ID,
				AppID:      it.AppID,
				Path:       it.Path,
				Action:     it.Action,
				Status:     "dry_run",
				FreedBytes: beforeBytes,
				Reason:     "dry-run preview",
			}
			sum.AfterBytes += beforeBytes
			sum.FreedBytes += beforeBytes
			res.TotalAfter += beforeBytes
			res.TotalFreed += beforeBytes
			res.CleanedCount++
			res.Outcomes = append(res.Outcomes, outcome)
			oplog.recordOutcome(outcome)
			continue
		}

		var execErr error
		status := "cleaned"
		if it.Action == ActionTruncate {
			execErr = safeTruncateFile(it.Path)
			status = "truncated"
		} else {
			execErr = safeRemovePath(it.Path)
		}

		afterBytes, _ := measurePathBounded(ctx, it.Path, 8)
		if execErr != nil {
			outcome := ItemOutcome{
				ID:     it.ID,
				AppID:  it.AppID,
				Path:   it.Path,
				Action: it.Action,
				Status: "failed",
				Reason: execErr.Error(),
			}
			sum.AfterBytes += afterBytes
			res.TotalAfter += afterBytes
			res.FailedCount++
			res.Outcomes = append(res.Outcomes, outcome)
			oplog.recordOutcome(outcome)
			continue
		}

		freed := max(beforeBytes-afterBytes, 0)
		outcome := ItemOutcome{
			ID:         it.ID,
			AppID:      it.AppID,
			Path:       it.Path,
			Action:     it.Action,
			Status:     status,
			FreedBytes: freed,
		}
		sum.AfterBytes += afterBytes
		sum.FreedBytes += freed
		sum.CleanedItems++
		res.TotalAfter += afterBytes
		res.TotalFreed += freed
		res.CleanedCount++
		res.Outcomes = append(res.Outcomes, outcome)
		if status == "truncated" {
			auditRec.TruncatedPaths = append(auditRec.TruncatedPaths, it.Path)
		} else {
			auditRec.DeletedPaths = append(auditRec.DeletedPaths, it.Path)
		}
		oplog.recordOutcome(outcome)
	}

	oplog.end()

	auditRec.TotalBytesFreed = res.TotalFreed
	auditRec.RAMFreedBytes = res.RAMFreedBytes
	if err := WriteAuditJSONL(c.Env, auditRec); err != nil {
		oplog.noteError(err)
	}
	res.AuditWarning = oplog.warning()

	diskAfter, _ := diskFreeBytes(c.Env.Home)
	res.DiskFreeAfter = diskAfter

	summaries := make([]AppSummary, 0, len(summaryMap))
	for _, s := range summaryMap {
		summaries = append(summaries, *s)
	}
	sort.Slice(summaries, func(i, j int) bool {
		if summaries[i].BeforeBytes != summaries[j].BeforeBytes {
			return summaries[i].BeforeBytes > summaries[j].BeforeBytes
		}
		return summaries[i].AppID < summaries[j].AppID
	})
	res.Summaries = summaries

	_ = SaveLastReport(c.Env, res)
	return res, nil
}

func (c *Cleaner) quitRequestedApps(ctx context.Context, reg *Registry, plan *CleanupPlan, force bool) ([]int32, uint64) {
	aiProcs, err := c.Proc.ListAIProcesses(ctx, reg, false)
	if err != nil {
		return nil, 0
	}
	targets := make(map[string]bool)
	for _, q := range plan.QuitApps {
		targets[strings.ToLower(strings.TrimSpace(q))] = true
	}
	for _, it := range plan.Items {
		if len(it.LockedByPID) > 0 {
			targets[strings.ToLower(it.AppID)] = true
			if it.QuitAppName != "" {
				targets[strings.ToLower(it.QuitAppName)] = true
			}
		}
	}

	var pids []int32
	for _, p := range aiProcs {
		if p.IsAncestorOfRunner {
			continue
		}
		if targets[strings.ToLower(p.AppID)] || targets[strings.ToLower(p.QuitAppName)] || targets[strings.ToLower(p.Name)] {
			pids = append(pids, p.PID)
		}
	}
	if len(pids) == 0 {
		return nil, 0
	}
	stopped, ramFreed, _, _ := c.Proc.StopZombies(ctx, reg, pids, false, force)
	return stopped, ramFreed
}

func isQuitAppAncestor(nameLower string, aiProcs []ProcessInfo) bool {
	for _, p := range aiProcs {
		if !p.IsAncestorOfRunner {
			continue
		}
		if strings.EqualFold(p.AppID, nameLower) ||
			strings.EqualFold(p.QuitAppName, nameLower) ||
			strings.EqualFold(p.Name, nameLower) {
			return true
		}
	}
	return false
}

func safeTruncateFile(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return errors.New("refusing to truncate symlink")
	}
	if info.IsDir() {
		return errors.New("refusing to truncate directory")
	}
	return os.Truncate(path, 0)
}

func safeRemovePath(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return errors.New("refusing to delete symlink")
	}
	if !info.IsDir() {
		return os.Remove(path)
	}
	return os.RemoveAll(path)
}
