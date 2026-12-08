package main

import (
	"math"
	"runtime"
	"testing"

	"github.com/shirou/gopsutil/v4/disk"
	"golang.org/x/sys/unix"
)

// gopsutil v4.26.11 sets UsageStat.Used on darwin from ATTR_VOL_SPACEUSED, the
// space one APFS volume uses. For the sealed system volume at "/" that is
// about 14 GB on a disk where Total-Free is hundreds of GB, so the raw used
// figure must come from Total-Free (statfs Blocks-Bavail; APFS reports
// Bfree == Bavail), not from gopsutil's Used.
func TestRawDiskUsageIgnoresDarwinVolumeSpaceUsed(t *testing.T) {
	const gb = uint64(1_000_000_000)
	usage := &disk.UsageStat{
		Total:       995 * gb,
		Free:        235 * gb,
		Used:        14 * gb, // ATTR_VOL_SPACEUSED of the sealed system volume
		UsedPercent: 5.6,
	}

	used, pct := rawDiskUsage("darwin", usage)
	if used != 760*gb {
		t.Fatalf("raw used = %d, want Total-Free = %d", used, 760*gb)
	}
	wantPct := float64(760*gb) / float64(995*gb) * 100
	if math.Abs(pct-wantPct) > 0.001 {
		t.Fatalf("raw used percent = %.3f, want %.3f", pct, wantPct)
	}

	// A Free larger than Total cannot underflow into a huge used figure.
	used, pct = rawDiskUsage("darwin", &disk.UsageStat{Total: 10 * gb, Free: 11 * gb})
	if used != 0 || pct != 0 {
		t.Fatalf("Free > Total: got used=%d pct=%.2f, want 0, 0", used, pct)
	}

	// Elsewhere gopsutil's Used is still (Blocks-Bfree)*Bsize, which keeps the
	// filesystem reserve out of "used" (ext4), so it is left alone.
	used, pct = rawDiskUsage("linux", usage)
	if used != usage.Used || pct != usage.UsedPercent {
		t.Fatalf("linux: got used=%d pct=%.2f, want gopsutil values %d %.2f", used, pct, usage.Used, usage.UsedPercent)
	}
}

// The first fast snapshot (TUI first paint, --watch record 0) shows raw usage
// with no APFS correction, so it must agree with statfs on the real "/".
func TestCollectDisksFastRootUsedMatchesStatfs(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only: gopsutil's Used semantics differ only on darwin")
	}
	disks, err := collectDisksFast()
	if err != nil {
		t.Fatalf("collectDisksFast() error = %v", err)
	}
	var root *DiskStatus
	for i := range disks {
		if disks[i].Mount == "/" {
			root = &disks[i]
			break
		}
	}
	if root == nil {
		t.Fatalf("no / entry in collectDisksFast() output: %#v", disks)
	}

	var st unix.Statfs_t
	if err := unix.Statfs("/", &st); err != nil {
		t.Fatalf("statfs(/) error = %v", err)
	}
	bsize := uint64(st.Bsize)
	total := st.Blocks * bsize
	want := total - st.Bavail*bsize

	diff := root.Used - want
	if want > root.Used {
		diff = want - root.Used
	}
	if diff > 1<<30 {
		t.Fatalf("raw used for / = %d (%.1f%%), want within 1 GiB of statfs Total-Free = %d", root.Used, root.UsedPercent, want)
	}
	wantPct := float64(want) / float64(total) * 100
	if math.Abs(root.UsedPercent-wantPct) > 0.5 {
		t.Fatalf("used percent for / = %.2f, want about %.2f", root.UsedPercent, wantPct)
	}
}
