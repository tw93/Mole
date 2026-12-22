//go:build darwin

package main

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// Warm two process-local views before either saves, then verify the readers'
// changes and invalidations against the same on-disk snapshot.
func TestOverviewSnapshotAcrossProcesses(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	first, second := filepath.Join(home, "first"), filepath.Join(home, "second")
	if err := storeOverviewSize(first, 100); err != nil {
		t.Fatal(err)
	}
	a := startOverviewCacheProcess(t, first, second)
	b := startOverviewCacheProcess(t, first, second)
	a("read", "100 0")
	b("read", "100 0")
	a("refresh", "ok")
	b("store", "ok")
	c := startOverviewCacheProcess(t, first, second)
	c("read", "200 300")
	a("read", "200 300")
	b("read", "200 300")
	a("invalidate", "ok")
	b("refresh-second", "ok")
	a("read", "0 400")
	b("read", "0 400")
	c("read", "0 400")
}

func startOverviewCacheProcess(t *testing.T, first, second string) func(string, string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestOverviewCacheChildProcess$")
	cmd.Env = append(os.Environ(), "MOLE_OVERVIEW_TEST_FIRST="+first, "MOLE_OVERVIEW_TEST_SECOND="+second)
	cmd.Stderr = os.Stderr
	input, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	output, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = input.Close()
		if err := cmd.Wait(); err != nil {
			t.Errorf("overview fixture child: %v", err)
		}
	})
	scanner := bufio.NewScanner(output)
	return func(command, expected string) {
		t.Helper()
		if _, err := fmt.Fprintln(input, command); err != nil {
			t.Fatal(err)
		}
		if !scanner.Scan() {
			t.Fatalf("%s: no reply (%v)", command, scanner.Err())
		}
		if got := scanner.Text(); got != expected {
			t.Fatalf("%s: got %q, want %q", command, got, expected)
		}
	}
}

func TestOverviewCacheChildProcess(t *testing.T) {
	first := os.Getenv("MOLE_OVERVIEW_TEST_FIRST")
	if first == "" {
		return
	}
	second := os.Getenv("MOLE_OVERVIEW_TEST_SECOND")
	scanner := bufio.NewScanner(os.Stdin)
	for scanner.Scan() {
		var err error
		switch scanner.Text() {
		case "read":
			a, _ := loadStoredOverviewSize(first)
			b, _ := loadStoredOverviewSize(second)
			fmt.Println(a, b)
			continue
		case "hold":
			err = updateOverviewSnapshots(func() bool {
				snapshot, ok := overviewSnapshotCache[first]
				if !ok {
					t.Fatal("missing first snapshot")
				}
				snapshot.Size = 200
				overviewSnapshotCache[first] = snapshot
				fmt.Println("locked")
				if !scanner.Scan() || scanner.Text() != "release" {
					t.Fatal("missing release")
				}
				return true
			})
		case "contend":
			path, err := getOverviewSizeStorePath()
			if err != nil {
				t.Fatal(err)
			}
			lock, err := os.OpenFile(path+".lock", os.O_RDWR, 0)
			if err != nil {
				t.Fatal(err)
			}
			probe := unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB)
			if err := lock.Close(); err != nil {
				t.Fatal(err)
			}
			if probe != unix.EWOULDBLOCK {
				t.Fatalf("expected busy lock, got %v", probe)
			}
			fmt.Println("busy")
			// The next read command cannot run until this write completes.
			if err := storeOverviewSize(second, 300); err != nil {
				t.Fatal(err)
			}
			continue
		case "refresh":
			err = storeOverviewSize(first, 200)
		case "store":
			err = storeOverviewSize(second, 300)
		case "invalidate":
			removeOverviewSnapshots(first)
		case "refresh-second":
			err = storeOverviewSize(second, 400)
		default:
			t.Fatalf("unknown fixture command %q", scanner.Text())
		}
		if err != nil {
			t.Fatal(err)
		}
		fmt.Println("ok")
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
}

func TestOverviewSnapshotContendedWriters(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	first, second := filepath.Join(home, "first"), filepath.Join(home, "second")
	if err := storeOverviewSize(first, 100); err != nil {
		t.Fatal(err)
	}
	a := startOverviewCacheProcess(t, first, second)
	b := startOverviewCacheProcess(t, first, second)
	reader := startOverviewCacheProcess(t, first, second)
	b("read", "100 0")
	a("hold", "locked")
	b("contend", "busy")
	// A cold reader must see the last committed value before we release A.
	reader("read", "100 0")
	a("release", "ok")
	b("read", "200 300")
	reader("read", "200 300")
	a("read", "200 300")
}
