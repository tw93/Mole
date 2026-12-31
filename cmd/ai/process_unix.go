//go:build !windows

package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func listProcessesOS(ctx context.Context) ([]RawProcess, error) {
	if procs, ok := listProcessesFastPS(ctx); ok {
		return procs, nil
	}
	return listProcessesGopsutil(ctx)
}

// listProcessesFastPS collects all OS processes in one ~15ms /bin/ps call
// instead of spawning hundreds of per-PID probes through gopsutil on macOS.
func listProcessesFastPS(ctx context.Context) ([]RawProcess, bool) {
	psBin := "/bin/ps"
	if _, err := os.Stat(psBin); err != nil {
		var lookErr error
		psBin, lookErr = exec.LookPath("ps")
		if lookErr != nil {
			return nil, false
		}
	}
	pCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	out, err := exec.CommandContext(pCtx, psBin, "-axo", "pid=,ppid=,rss=,etime=,command=").Output()
	if err != nil || len(out) == 0 {
		return nil, false
	}

	now := time.Now()
	var procs []RawProcess
	sc := bufio.NewScanner(bytes.NewReader(out))
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		pidStr, rest, ok := cutField(line)
		if !ok {
			continue
		}
		ppidStr, rest, ok := cutField(rest)
		if !ok {
			continue
		}
		rssStr, rest, ok := cutField(rest)
		if !ok {
			continue
		}
		etimeStr, cmdline, ok := cutField(rest)
		if !ok {
			continue
		}

		pid, err1 := strconv.ParseInt(pidStr, 10, 32)
		ppid, err2 := strconv.ParseInt(ppidStr, 10, 32)
		rssKB, err3 := strconv.ParseUint(rssStr, 10, 64)
		if err1 != nil || err2 != nil || err3 != nil || pid <= 0 {
			continue
		}

		exe, name := extractExeAndName(cmdline)
		uptimeSec := parsePSEtime(etimeStr)
		var createMS int64
		if uptimeSec > 0 {
			createMS = now.Add(-time.Duration(uptimeSec) * time.Second).UnixMilli()
		}

		procs = append(procs, RawProcess{
			PID:        int32(pid),
			PPID:       int32(ppid),
			Name:       name,
			Exe:        exe,
			Cmdline:    cmdline,
			RSSBytes:   rssKB * 1024,
			CreateTime: createMS,
		})
	}
	return procs, len(procs) > 0
}

func cutField(s string) (string, string, bool) {
	s = strings.TrimLeft(s, " \t")
	if s == "" {
		return "", "", false
	}
	i := strings.IndexAny(s, " \t")
	if i == -1 {
		return s, "", true
	}
	return s[:i], strings.TrimLeft(s[i:], " \t"), true
}

func extractExeAndName(cmdline string) (string, string) {
	cmdline = strings.TrimSpace(cmdline)
	if cmdline == "" {
		return "", ""
	}
	// Preserve macOS .app paths that contain spaces (e.g. "/Applications/Trae CN.app/...").
	if idx := strings.Index(cmdline, ".app/Contents/MacOS/"); idx != -1 {
		end := strings.Index(cmdline[idx:], " -")
		exe := cmdline
		if end != -1 {
			exe = strings.TrimSpace(cmdline[:idx+end])
		}
		return exe, filepath.Base(exe)
	}
	first, _, _ := cutField(cmdline)
	return first, filepath.Base(first)
}

// parsePSEtime parses ps etime format: [[dd-]hh:]mm:ss.
func parsePSEtime(s string) int64 {
	s = strings.TrimSpace(s)
	if s == "" {
		return 0
	}
	var days int64
	if dStr, rest, hasDays := strings.Cut(s, "-"); hasDays {
		days, _ = strconv.ParseInt(dStr, 10, 64)
		s = rest
	}
	parts := strings.Split(s, ":")
	var h, m, sec int64
	switch len(parts) {
	case 3:
		h, _ = strconv.ParseInt(parts[0], 10, 64)
		m, _ = strconv.ParseInt(parts[1], 10, 64)
		sec, _ = strconv.ParseInt(parts[2], 10, 64)
	case 2:
		m, _ = strconv.ParseInt(parts[0], 10, 64)
		sec, _ = strconv.ParseInt(parts[1], 10, 64)
	case 1:
		sec, _ = strconv.ParseInt(parts[0], 10, 64)
	}
	return days*86400 + h*3600 + m*60 + sec
}

func isProcessAlive(pid int32) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(int(pid), 0)
	if err == nil {
		return true
	}
	return !errors.Is(err, syscall.ESRCH)
}

func gracefulStopProcess(ctx context.Context, proc ProcessInfo, force bool) error {
	if proc.PID <= 1 {
		return errors.New("refusing to stop system PID")
	}
	// On macOS, prefer graceful AppleScript quit for GUI apps unless running
	// under MOLE_TEST_MODE / MOLE_TEST_NO_AUTH (which must never invoke real osascript).
	if runtime.GOOS == "darwin" && proc.QuitAppName != "" &&
		os.Getenv("MOLE_TEST_MODE") != "1" && os.Getenv("MOLE_TEST_NO_AUTH") != "1" {
		script := fmt.Sprintf("tell application %q to quit", proc.QuitAppName)
		qCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		_ = exec.CommandContext(qCtx, "/usr/bin/osascript", "-e", script).Run()
		cancel()
		if waitForProcessExit(ctx, proc.PID, 3*time.Second) {
			return nil
		}
	}

	if err := syscall.Kill(int(proc.PID), syscall.SIGTERM); err != nil {
		if errors.Is(err, syscall.ESRCH) {
			return nil
		}
		return err
	}
	if waitForProcessExit(ctx, proc.PID, 3*time.Second) {
		return nil
	}
	if force {
		if err := syscall.Kill(int(proc.PID), syscall.SIGKILL); err != nil && !errors.Is(err, syscall.ESRCH) {
			return err
		}
		_ = waitForProcessExit(ctx, proc.PID, 2*time.Second)
		return nil
	}
	return fmt.Errorf("process %d did not exit after SIGTERM", proc.PID)
}

func waitForProcessExit(ctx context.Context, pid int32, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if !isProcessAlive(pid) {
			return true
		}
		select {
		case <-ctx.Done():
			return !isProcessAlive(pid)
		case <-time.After(100 * time.Millisecond):
		}
	}
	return !isProcessAlive(pid)
}

func detectOpenFileLocks(ctx context.Context, paths []string) map[string][]int32 {
	result := make(map[string][]int32)
	if len(paths) == 0 {
		return result
	}
	if runtime.GOOS == "linux" {
		if locks, ok := detectLinuxProcLocks(ctx, paths); ok {
			return locks
		}
	}
	lsofBin := "/usr/sbin/lsof"
	if _, err := os.Stat(lsofBin); err != nil {
		var lookErr error
		lsofBin, lookErr = exec.LookPath("lsof")
		if lookErr != nil {
			return result
		}
	}

	// Never run dozens of slow sequential lsof invocations across hundreds of
	// paths: cap total lsof budget to 2s and pass -w -b (avoid kernel blocks
	// on FUSE/iCloud/NFS mounts).
	const maxDirectLsofPaths = 128
	queried := paths
	if len(queried) > maxDirectLsofPaths {
		queried = queried[:maxDirectLsofPaths]
	}

	lsofCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()

	args := make([]string, 0, len(queried)+6)
	args = append(args, "-n", "-P", "-w", "-b", "-F", "pn", "--")
	args = append(args, queried...)

	out, _ := exec.CommandContext(lsofCtx, lsofBin, args...).Output()
	parseLsofFieldOutput(out, queried, result)
	return result
}

func parseLsofFieldOutput(out []byte, queriedPaths []string, dest map[string][]int32) {
	if len(out) == 0 {
		return
	}
	var currentPID int32
	scanner := bufio.NewScanner(bytes.NewReader(out))
	for scanner.Scan() {
		line := scanner.Text()
		if len(line) < 2 {
			continue
		}
		switch line[0] {
		case 'p':
			if pid, err := strconv.ParseInt(line[1:], 10, 32); err == nil {
				currentPID = int32(pid)
			}
		case 'n':
			if currentPID <= 0 {
				continue
			}
			openPath := filepath.Clean(line[1:])
			for _, qp := range queriedPaths {
				cqp := filepath.Clean(qp)
				if openPath == cqp || strings.HasPrefix(openPath, cqp+string(os.PathSeparator)) {
					dest[cqp] = appendUniquePID(dest[cqp], currentPID)
				}
			}
		}
	}
}

func detectOpenDBPathsForPIDs(ctx context.Context, pids []int32) map[int32][]string {
	result := make(map[int32][]string)
	if len(pids) == 0 {
		return result
	}
	if runtime.GOOS == "linux" {
		if dbs, ok := detectLinuxProcOpenDBs(ctx, pids); ok {
			return dbs
		}
	}
	lsofBin := "/usr/sbin/lsof"
	if _, err := os.Stat(lsofBin); err != nil {
		var lookErr error
		lsofBin, lookErr = exec.LookPath("lsof")
		if lookErr != nil {
			return result
		}
	}

	pidStrings := make([]string, 0, len(pids))
	for _, pid := range pids {
		pidStrings = append(pidStrings, strconv.Itoa(int(pid)))
	}
	cCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	out, _ := exec.CommandContext(cCtx, lsofBin, "-n", "-P", "-w", "-b", "-F", "pn", "-p", strings.Join(pidStrings, ",")).Output()
	cancel()

	var currentPID int32
	scanner := bufio.NewScanner(bytes.NewReader(out))
	for scanner.Scan() {
		line := scanner.Text()
		if len(line) < 2 {
			continue
		}
		switch line[0] {
		case 'p':
			if pid, err := strconv.ParseInt(line[1:], 10, 32); err == nil {
				currentPID = int32(pid)
			}
		case 'n':
			if currentPID <= 0 {
				continue
			}
			p := line[1:]
			if isDatabaseLikePath(p) {
				result[currentPID] = appendUniqueString(result[currentPID], p)
			}
		}
	}
	return result
}

func detectLinuxProcLocks(ctx context.Context, paths []string) (map[string][]int32, bool) {
	procEntries, err := os.ReadDir("/proc")
	if err != nil {
		return nil, false
	}
	cleaned := make([]string, 0, len(paths))
	for _, p := range paths {
		cleaned = append(cleaned, filepath.Clean(p))
	}
	result := make(map[string][]int32)
	for _, pe := range procEntries {
		if ctx.Err() != nil {
			break
		}
		if !pe.IsDir() {
			continue
		}
		pidVal, err := strconv.ParseInt(pe.Name(), 10, 32)
		if err != nil || pidVal <= 0 {
			continue
		}
		fdDir := filepath.Join("/proc", pe.Name(), "fd")
		fds, err := os.ReadDir(fdDir)
		if err != nil {
			continue
		}
		for _, fd := range fds {
			target, err := os.Readlink(filepath.Join(fdDir, fd.Name()))
			if err != nil || !strings.HasPrefix(target, "/") {
				continue
			}
			target = strings.TrimSuffix(target, " (deleted)")
			for _, cqp := range cleaned {
				if target == cqp || strings.HasPrefix(target, cqp+"/") {
					result[cqp] = appendUniquePID(result[cqp], int32(pidVal))
				}
			}
		}
	}
	return result, true
}

func detectLinuxProcOpenDBs(ctx context.Context, pids []int32) (map[int32][]string, bool) {
	if _, err := os.Stat("/proc"); err != nil {
		return nil, false
	}
	result := make(map[int32][]string)
	for _, pid := range pids {
		if ctx.Err() != nil {
			break
		}
		fdDir := filepath.Join("/proc", strconv.Itoa(int(pid)), "fd")
		fds, err := os.ReadDir(fdDir)
		if err != nil {
			continue
		}
		for _, fd := range fds {
			target, err := os.Readlink(filepath.Join(fdDir, fd.Name()))
			if err != nil {
				continue
			}
			target = strings.TrimSuffix(target, " (deleted)")
			if isDatabaseLikePath(target) {
				result[pid] = appendUniqueString(result[pid], target)
			}
		}
	}
	return result, true
}

func isDatabaseLikePath(p string) bool {
	lower := strings.ToLower(p)
	return strings.HasSuffix(lower, ".db") ||
		strings.HasSuffix(lower, ".db-wal") ||
		strings.HasSuffix(lower, ".db-shm") ||
		strings.HasSuffix(lower, ".sqlite") ||
		strings.HasSuffix(lower, ".sqlite-wal") ||
		strings.HasSuffix(lower, ".sqlite-shm") ||
		strings.Contains(lower, "/conversations/")
}

func appendUniquePID(list []int32, pid int32) []int32 {
	for _, existing := range list {
		if existing == pid {
			return list
		}
	}
	return append(list, pid)
}

func appendUniqueString(list []string, s string) []string {
	for _, existing := range list {
		if existing == s {
			return list
		}
	}
	return append(list, s)
}
