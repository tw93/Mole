//go:build windows

package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"time"

	"github.com/shirou/gopsutil/v4/process"
	"golang.org/x/sys/windows"
)

func listProcessesOS(ctx context.Context) ([]RawProcess, error) {
	return listProcessesGopsutil(ctx)
}

func isProcessAlive(pid int32) bool {
	if pid <= 0 {
		return false
	}
	exists, err := process.PidExists(pid)
	return err == nil && exists
}

func gracefulStopProcess(ctx context.Context, proc ProcessInfo, force bool) error {
	if proc.PID <= 0 {
		return fmt.Errorf("invalid PID %d", proc.PID)
	}
	if os.Getenv("MOLE_TEST_MODE") != "1" && os.Getenv("MOLE_TEST_NO_AUTH") != "1" {
		tCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		_ = exec.CommandContext(tCtx, "taskkill", "/PID", strconv.Itoa(int(proc.PID))).Run()
		cancel()
		if waitForProcessExit(ctx, proc.PID, 3*time.Second) {
			return nil
		}
	}
	if !force {
		return fmt.Errorf("process %d did not exit gracefully", proc.PID)
	}
	p, err := os.FindProcess(int(proc.PID))
	if err != nil {
		return err
	}
	return p.Kill()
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

// detectOpenFileLocks probes files on Windows using CreateFile with share mode 0
// so actively open SQLite databases and files are detected without external tools.
func detectOpenFileLocks(ctx context.Context, paths []string) map[string][]int32 {
	result := make(map[string][]int32)
	for _, p := range paths {
		if ctx.Err() != nil {
			break
		}
		clean := filepath.Clean(p)
		if isWindowsFileLocked(clean) {
			// Sentinel PID -1 signals "locked by active Windows handle".
			result[clean] = []int32{-1}
		}
	}
	return result
}

func isWindowsFileLocked(path string) bool {
	info, err := os.Lstat(path)
	if err != nil || info.IsDir() {
		return false
	}
	ptr, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return false
	}
	handle, err := windows.CreateFile(
		ptr,
		windows.GENERIC_READ|windows.GENERIC_WRITE,
		0, // exclusive share mode detects any open handle
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_ATTRIBUTE_NORMAL,
		0,
	)
	if err != nil {
		return err == windows.ERROR_SHARING_VIOLATION || err == windows.ERROR_LOCK_VIOLATION
	}
	_ = windows.CloseHandle(handle)
	return false
}

func detectOpenDBPathsForPIDs(_ context.Context, _ []int32) map[int32][]string {
	return map[int32][]string{}
}
