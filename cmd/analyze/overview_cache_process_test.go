package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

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
