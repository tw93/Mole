package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestOverviewReadWhileWriterWaitsForFileLock(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	path := filepath.Join(home, "first")
	if err := storeOverviewSize(path, 100); err != nil {
		t.Fatal(err)
	}
	store, err := getOverviewSizeStorePath()
	if err != nil {
		t.Fatal(err)
	}
	lock, err := os.Open(store + ".lock")
	if err != nil {
		t.Fatal(err)
	}
	var workers sync.WaitGroup
	defer workers.Wait()
	defer lock.Close() //nolint:errcheck
	if err := unix.Flock(int(lock.Fd()), unix.LOCK_EX); err != nil {
		t.Fatal(err)
	}

	// Wait for the writer to open the lock file, without guessing how
	// long it takes to start or depending on a goroutine stack trace.
	fd, err := unix.InotifyInit1(unix.IN_CLOEXEC | unix.IN_NONBLOCK)
	if err != nil {
		t.Fatal(err)
	}
	events := os.NewFile(uintptr(fd), "inotify")
	defer events.Close() //nolint:errcheck
	if _, err := unix.InotifyAddWatch(fd, lock.Name(), unix.IN_OPEN); err != nil {
		t.Fatal(err)
	}
	workers.Go(func() {
		if err := storeOverviewSize(path, 200); err != nil {
			t.Error(err)
		}
	})
	if err := events.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	var event [unix.SizeofInotifyEvent]byte
	if _, err := events.Read(event[:]); err != nil {
		t.Fatalf("waiting for writer to open lock: %v", err)
	}

	read := make(chan struct{})
	workers.Go(func() {
		defer close(read)
		if got, err := loadStoredOverviewSize(path); err != nil || got != 100 {
			t.Errorf("while locked: got %d, %v, want 100", got, err)
		}
	})
	select {
	case <-read:
	case <-time.After(2 * time.Second):
		t.Fatal("reader stalled behind a writer waiting for the file lock")
	}
	if err := unix.Flock(int(lock.Fd()), unix.LOCK_UN); err != nil {
		t.Fatal(err)
	}
	workers.Wait()
	if got, err := loadStoredOverviewSize(path); err != nil || got != 200 {
		t.Fatalf("after unlock: got %d, %v, want 200", got, err)
	}
}

// A second Analyze refreshes one row and invalidates another while the
// original process still has both old values in memory.
func TestOverviewSnapshotAcrossProcesses(t *testing.T) {
	const child = "MOLE_TEST_OVERVIEW_HOME"
	if home := os.Getenv(child); home != "" {
		t.Setenv("HOME", home)
		if err := storeOverviewSize(filepath.Join(home, "first"), 200); err != nil {
			t.Fatal(err)
		}
		removeOverviewSnapshots(filepath.Join(home, "removed"))
		return
	}

	for _, mode := range []string{"read", "store", "invalidate"} {
		t.Run(mode, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			resetOverviewSnapshotForTest()
			t.Cleanup(resetOverviewSnapshotForTest)
			first, removed, other := filepath.Join(home, "first"), filepath.Join(home, "removed"), filepath.Join(home, "other")
			for _, path := range []string{first, removed, other} {
				if err := storeOverviewSize(path, 100); err != nil {
					t.Fatal(err)
				}
			}
			if got, err := loadStoredOverviewSize(first); err != nil || got != 100 {
				t.Fatalf("warm cache: got %d, %v", got, err)
			}

			ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestOverviewSnapshotAcrossProcesses$")
			cmd.Env = append(os.Environ(), child+"="+home)
			if out, err := cmd.CombinedOutput(); err != nil {
				t.Fatalf("child: %v\n%s", err, out)
			}

			// Exercise both writers without an intervening read, then verify
			// what a fresh process would load from disk.
			wantOther := int64(100)
			switch mode {
			case "store":
				wantOther = 300
				if err := storeOverviewSize(other, wantOther); err != nil {
					t.Fatal(err)
				}
				resetOverviewSnapshotForTest()
			case "invalidate":
				wantOther = 0
				removeOverviewSnapshots(other)
				resetOverviewSnapshotForTest()
			}
			for path, want := range map[string]int64{first: 200, removed: 0, other: wantOther} {
				got, err := loadStoredOverviewSize(path)
				if got != want || (err != nil) != (want == 0) {
					t.Errorf("%s: got %d, %v, want %d", filepath.Base(path), got, err, want)
				}
			}
		})
	}
}
