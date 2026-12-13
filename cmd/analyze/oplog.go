package main

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// deleteAudit writes one analyze delete batch into the logs the shell side
// keeps: operations.log rows in the shared format Mole Mac and the support
// diagnostic read ('[local time] [analyze run=<id>] ACTION path (detail)',
// framed by session markers), plus one deletions.log TSV row per item.
// Without it a Trash move made from analyze left no trace anywhere.
type deleteAudit struct {
	runID      string
	sizes      map[string]int64
	items      int
	bytes      int64
	writeError error
}

const analyzeLogCommand = "analyze"

func newDeleteAudit(sizes map[string]int64) *deleteAudit {
	now := time.Now()
	// Same opaque shape as the shell's run id: timestamp digits, pid, and two
	// numbers in $RANDOM's range.
	var noise [4]byte
	_, _ = rand.Read(noise[:])
	runID := fmt.Sprintf("%s-%d-%d-%d", now.Format("20060102150405"), os.Getpid(),
		binary.BigEndian.Uint16(noise[:2])&0x7fff, binary.BigEndian.Uint16(noise[2:])&0x7fff)
	return &deleteAudit{runID: runID, sizes: sizes}
}

func operationsLogEnabled() bool {
	return os.Getenv("MO_NO_OPLOG") != "1"
}

func moleLogDir() (string, bool) {
	state := os.Getenv("XDG_STATE_HOME")
	if !filepath.IsAbs(state) {
		home := os.Getenv("HOME")
		if home == "" {
			return "", false
		}
		state = filepath.Join(home, ".local", "state")
	}
	return filepath.Join(state, "mole"), true
}

func operationsLogPath() (string, bool) {
	dir, ok := moleLogDir()
	if !ok {
		return "", false
	}
	return filepath.Join(dir, "operations.log"), true
}

func deletionsLogPath() (path string, rotate bool) {
	if custom := os.Getenv("MOLE_DELETE_LOG"); custom != "" {
		// A custom path grants no ownership of the file next to it.
		return custom, false
	}
	dir, ok := moleLogDir()
	if !ok {
		return "", false
	}
	return filepath.Join(dir, "deletions.log"), true
}

// escapeLogValue mirrors _mole_escape_log_value in lib/core/base.sh: control
// bytes are written as \n, \r, \t or \xHH so a name cannot forge a record,
// and backslashes stay literal so history shows the name as it is on disk.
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

// logSizeText mirrors bytes_to_human in lib/core/base.sh, the size shape the
// support diagnostic keeps as a detail.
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

// Match OPLOG_MAX_SIZE in lib/core/log.sh. History reads operations.log,
// whose rotation belongs to the shell. Only Analyze writes deletions.log.
const deletionLogMaxSize = 5 << 20

func rotateDeletionLog(file *os.File, opened *unix.Stat_t) error {
	// Only oversized logs need a lock. A second Analyze may have opened
	// the same inode before the first moved it to .1.
	if err := unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return err
	}
	path := file.Name()
	var current unix.Stat_t
	if err := unix.Lstat(path, &current); err != nil {
		if errors.Is(err, unix.ENOENT) {
			return nil // Already rotated. Reopen the active path.
		}
		return err
	}
	if current.Dev != opened.Dev || current.Ino != opened.Ino {
		return nil
	}

	if current.Nlink != 1 || current.Uid != uint32(os.Geteuid()) {
		return errors.New("expected an unshared deletion log owned by the current user")
	}

	backup := path + ".1"
	var old unix.Stat_t
	if err := unix.Lstat(backup, &old); err == nil {
		if old.Mode&unix.S_IFMT != unix.S_IFREG || old.Nlink != 1 || old.Uid != current.Uid || old.Mode&0o200 == 0 {
			return errors.New("expected a writable, unshared deletion log backup")
		}
	} else if !errors.Is(err, unix.ENOENT) {
		return err
	}
	return os.Rename(path, backup)
}

func appendLogLines(path string, rotate bool, lines ...string) (err error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	flags := os.O_WRONLY | os.O_APPEND | os.O_CREATE | unix.O_NOFOLLOW | unix.O_NONBLOCK
	file, err := os.OpenFile(path, flags, 0o600)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, file.Close()) }()

	// Check the open file before tightening older logs. Never chmod a device
	// or a file shared with another name.
	var st unix.Stat_t
	if err := unix.Fstat(int(file.Fd()), &st); err != nil {
		return err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 {
		return errors.New("expected an unshared regular log file")
	}
	if st.Mode&0o077 != 0 {
		if err := file.Chmod(os.FileMode(st.Mode & 0o700)); err != nil {
			return err
		}
	}
	if rotate && st.Size > deletionLogMaxSize {
		err = rotateDeletionLog(file, &st)
		if err == nil {
			return appendLogLines(path, false, lines...)
		}
		// Keep the row on the open descriptor even if rotation failed.
		// A busy lock just means another writer can handle rotation.
		if errors.Is(err, unix.EWOULDBLOCK) {
			err = nil
		}
	}
	_, writeErr := file.WriteString(strings.Join(lines, "\n") + "\n")
	return errors.Join(err, writeErr)
}

func (a *deleteAudit) noteError(err error) {
	if err != nil && a.writeError == nil {
		a.writeError = err
	}
}

func (a *deleteAudit) commandField() string {
	return analyzeLogCommand + " run=" + a.runID
}

func (a *deleteAudit) appendOperation(lines ...string) {
	if !operationsLogEnabled() {
		return
	}
	path, ok := operationsLogPath()
	if !ok {
		return
	}
	a.noteError(appendLogLines(path, false, lines...))
}

func (a *deleteAudit) begin() {
	if a == nil {
		return
	}
	stamp := time.Now().Format("2006-01-02 15:04:05")
	a.appendOperation("", fmt.Sprintf("# ========== %s session started at %s ==========", a.commandField(), stamp))
}

// failureReason maps a Trash error to a fixed reason string; the support
// diagnostic keeps only fixed strings, and an error text can carry a path.
func failureReason(err error) string {
	text := err.Error()
	switch {
	case strings.Contains(text, "protected path"):
		return "protected"
	case strings.Contains(text, "timeout"):
		return "removal timed out"
	case errors.Is(err, os.ErrPermission):
		return "permission denied"
	default:
		return "trash-failed"
	}
}

// record logs one selected path. A path already gone before the move is
// not logged: analyze did nothing to it.
func (a *deleteAudit) record(path string, err error) {
	if a == nil || (err != nil && os.IsNotExist(err)) {
		return
	}
	size := a.sizes[path]
	stamp := time.Now().Format("2006-01-02 15:04:05")
	var line, status string
	if err == nil {
		line = fmt.Sprintf("[%s] [%s] TRASHED %s", stamp, a.commandField(), escapeLogValue(path))
		// Every row ends in one "(detail)", "-" when there is none, so
		// mo history can split it from a path that holds parentheses.
		detail := "-"
		if size > 0 {
			detail = logSizeText(size)
		}
		line += " (" + detail + ")"
		status = "ok"
		a.items++
		a.bytes += max(size, 0)
	} else {
		line = fmt.Sprintf("[%s] [%s] FAILED %s (%s)", stamp, a.commandField(), escapeLogValue(path), failureReason(err))
		status = "trash-failed"
	}
	a.appendOperation(line)

	if logPath, rotate := deletionsLogPath(); logPath != "" {
		sizeKB := (max(size, 0) + 1023) / 1024
		row := strings.Join([]string{
			time.Now().Format("2006-01-02T15:04:05-0700"),
			"trash",
			fmt.Sprintf("%d", sizeKB),
			status,
			escapeLogValue(path),
		}, "\t")
		a.noteError(appendLogLines(logPath, rotate, row))
	}
}

func (a *deleteAudit) end() {
	if a == nil {
		return
	}
	stamp := time.Now().Format("2006-01-02 15:04:05")
	a.appendOperation(fmt.Sprintf("# ========== %s session ended at %s, %d items, %s ==========",
		a.commandField(), stamp, a.items, logSizeText(a.bytes)))
}

// warning is the one status note a failed log write leaves, so the trail is
// never missing without the user being told.
func (a *deleteAudit) warning() string {
	if a == nil || a.writeError == nil {
		return ""
	}
	return "audit log unavailable"
}
