package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/shirou/gopsutil/v4/disk"
)

func TestShouldSkipDiskPartition(t *testing.T) {
	tests := []struct {
		name string
		part disk.PartitionStat
		want bool
	}{
		{"keep ext4 root", disk.PartitionStat{Device: "/dev/vda2", Mountpoint: "/", Fstype: "ext4"}, false},
		{"keep btrfs home subvolume", disk.PartitionStat{Device: "/dev/nvme0n1p2", Mountpoint: "/home", Fstype: "btrfs"}, false},
		{"keep removable media", disk.PartitionStat{Device: "/dev/sdb1", Mountpoint: "/run/media/me/USB", Fstype: "exfat"}, false},
		{"keep ntfs-3g external", disk.PartitionStat{Device: "/dev/sdc1", Mountpoint: "/mnt/data", Fstype: "fuseblk"}, false},
		{"skip tmpfs", disk.PartitionStat{Device: "tmpfs", Mountpoint: "/tmp", Fstype: "tmpfs"}, true},
		{"skip proc", disk.PartitionStat{Device: "proc", Mountpoint: "/proc", Fstype: "proc"}, true},
		{"skip run tmpfs", disk.PartitionStat{Device: "tmpfs", Mountpoint: "/run/user/1000", Fstype: "tmpfs"}, true},
		{"skip docker overlay", disk.PartitionStat{Device: "overlay", Mountpoint: "/var/lib/docker/overlay2/x/merged", Fstype: "overlay"}, true},
		{"skip snap squashfs", disk.PartitionStat{Device: "/dev/loop3", Mountpoint: "/snap/core/1", Fstype: "squashfs"}, true},
		{"skip loop device", disk.PartitionStat{Device: "/dev/loop0", Mountpoint: "/mnt/img", Fstype: "ext4"}, true},
		{"skip sshfs", disk.PartitionStat{Device: "me@host:/", Mountpoint: "/mnt/remote", Fstype: "fuse.sshfs"}, true},
		{"skip nfs", disk.PartitionStat{Device: "host:/export", Mountpoint: "/mnt/nfs", Fstype: "nfs4"}, true},
		{"skip cifs", disk.PartitionStat{Device: "//server/share", Mountpoint: "/mnt/share", Fstype: "cifs"}, true},
		{"skip devtmpfs", disk.PartitionStat{Device: "devtmpfs", Mountpoint: "/dev", Fstype: "devtmpfs"}, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := shouldSkipDiskPartition(tt.part); got != tt.want {
				t.Fatalf("shouldSkipDiskPartition(%+v) = %v, want %v", tt.part, got, tt.want)
			}
		})
	}
}

func TestParseMountinfo(t *testing.T) {
	raw := strings.Join([]string{
		"22 1 253:1 / / rw,relatime shared:1 - ext4 /dev/mapper/vg-root rw,errors=remount-ro",
		"30 22 0:27 / /proc rw,nosuid,nodev,noexec,relatime shared:12 - proc proc rw",
		`41 22 8:17 / /mnt/My\040Disk rw,relatime - btrfs /dev/sdb1 rw,subvolid=5`,
		"garbage line",
	}, "\n")
	got := parseMountinfo(raw)
	if len(got) != 3 {
		t.Fatalf("parseMountinfo() = %d entries, want 3: %#v", len(got), got)
	}
	if got[0].Device != "/dev/mapper/vg-root" || got[0].Mountpoint != "/" || got[0].Fstype != "ext4" {
		t.Fatalf("root entry = %#v", got[0])
	}
	if got[2].Mountpoint != "/mnt/My Disk" || got[2].Fstype != "btrfs" || got[2].Device != "/dev/sdb1" {
		t.Fatalf("octal escape / btrfs entry = %#v", got[2])
	}
}

func TestReadMountinfoMissingFile(t *testing.T) {
	if _, err := readMountinfo(filepath.Join(t.TempDir(), "missing")); err == nil {
		t.Fatal("readMountinfo() on a missing file returned nil error")
	}
}

func TestCollectDisksDedupesBtrfsSubvolumesBySourceAndFstype(t *testing.T) {
	origPartitions, origUsage := diskPartitionsFunc, diskUsageFunc
	t.Cleanup(func() { diskPartitionsFunc, diskUsageFunc = origPartitions, origUsage })

	const total = uint64(100) << 30
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		// "/home" is listed before "/" to prove the root mount wins the dedupe.
		return []disk.PartitionStat{
			{Device: "/dev/nvme0n1p2", Mountpoint: "/home", Fstype: "btrfs"},
			{Device: "/dev/nvme0n1p2", Mountpoint: "/", Fstype: "btrfs"},
			{Device: "/dev/nvme0n1p2", Mountpoint: "/var/log", Fstype: "btrfs"},
			{Device: "/dev/nvme0n1p1", Mountpoint: "/boot", Fstype: "vfat"},
			{Device: "tmpfs", Mountpoint: "/tmp", Fstype: "tmpfs"},
			{Device: "/dev/sdb1", Mountpoint: "/mnt/other", Fstype: "ext4"},
		}, nil
	}
	diskUsageFunc = func(path string) (*disk.UsageStat, error) {
		size := total
		if path == "/boot" {
			size = 512 << 20
		}
		return &disk.UsageStat{Path: path, Total: size, Used: size / 2, UsedPercent: 50}, nil
	}

	got, err := collectDisks()
	if err != nil {
		t.Fatalf("collectDisks() error = %v", err)
	}
	if len(got) != 2 {
		t.Fatalf("collectDisks() = %d disks, want 2 (btrfs once, ext4 once): %#v", len(got), got)
	}
	if got[0].Mount != "/" || got[1].Mount != "/mnt/other" {
		t.Fatalf("mounts = %q, %q, want / then /mnt/other", got[0].Mount, got[1].Mount)
	}
}

func TestCollectDisksKeepsTwoDistinctSameSizeDisks(t *testing.T) {
	origPartitions, origUsage := diskPartitionsFunc, diskUsageFunc
	t.Cleanup(func() { diskPartitionsFunc, diskUsageFunc = origPartitions, origUsage })

	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{
			{Device: "/dev/sda1", Mountpoint: "/", Fstype: "ext4"},
			{Device: "/dev/sdb1", Mountpoint: "/data", Fstype: "ext4"},
		}, nil
	}
	diskUsageFunc = func(path string) (*disk.UsageStat, error) {
		return &disk.UsageStat{Path: path, Total: 1 << 40, Used: 1 << 39, UsedPercent: 50}, nil
	}
	got, err := collectDisks()
	if err != nil || len(got) != 2 {
		t.Fatalf("collectDisks() = %#v, %v; want both identical-size disks", got, err)
	}
}

func TestCollectDisksKeepsRootWithinLimit(t *testing.T) {
	origPartitions, origUsage := diskPartitionsFunc, diskUsageFunc
	t.Cleanup(func() { diskPartitionsFunc, diskUsageFunc = origPartitions, origUsage })

	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{
			{Device: "/dev/sda1", Mountpoint: "/", Fstype: "ext4"},
			{Device: "/dev/sda2", Mountpoint: "/var", Fstype: "ext4"},
			{Device: "/dev/sdb1", Mountpoint: "/home", Fstype: "ext4"},
			{Device: "/dev/sdc1", Mountpoint: "/srv", Fstype: "ext4"},
			{Device: "/dev/sdd1", Mountpoint: "/data", Fstype: "ext4"},
		}, nil
	}
	for _, tc := range []struct {
		rootGiB uint64
		want    [3]string
	}{
		{200, [3]string{"/home", "/srv", "/"}},   // Smaller than all four data partitions.
		{900, [3]string{"/home", "/", "/srv"}},   // Already visible.
		{0, [3]string{"/home", "/srv", "/data"}}, // No usable root.
	} {
		sizes := map[string]uint64{"/": tc.rootGiB, "/home": 1024, "/srv": 800, "/data": 600, "/var": 400}
		diskUsageFunc = func(path string) (*disk.UsageStat, error) {
			return &disk.UsageStat{Path: path, Total: sizes[path] << 30}, nil
		}
		got, err := collectDisks()
		if err != nil || len(got) != len(tc.want) {
			t.Fatalf("root %d GiB: collectDisks() = %#v, %v; want three disks", tc.rootGiB, got, err)
		}
		if mounts := [3]string{got[0].Mount, got[1].Mount, got[2].Mount}; mounts != tc.want {
			t.Errorf("root %d GiB: mounts = %v, want %v", tc.rootGiB, mounts, tc.want)
		}
	}
}

func TestCollectDisksDoesNotRunExternalCommands(t *testing.T) {
	origPartitions, origUsage := diskPartitionsFunc, diskUsageFunc
	origRunCmd, origCommandExists := runCmd, commandExists
	t.Cleanup(func() {
		diskPartitionsFunc, diskUsageFunc = origPartitions, origUsage
		runCmd, commandExists = origRunCmd, origCommandExists
	})
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{{Device: "/dev/vda2", Mountpoint: "/", Fstype: "ext4"}}, nil
	}
	diskUsageFunc = func(path string) (*disk.UsageStat, error) {
		return &disk.UsageStat{Path: path, Total: 2 << 30, Used: 1 << 30, UsedPercent: 50}, nil
	}
	commandExists = func(name string) bool {
		t.Fatalf("collectDisks() checked external command %q", name)
		return false
	}
	runCmd = func(context.Context, string, ...string) (string, error) {
		t.Fatal("collectDisks() ran an external command")
		return "", errors.New("unexpected command")
	}
	for _, collect := range []func() ([]DiskStatus, error){collectDisks, collectDisksFast} {
		got, err := collect()
		if err != nil || len(got) != 1 {
			t.Fatalf("collect() = %#v, %v", got, err)
		}
		if got[0].SmartStatus != smartStatusUnknown || got[0].External {
			t.Fatalf("collect() = %#v, want internal disk with unknown SMART", got[0])
		}
	}
}

func TestIsExternalMount(t *testing.T) {
	for mount, want := range map[string]bool{
		"/": false, "/home": false, "/run/media/me/USB": true, "/media/me/USB": true, "/mnt/data": false,
	} {
		if got := isExternalMount(mount); got != want {
			t.Fatalf("isExternalMount(%q) = %v, want %v", mount, got, want)
		}
	}
}

func TestIsPhysicalDiskNameCountsWholeDisksOnly(t *testing.T) {
	root := t.TempDir()
	for _, name := range []string{"sda", "nvme0n1", "dm-0", "loop0", "md0", "vda"} {
		if err := os.MkdirAll(filepath.Join(root, "sys/block", name), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	for name, want := range map[string]bool{
		"sda": true, "nvme0n1": true, "vda": true,
		"sda1": false, "nvme0n1p1": false, // partitions have no /sys/block entry
		"dm-0": false, "loop0": false, "md0": false,
	} {
		if got := isPhysicalDiskName(name, root); got != want {
			t.Fatalf("isPhysicalDiskName(%q) = %v, want %v", name, got, want)
		}
	}
}

func TestTrashSizeCountsXDGTrashFiles(t *testing.T) {
	data := t.TempDir()
	t.Setenv("XDG_DATA_HOME", data)
	files := filepath.Join(data, "Trash", "files")
	if err := os.MkdirAll(files, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(files, "a.bin"), make([]byte, 1500), 0o644); err != nil {
		t.Fatal(err)
	}
	size, approx := scanTrashSize()
	if size != 1500 || approx {
		t.Fatalf("scanTrashSize() = %d, %v; want 1500, false", size, approx)
	}
}

func TestDiskStatusJSONAndNDJSONAlwaysIncludeSMARTStatus(t *testing.T) {
	snapshot := MetricsSnapshot{
		Disks: []DiskStatus{{Mount: "/", SmartStatus: smartStatusUnsupported}},
	}

	oneShot, err := json.Marshal(snapshot)
	if err != nil {
		t.Fatalf("json.Marshal() error = %v", err)
	}
	if !strings.Contains(string(oneShot), `"smart_status":"unsupported"`) {
		t.Fatalf("JSON missing smart_status: %s", oneShot)
	}

	var stream bytes.Buffer
	encoder := json.NewEncoder(&stream)
	if err := encoder.Encode(snapshot); err != nil {
		t.Fatalf("first NDJSON encode error = %v", err)
	}
	snapshot.Disks[0].SmartStatus = smartStatusUnknown
	if err := encoder.Encode(snapshot); err != nil {
		t.Fatalf("second NDJSON encode error = %v", err)
	}
	lines := strings.Split(strings.TrimSpace(stream.String()), "\n")
	if len(lines) != 2 || !strings.Contains(lines[0], `"smart_status":"unsupported"`) ||
		!strings.Contains(lines[1], `"smart_status":"unknown"`) {
		t.Fatalf("NDJSON smart_status lines = %q", lines)
	}
}

func TestDiskIORatesTrackEachDevice(t *testing.T) {
	counter := func(read, write uint64) disk.IOCountersStat {
		return disk.IOCountersStat{ReadBytes: read << 20, WriteBytes: write << 20}
	}
	var c Collector
	now := time.Unix(100, 0)
	check := func(counters map[string]disk.IOCountersStat, read, write float64) {
		t.Helper()
		got := c.diskIORates(now, counters)
		if got.ReadRate != read || got.WriteRate != write {
			t.Errorf("disk IO at %v = %+v, want read %g, write %g MiB/s", now, got, read, write)
		}
		now = now.Add(2 * time.Second)
	}

	check(map[string]disk.IOCountersStat{"sda": counter(100, 200)}, 0, 0)
	// A new disk contributes nothing until it has two samples.
	check(map[string]disk.IOCountersStat{"sda": counter(102, 204), "sdb": counter(8192, 4096)}, 1, 2)
	check(map[string]disk.IOCountersStat{"sda": counter(104, 208), "sdb": counter(8196, 4102)}, 3, 5)
	// Removing and reconnecting it must not distort sda's rates.
	check(map[string]disk.IOCountersStat{"sda": counter(106, 212)}, 1, 2)
	check(map[string]disk.IOCountersStat{"sda": counter(108, 216), "sdb": counter(9000, 8000)}, 1, 2)
	// A reset affects only that counter on that disk.
	check(map[string]disk.IOCountersStat{"sda": counter(110, 0), "sdb": counter(0, 8006)}, 1, 3)
	check(map[string]disk.IOCountersStat{"sda": counter(112, 4), "sdb": counter(6, 8008)}, 4, 3)
	check(map[string]disk.IOCountersStat{}, 0, 0)
	check(map[string]disk.IOCountersStat{"sdb": counter(10000, 9000)}, 0, 0)
}

func TestDiskIORatesUseMinimumInterval(t *testing.T) {
	start := time.Unix(100, 0)
	c := &Collector{}
	c.diskIORates(start, map[string]disk.IOCountersStat{"sda": {}})
	got := c.diskIORates(start.Add(2*time.Millisecond), map[string]disk.IOCountersStat{"sda": {ReadBytes: 1 << 20, WriteBytes: 2 << 20}})
	if got.ReadRate != 10 || got.WriteRate != 20 {
		t.Fatalf("disk IO over 2ms = %+v, want read 10 and write 20 MiB/s", got)
	}
}

// A one-shot run collects once: the baseline comes from startup, and the window
// ends after the CPU sample.
func TestCollectReportsDiskIOSinceStartup(t *testing.T) {
	origCPU, origIOCounters := collectCPUFunc, diskIOCountersFunc
	t.Cleanup(func() { collectCPUFunc, diskIOCountersFunc = origCPU, origIOCounters })
	const cpuSample = 500 * time.Millisecond
	collectCPUFunc = func() (CPUStatus, error) {
		time.Sleep(cpuSample)
		return CPUStatus{LogicalCPU: 2}, nil
	}
	var reads uint64
	diskIOCountersFunc = func() (map[string]disk.IOCountersStat, error) {
		stat := disk.IOCountersStat{ReadBytes: reads * (5 << 20), WriteBytes: reads * (10 << 20)}
		reads++
		return map[string]disk.IOCountersStat{"sda": stat}, nil
	}

	got, _ := NewCollector(ProcessWatchOptions{}).Collect() // Other metrics may be unavailable in a container.
	// 5 MiB read and 10 MiB written over at least the CPU sample.
	maxRead, maxWrite := 5/cpuSample.Seconds(), 10/cpuSample.Seconds()
	if got.DiskIO.ReadRate <= 0 || got.DiskIO.ReadRate > maxRead ||
		got.DiskIO.WriteRate <= 0 || got.DiskIO.WriteRate > maxWrite {
		t.Fatalf("one-shot disk IO = %+v, want read in (0, %g] and write in (0, %g] MiB/s", got.DiskIO, maxRead, maxWrite)
	}
}

func TestNewCollectorSurvivesDiskCounterPanic(t *testing.T) {
	origIOCounters := diskIOCountersFunc
	t.Cleanup(func() { diskIOCountersFunc = origIOCounters })
	diskIOCountersFunc = func() (map[string]disk.IOCountersStat, error) { panic("probe failed") }

	c := NewCollector(ProcessWatchOptions{})
	diskIOCountersFunc = func() (map[string]disk.IOCountersStat, error) {
		return map[string]disk.IOCountersStat{"sda": {ReadBytes: 1 << 30}}, nil
	}
	if got := c.collectDiskIO(time.Now()); got.ReadRate != 0 || got.WriteRate != 0 {
		t.Fatalf("first good sample = %+v, want zero rates", got)
	}
}

func TestCounterDeltaClampsCounterReset(t *testing.T) {
	if got := counterDelta(150, 100); got != 50 {
		t.Fatalf("counterDelta increasing = %d, want 50", got)
	}
	if got := counterDelta(10, 100); got != 0 {
		t.Fatalf("counterDelta reset = %d, want 0", got)
	}
}

func TestScanTrashSizeCountsAllocatedBytes(t *testing.T) {
	data := t.TempDir()
	t.Setenv("XDG_DATA_HOME", data)
	files := filepath.Join(data, "Trash", "files")
	for _, dir := range []string{"a", "b", "mnt"} {
		if err := os.MkdirAll(filepath.Join(files, dir), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	const unit = 1 << 20
	shared := filepath.Join(files, "a", "shared.bin")
	if err := os.WriteFile(shared, bytes.Repeat([]byte{0x5A}, unit), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(shared, filepath.Join(files, "b", "shared-link.bin")); err != nil {
		t.Fatal(err)
	}
	sparse := filepath.Join(files, "b", "sparse.img")
	if err := os.WriteFile(sparse, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(sparse, 64*unit); err != nil {
		t.Fatal(err)
	}
	mount := filepath.Join(files, "mnt")
	if err := os.WriteFile(filepath.Join(mount, "other-disk.bin"), bytes.Repeat([]byte{0x22}, unit), 0o600); err != nil {
		t.Fatal(err)
	}

	orig := trashFileDeviceFunc
	t.Cleanup(func() { trashFileDeviceFunc = orig })
	trashFileDeviceFunc = func(path string, info fs.FileInfo) (uint64, bool) {
		if path == mount {
			return ^uint64(0), true
		}
		return orig(path, info)
	}

	size, approx := scanTrashSize()
	if size != unit || approx {
		t.Fatalf("scanTrashSize() = %d, %v; want %d, false", size, approx, unit)
	}
}

func TestScanTrashSizeReportsIncompleteRead(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	data := t.TempDir()
	t.Setenv("XDG_DATA_HOME", data)
	trash := filepath.Join(data, "Trash", "files")
	hidden := filepath.Join(trash, "hidden")

	check := func(wantSize uint64, wantApprox bool) {
		t.Helper()
		size, approx := scanTrashSize()
		if size != wantSize || approx != wantApprox {
			t.Fatalf("trash size = (%d, %t), want (%d, %t)", size, approx, wantSize, wantApprox)
		}
	}
	check(0, false)
	if err := os.MkdirAll(hidden, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(trash, "visible"), []byte("12345678"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hidden, "file"), []byte("1234567"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(hidden, filepath.Join(trash, "alias")); err != nil {
		t.Fatal(err)
	}
	check(15, false)

	t.Cleanup(func() {
		if err := os.Chmod(trash, 0o700); err != nil {
			t.Error(err)
		}
		if err := os.Chmod(hidden, 0o700); err != nil {
			t.Error(err)
		}
	})
	if err := os.Chmod(hidden, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := os.ReadDir(hidden); !errors.Is(err, os.ErrPermission) {
		t.Skip("file system or user permits reading a mode-000 directory")
	}
	check(8, true)
	if err := os.Chmod(trash, 0); err != nil {
		t.Fatal(err)
	}
	check(0, true)
}

func resetTrashSizeCacheForTest(t *testing.T) {
	t.Helper()
	trashSizeCacheMu.Lock()
	origCachedAt := trashSizeCachedAt
	origCachedValue := trashSizeCachedValue
	origCachedApprox := trashSizeCachedApprox
	origCachedMod := trashSizeCachedModTime
	origCachedHasMod := trashSizeCachedHasMod
	origInFlight := trashSizeInFlight
	origTTL := trashSizeCacheTTL
	origBackoff := trashSizeApproxBackoff
	origNow := trashSizeNowFunc
	origStat := trashSizeStatModTimeFunc
	origScan := scanTrashSizeFunc

	trashSizeCachedAt = time.Time{}
	trashSizeCachedValue = 0
	trashSizeCachedApprox = false
	trashSizeCachedModTime = time.Time{}
	trashSizeCachedHasMod = false
	trashSizeInFlight = nil
	trashSizeCacheMu.Unlock()

	t.Cleanup(func() {
		trashSizeCacheMu.Lock()
		trashSizeCachedAt = origCachedAt
		trashSizeCachedValue = origCachedValue
		trashSizeCachedApprox = origCachedApprox
		trashSizeCachedModTime = origCachedMod
		trashSizeCachedHasMod = origCachedHasMod
		trashSizeInFlight = origInFlight
		trashSizeCacheTTL = origTTL
		trashSizeApproxBackoff = origBackoff
		trashSizeNowFunc = origNow
		trashSizeStatModTimeFunc = origStat
		scanTrashSizeFunc = origScan
		trashSizeCacheMu.Unlock()
	})
}

func TestCollectTrashSizeBacksOffAfterApproxWhenUnchanged(t *testing.T) {
	resetTrashSizeCacheForTest(t)

	now := time.Date(2026, 12, 14, 10, 0, 0, 0, time.UTC)
	trashMod := now.Add(-time.Minute)
	var scans int

	trashSizeNowFunc = func() time.Time { return now }
	trashSizeStatModTimeFunc = func() (time.Time, bool) { return trashMod, true }
	scanTrashSizeFunc = func() (uint64, bool) {
		scans++
		return 1024, true
	}

	gotSize, gotApprox := collectTrashSize()
	if gotSize != 1024 || !gotApprox || scans != 1 {
		t.Fatalf("first call = (%d, %t), scans=%d; want (1024, true), scans=1", gotSize, gotApprox, scans)
	}

	// Past normal 5s TTL, still within 30s approx backoff with unchanged mtime.
	now = now.Add(15 * time.Second)
	gotSize, gotApprox = collectTrashSize()
	if gotSize != 1024 || !gotApprox || scans != 1 {
		t.Fatalf("within backoff = (%d, %t), scans=%d; want cached (1024, true), scans=1", gotSize, gotApprox, scans)
	}

	// Once backoff expires, rescan runs again.
	now = now.Add(20 * time.Second)
	gotSize, gotApprox = collectTrashSize()
	if gotSize != 1024 || !gotApprox || scans != 2 {
		t.Fatalf("after backoff = (%d, %t), scans=%d; want (1024, true), scans=2", gotSize, gotApprox, scans)
	}
}

func TestCollectTrashSizeRescansAfterApproxWhenTrashModTimeChanges(t *testing.T) {
	resetTrashSizeCacheForTest(t)

	now := time.Date(2026, 12, 14, 10, 0, 0, 0, time.UTC)
	trashMod := now.Add(-time.Minute)
	var scans int

	trashSizeNowFunc = func() time.Time { return now }
	trashSizeStatModTimeFunc = func() (time.Time, bool) { return trashMod, true }
	scanTrashSizeFunc = func() (uint64, bool) {
		scans++
		if scans == 1 {
			return 2048, true
		}
		return 0, false
	}

	gotSize, gotApprox := collectTrashSize()
	if gotSize != 2048 || !gotApprox || scans != 1 {
		t.Fatalf("first call = (%d, %t), scans=%d; want (2048, true), scans=1", gotSize, gotApprox, scans)
	}

	// Even within backoff, an mtime change invalidates and triggers a rescan.
	now = now.Add(10 * time.Second)
	trashMod = trashMod.Add(time.Second)
	gotSize, gotApprox = collectTrashSize()
	if gotSize != 0 || gotApprox || scans != 2 {
		t.Fatalf("after mtime change = (%d, %t), scans=%d; want (0, false), scans=2", gotSize, gotApprox, scans)
	}
}

func TestCollectTrashSizeKeepsNormalTTLAfterExactScan(t *testing.T) {
	resetTrashSizeCacheForTest(t)

	now := time.Date(2026, 12, 14, 10, 0, 0, 0, time.UTC)
	trashMod := now.Add(-time.Minute)
	var scans int

	trashSizeNowFunc = func() time.Time { return now }
	trashSizeStatModTimeFunc = func() (time.Time, bool) { return trashMod, true }
	scanTrashSizeFunc = func() (uint64, bool) {
		scans++
		return uint64(scans * 100), false
	}

	gotSize, gotApprox := collectTrashSize()
	if gotSize != 100 || gotApprox || scans != 1 {
		t.Fatalf("first call = (%d, %t), scans=%d; want (100, false), scans=1", gotSize, gotApprox, scans)
	}

	now = now.Add(4 * time.Second)
	gotSize, gotApprox = collectTrashSize()
	if gotSize != 100 || gotApprox || scans != 1 {
		t.Fatalf("within TTL = (%d, %t), scans=%d; want (100, false), scans=1", gotSize, gotApprox, scans)
	}

	// Exact scans never enter approx backoff even when mtime is unchanged.
	now = now.Add(2 * time.Second)
	gotSize, gotApprox = collectTrashSize()
	if gotSize != 200 || gotApprox || scans != 2 {
		t.Fatalf("past TTL = (%d, %t), scans=%d; want (200, false), scans=2", gotSize, gotApprox, scans)
	}
}

func TestCollectTrashSizeDeduplicatesConcurrentScans(t *testing.T) {
	resetTrashSizeCacheForTest(t)

	now := time.Date(2026, 12, 14, 10, 0, 0, 0, time.UTC)
	trashMod := now.Add(-time.Minute)
	started := make(chan struct{})
	release := make(chan struct{})
	var scans atomic.Int32

	trashSizeNowFunc = func() time.Time { return now }
	trashSizeStatModTimeFunc = func() (time.Time, bool) { return trashMod, true }
	scanTrashSizeFunc = func() (uint64, bool) {
		if scans.Add(1) == 1 {
			close(started)
			<-release
		}
		return 4096, true
	}

	const workers = 4
	results := make([]struct {
		size   uint64
		approx bool
	}, workers)
	var wg sync.WaitGroup
	wg.Go(func() {
		results[0].size, results[0].approx = collectTrashSize()
	})
	<-started
	for i := 1; i < workers; i++ {
		idx := i
		wg.Go(func() {
			results[idx].size, results[idx].approx = collectTrashSize()
		})
	}
	time.Sleep(10 * time.Millisecond)
	close(release)
	wg.Wait()

	if got := scans.Load(); got != 1 {
		t.Fatalf("concurrent collectTrashSize calls triggered %d scans, want 1", got)
	}
	for i, res := range results {
		if res.size != 4096 || !res.approx {
			t.Fatalf("worker %d got (%d, %t), want (4096, true)", i, res.size, res.approx)
		}
	}
}

func TestCollectTrashSizeSkipsBackoffWhenTrashChangesDuringScan(t *testing.T) {
	resetTrashSizeCacheForTest(t)

	now := time.Date(2026, 12, 14, 10, 0, 0, 0, time.UTC)
	trashMod := now.Add(-time.Minute)
	var scans int

	trashSizeNowFunc = func() time.Time { return now }
	trashSizeStatModTimeFunc = func() (time.Time, bool) { return trashMod, true }
	scanTrashSizeFunc = func() (uint64, bool) {
		scans++
		if scans == 1 {
			trashMod = now.Add(time.Second)
			return 512, true
		}
		return 768, false
	}

	gotSize, gotApprox := collectTrashSize()
	if gotSize != 512 || !gotApprox || scans != 1 {
		t.Fatalf("first call = (%d, %t), scans=%d; want (512, true), scans=1", gotSize, gotApprox, scans)
	}

	// Because mtime shifted mid-scan, we do not pin it for 30s backoff.
	now = now.Add(6 * time.Second)
	gotSize, gotApprox = collectTrashSize()
	if gotSize != 768 || gotApprox || scans != 2 {
		t.Fatalf("after mid-scan mutation = (%d, %t), scans=%d; want (768, false), scans=2", gotSize, gotApprox, scans)
	}
}
