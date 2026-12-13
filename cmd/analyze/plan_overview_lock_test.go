//go:build darwin

package main

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestPlanOverviewReadDuringWriterContention(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	resetOverviewSnapshotForTest()
	t.Cleanup(resetOverviewSnapshotForTest)
	path := filepath.Join(home, "fixture")
	if err := storeOverviewSize(path, 100); err != nil {
		t.Fatal(err)
	}
	store, err := getOverviewSizeStorePath()
	if err != nil {
		t.Fatal(err)
	}
	lock, err := os.OpenFile(store+".lock", os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if err = unix.Flock(int(lock.Fd()), unix.LOCK_EX); err != nil {
		lock.Close()
		t.Fatal(err)
	}
	defer lock.Close()

	writeDone := make(chan error, 1)
	go func() { writeDone <- storeOverviewSize(path, 200) }()
	deadline := time.Now().Add(2 * time.Second)
	sawWriter := false
	for time.Now().Before(deadline) {
		var buf [65536]byte
		n := runtime.Stack(buf[:], true)
		for g := range strings.SplitSeq(string(buf[:n]), "\n\n") {
			if strings.Contains(g, "[syscall]") && strings.Contains(g, ".updateOverviewSnapshots(") {
				sawWriter = true
				break
			}
		}
		if sawWriter {
			break
		}
		time.Sleep(time.Millisecond)
	}
	if !sawWriter {
		if err = unix.Flock(int(lock.Fd()), unix.LOCK_UN); err != nil {
			t.Fatal(err)
		}
		<-writeDone
		t.Fatal("did not observe the writer waiting on the fixture lock")
	}
	type readResult struct {
		size int64
		err  error
	}
	readDone := make(chan readResult, 1)
	go func() { size, err := loadStoredOverviewSize(path); readDone <- readResult{size, err} }()
	blocked := false
	select {
	case r := <-readDone:
		if r.err != nil || r.size != 100 {
			t.Errorf("read while locked: %d, %v", r.size, r.err)
		}
	case <-time.After(350 * time.Millisecond):
		blocked = true
	}

	if err = unix.Flock(int(lock.Fd()), unix.LOCK_UN); err != nil {
		t.Fatal(err)
	}
	select {
	case err = <-writeDone:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("writer did not recover")
	}
	if blocked {
		<-readDone
		t.Error("reader stalled behind a writer waiting for the external lock")
	}
	if final, err := loadStoredOverviewSize(path); err != nil || final != 200 {
		t.Fatalf("after unlock: %d, %v", final, err)
	}
}
