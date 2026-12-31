package main

import (
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	auditMaxBytes = 1 << 20 // 1 MB auto-rotation threshold for audit.jsonl
)

// AuditRecord is one JSONL line appended to the rotating ai-audit.jsonl log.
type AuditRecord struct {
	Timestamp       time.Time `json:"timestamp"`
	RunID           string    `json:"run_id"`
	PlanID          string    `json:"plan_id,omitempty"`
	DryRun          bool      `json:"dry_run"`
	DeletedPaths    []string  `json:"deleted_paths,omitempty"`
	TruncatedPaths  []string  `json:"truncated_paths,omitempty"`
	SkippedLocks    []string  `json:"skipped_locks,omitempty"`
	TotalBytesFreed int64     `json:"total_bytes_freed"`
	RAMFreedBytes   uint64    `json:"ram_freed_bytes,omitempty"`
}

// aiOperationLog writes Mole's shared operations.log format (matching
// cmd/analyze/oplog.go and lib/core/base.sh) and appends rotating audit.jsonl
// records. Dry-run sessions use "ai-dry-run" so history distinguishes previews.
type aiOperationLog struct {
	env        PathEnv
	runID      string
	dryRun     bool
	items      int
	bytes      int64
	writeError error
}

func newAIOperationLog(env PathEnv, dryRun bool) *aiOperationLog {
	now := time.Now()
	var noise [4]byte
	_, _ = rand.Read(noise[:])
	runID := fmt.Sprintf("%s-%d-%d-%d", now.Format("20060102150405"), os.Getpid(),
		binary.BigEndian.Uint16(noise[:2])&0x7fff, binary.BigEndian.Uint16(noise[2:])&0x7fff)
	return &aiOperationLog{
		env:    env,
		runID:  runID,
		dryRun: dryRun,
	}
}

func (l *aiOperationLog) commandName() string {
	if l.dryRun {
		return "ai-dry-run"
	}
	return "ai"
}

func (l *aiOperationLog) commandField() string {
	return l.commandName() + " run=" + l.runID
}

func (l *aiOperationLog) enabled() bool {
	return os.Getenv("MO_NO_OPLOG") != "1"
}

func (l *aiOperationLog) operationsLogPath() (string, bool) {
	if l.env.MoleLogDir == "" {
		return "", false
	}
	return filepath.Join(l.env.MoleLogDir, "operations.log"), true
}

func (l *aiOperationLog) noteError(err error) {
	if err != nil && l.writeError == nil {
		l.writeError = err
	}
}

func (l *aiOperationLog) appendLines(lines ...string) {
	if !l.enabled() {
		return
	}
	path, ok := l.operationsLogPath()
	if !ok {
		return
	}
	l.noteError(appendLogLines(path, lines...))
}

func (l *aiOperationLog) begin() {
	if l == nil {
		return
	}
	stamp := time.Now().Format("2006-01-02 15:04:05")
	l.appendLines("", fmt.Sprintf("# ========== %s session started at %s ==========", l.commandField(), stamp))
}

func (l *aiOperationLog) recordOutcome(outcome ItemOutcome) {
	if l == nil {
		return
	}
	stamp := time.Now().Format("2006-01-02 15:04:05")
	escaped := escapeLogValue(outcome.Path)
	var line string
	switch outcome.Status {
	case "cleaned":
		line = fmt.Sprintf("[%s] [%s] REMOVED %s", stamp, l.commandField(), escaped)
		if outcome.FreedBytes > 0 {
			line += " (" + logSizeText(outcome.FreedBytes) + ")"
		}
		l.items++
		l.bytes += max(outcome.FreedBytes, 0)
	case "truncated":
		line = fmt.Sprintf("[%s] [%s] REBUILT %s (truncated, %s)", stamp, l.commandField(), escaped, logSizeText(outcome.FreedBytes))
		l.items++
		l.bytes += max(outcome.FreedBytes, 0)
	case "dry_run":
		line = fmt.Sprintf("[%s] [%s] SKIPPED %s (dry-run, %s)", stamp, l.commandField(), escaped, logSizeText(outcome.FreedBytes))
	case "skipped":
		reason := fixedSkipReason(outcome.Reason)
		line = fmt.Sprintf("[%s] [%s] SKIPPED %s (%s)", stamp, l.commandField(), escaped, reason)
	default:
		reason := fixedSkipReason(outcome.Reason)
		line = fmt.Sprintf("[%s] [%s] FAILED %s (%s)", stamp, l.commandField(), escaped, reason)
	}
	l.appendLines(line)
}

func (l *aiOperationLog) end() {
	if l == nil {
		return
	}
	stamp := time.Now().Format("2006-01-02 15:04:05")
	l.appendLines(fmt.Sprintf("# ========== %s session ended at %s, %d items, %s ==========",
		l.commandField(), stamp, l.items, logSizeText(l.bytes)))
}

func (l *aiOperationLog) warning() string {
	if l == nil || l.writeError == nil {
		return ""
	}
	return "audit log unavailable"
}

// WriteAuditJSONL appends one structured cleanup record and rotates at 1 MB.
func WriteAuditJSONL(env PathEnv, rec AuditRecord) error {
	path := env.AuditLogPath()
	if path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			return errors.New("refusing to write audit log through symlink")
		}
		if info.Size() >= auditMaxBytes {
			rotated := path + ".1"
			_ = os.Remove(rotated)
			_ = os.Rename(path, rotated)
		}
	}
	line, err := json.Marshal(rec)
	if err != nil {
		return err
	}
	return appendLogLines(path, string(line))
}

// SaveLastReport persists the latest scan or cleanup report JSON for the MCP
// mole://ai/last-report resource.
func SaveLastReport(env PathEnv, payload any) error {
	path := env.LastReportPath()
	if path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(payload, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// LoadLastReport reads the last persisted report JSON if available.
func LoadLastReport(env PathEnv) (string, error) {
	path := env.LastReportPath()
	if path == "" {
		return "{}", nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return `{"status":"no report recorded yet"}`, nil
		}
		return "", err
	}
	return string(data), nil
}

func appendLogLines(path string, lines ...string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	file, err := openAppendNoFollow(path, 0o600)
	if err != nil {
		return err
	}
	if info, statErr := file.Stat(); statErr == nil && info.Mode().IsRegular() && info.Mode().Perm()&0o077 != 0 {
		_ = file.Chmod(info.Mode().Perm() &^ 0o077)
	}
	_, writeErr := file.WriteString(strings.Join(lines, "\n") + "\n")
	closeErr := file.Close()
	if writeErr != nil {
		return writeErr
	}
	return closeErr
}

func escapeLogValue(value string) string {
	var b strings.Builder
	for i := 0; i < len(value); i++ {
		c := value[i]
		switch {
		case c == '\n':
			b.WriteString(`\n`)
		case c == '\r':
			b.WriteString(`\r`)
		case c == '\t':
			b.WriteString(`\t`)
		case c < 0x20 || c == 0x7f:
			fmt.Fprintf(&b, `\x%02x`, c)
		default:
			b.WriteByte(c)
		}
	}
	return b.String()
}

func logSizeText(bytes int64) string {
	switch {
	case bytes >= 1_000_000_000:
		scaled := (bytes*100 + 500_000_000) / 1_000_000_000
		return fmt.Sprintf("%d.%02dGB", scaled/100, scaled%100)
	case bytes >= 1_000_000:
		scaled := (bytes*10 + 500_000) / 1_000_000
		if scaled >= 10_000 {
			return "1.00GB"
		}
		return fmt.Sprintf("%d.%01dMB", scaled/10, scaled%10)
	case bytes >= 1_000:
		if kb := (bytes + 500) / 1000; kb < 1000 {
			return fmt.Sprintf("%dKB", kb)
		}
		return "1.0MB"
	default:
		return fmt.Sprintf("%dB", max(bytes, 0))
	}
}

func fixedSkipReason(raw string) string {
	lower := strings.ToLower(raw)
	switch {
	case strings.Contains(lower, "hosting current terminal") || strings.Contains(lower, "ancestor"):
		return "hosting-terminal"
	case strings.Contains(lower, "locked") || strings.Contains(lower, "open") || strings.Contains(lower, "running") || strings.Contains(lower, "active"):
		return "locked"
	case strings.Contains(lower, "protected") || strings.Contains(lower, "allowlist") || strings.Contains(lower, "document") || strings.Contains(lower, "symlink"):
		return "protected"
	case strings.Contains(lower, "permission"):
		return "permission-denied"
	default:
		return "skipped"
	}
}
