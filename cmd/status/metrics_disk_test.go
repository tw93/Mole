package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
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
		{
			name: "keep local apfs root volume",
			part: disk.PartitionStat{
				Device:     "/dev/disk3s1s1",
				Mountpoint: "/",
				Fstype:     "apfs",
			},
			want: false,
		},
		{
			name: "skip macfuse mirror mount",
			part: disk.PartitionStat{
				Device:     "kaku-local:/",
				Mountpoint: "/Users/tw93/Library/Caches/dev.kaku/sshfs/kaku-local",
				Fstype:     "macfuse",
			},
			want: true,
		},
		{
			name: "skip smb share",
			part: disk.PartitionStat{
				Device:     "//server/share",
				Mountpoint: "/Volumes/share",
				Fstype:     "smbfs",
			},
			want: true,
		},
		{
			name: "skip system volume",
			part: disk.PartitionStat{
				Device:     "/dev/disk3s5",
				Mountpoint: "/System/Volumes/Data",
				Fstype:     "apfs",
			},
			want: true,
		},
		{
			name: "skip hidden simulator runtime image",
			part: disk.PartitionStat{
				Device:     "/dev/disk9s1",
				Mountpoint: "/Library/Developer/CoreSimulator/Volumes/iOS_23F77",
				Fstype:     "apfs",
				Opts:       []string{"ro", "nosuid", "nobrowse", "journaled", "noatime", "nodev"},
			},
			want: true,
		},
		{
			name: "keep browsable external disk",
			part: disk.PartitionStat{
				Device:     "/dev/disk4s1",
				Mountpoint: "/Volumes/Backup",
				Fstype:     "apfs",
				Opts:       []string{"rw", "journaled"},
			},
			want: false,
		},
		{
			name: "keep writable nobrowse disk such as a Time Machine backup",
			part: disk.PartitionStat{
				Device:     "/dev/disk5s2",
				Mountpoint: "/Volumes/Backups of Mac",
				Fstype:     "apfs",
				Opts:       []string{"rw", "nodev", "nosuid", "journaled", "nobrowse"},
			},
			want: false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := shouldSkipDiskPartition(tt.part); got != tt.want {
				t.Fatalf("shouldSkipDiskPartition(%+v) = %v, want %v", tt.part, got, tt.want)
			}
		})
	}
}

func TestExtractPlistUint(t *testing.T) {
	t.Run("prefers first matching key", func(t *testing.T) {
		raw := `<plist><dict>
<key>TotalSize</key><integer>1099511627776</integer>
<key>DiskSize</key><integer>2199023255552</integer>
</dict></plist>`

		got, err := extractPlistUint(raw, "TotalSize", "DiskSize")
		if err != nil {
			t.Fatalf("extractPlistUint() error = %v", err)
		}
		if got != 1099511627776 {
			t.Fatalf("extractPlistUint() = %d, want %d", got, uint64(1099511627776))
		}
	})

	t.Run("falls back to later keys", func(t *testing.T) {
		raw := `<plist><dict><key>DiskSize</key><integer>1099511627776</integer></dict></plist>`

		got, err := extractPlistUint(raw, "TotalSize", "DiskSize", "Size")
		if err != nil {
			t.Fatalf("extractPlistUint() error = %v", err)
		}
		if got != 1099511627776 {
			t.Fatalf("extractPlistUint() = %d, want %d", got, uint64(1099511627776))
		}
	})

	t.Run("returns error for malformed integer", func(t *testing.T) {
		raw := `<plist><dict><key>TotalSize</key><integer>oops</integer></dict></plist>`

		if _, err := extractPlistUint(raw, "TotalSize"); err == nil {
			t.Fatalf("extractPlistUint() expected parse error")
		}
	})
}

func TestParseDiskMetadataSMARTStatuses(t *testing.T) {
	tests := []struct {
		name string
		raw  string
		want string
	}{
		{name: "verified", raw: "Verified", want: smartStatusVerified},
		{name: "failing", raw: "Failing", want: smartStatusFailing},
		{name: "unsupported", raw: "Not Supported", want: smartStatusUnsupported},
		{name: "unknown value", raw: "Unavailable", want: smartStatusUnknown},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			metadata, err := parseDiskMetadata("Internal: Yes\nSMART Status: " + tt.raw + "\n")
			if err != nil {
				t.Fatalf("parseDiskMetadata() error = %v", err)
			}
			if metadata.SmartStatus != tt.want {
				t.Fatalf("parseDiskMetadata() smart status = %q, want %q", metadata.SmartStatus, tt.want)
			}
			if metadata.External {
				t.Fatal("parseDiskMetadata() internal disk marked external")
			}
		})
	}
}

func TestParseDiskMetadataUsesDeviceLocationAndUnknownForMissingSMART(t *testing.T) {
	metadata, err := parseDiskMetadata("Device Location: External\n")
	if err != nil {
		t.Fatalf("parseDiskMetadata() error = %v", err)
	}
	if !metadata.External {
		t.Fatal("parseDiskMetadata() external location was not detected")
	}
	if metadata.SmartStatus != smartStatusUnknown {
		t.Fatalf("parseDiskMetadata() missing SMART = %q, want unknown", metadata.SmartStatus)
	}
}

func TestAnnotateDiskMetadataCachesDiskutilResult(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("diskutil metadata is macOS-only")
	}

	origRunCmd := runCmd
	origCommandExists := commandExists
	origCache := diskMetadataCache
	origCacheAt := lastDiskCacheAt
	t.Cleanup(func() {
		runCmd = origRunCmd
		commandExists = origCommandExists
		diskMetadataCache = origCache
		lastDiskCacheAt = origCacheAt
	})

	diskMetadataCache = make(map[string]diskMetadata)
	lastDiskCacheAt = time.Time{}
	commandExists = func(name string) bool { return name == "diskutil" }
	calls := 0
	runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
		calls++
		return "Internal: No\nSMART Status: Verified\n", nil
	}

	first := []DiskStatus{{Device: "/dev/disk9s2", Mount: "/Volumes/Fast", SmartStatus: smartStatusUnknown}}
	second := []DiskStatus{{Device: "/dev/disk9s3", Mount: "/Volumes/Fast", SmartStatus: smartStatusUnknown}}
	annotateDiskMetadata(first)
	annotateDiskMetadata(second)

	if calls != 1 {
		t.Fatalf("diskutil calls = %d, want 1 cache miss", calls)
	}
	for _, disks := range [][]DiskStatus{first, second} {
		if !disks[0].External || disks[0].SmartStatus != smartStatusVerified {
			t.Fatalf("cached disk metadata = %#v", disks[0])
		}
	}
}

func TestAnnotateDiskMetadataKeepsUnknownWhenDiskutilFails(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("diskutil metadata is macOS-only")
	}

	origRunCmd := runCmd
	origCommandExists := commandExists
	origCache := diskMetadataCache
	origCacheAt := lastDiskCacheAt
	t.Cleanup(func() {
		runCmd = origRunCmd
		commandExists = origCommandExists
		diskMetadataCache = origCache
		lastDiskCacheAt = origCacheAt
	})

	diskMetadataCache = make(map[string]diskMetadata)
	lastDiskCacheAt = time.Time{}
	commandExists = func(name string) bool { return name == "diskutil" }
	runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
		return "", errors.New("diskutil failed")
	}

	disks := []DiskStatus{{Device: "/dev/disk8s1", Mount: "/Volumes/Backup", SmartStatus: smartStatusUnknown}}
	annotateDiskMetadata(disks)
	if !disks[0].External {
		t.Fatal("failed diskutil query should keep the mount-based external fallback")
	}
	if disks[0].SmartStatus != smartStatusUnknown {
		t.Fatalf("failed diskutil query smart status = %q, want unknown", disks[0].SmartStatus)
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

func TestCollectDisksFastSkipsSlowCorrections(t *testing.T) {
	origPartitions := diskPartitionsFunc
	origUsage := diskUsageFunc
	origRunCmd := runCmd
	origCommandExists := commandExists
	t.Cleanup(func() {
		diskPartitionsFunc = origPartitions
		diskUsageFunc = origUsage
		runCmd = origRunCmd
		commandExists = origCommandExists
	})

	const rawTotal = uint64(2 * 1024 * 1024 * 1024)
	const rawUsed = uint64(1024 * 1024 * 1024)
	diskPartitionsFunc = func(all bool) ([]disk.PartitionStat, error) {
		if all {
			t.Fatalf("collectDisksFast() should request physical partitions only")
		}
		return []disk.PartitionStat{
			{Device: "/dev/disk3s1s1", Mountpoint: "/", Fstype: "apfs"},
		}, nil
	}
	diskUsageFunc = func(path string) (*disk.UsageStat, error) {
		if path != "/" {
			t.Fatalf("unexpected disk usage path %q", path)
		}
		return &disk.UsageStat{
			Path:        path,
			Fstype:      "apfs",
			Total:       rawTotal,
			Free:        rawTotal - rawUsed,
			Used:        rawUsed,
			UsedPercent: 50,
		}, nil
	}
	commandExists = func(name string) bool {
		t.Fatalf("collectDisksFast() should not check external command %q", name)
		return false
	}
	runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
		t.Fatalf("collectDisksFast() should not run external command %q", name)
		return "", errors.New("unexpected command")
	}

	got, err := collectDisksFast()
	if err != nil {
		t.Fatalf("collectDisksFast() error = %v", err)
	}
	if len(got) != 1 {
		t.Fatalf("collectDisksFast() returned %d disks, want 1: %#v", len(got), got)
	}
	if got[0].Total != rawTotal || got[0].Used != rawUsed || got[0].UsedPercent != 50 {
		t.Fatalf("collectDisksFast() should keep raw usage, got %#v", got[0])
	}
	if got[0].SmartStatus != smartStatusUnknown {
		t.Fatalf("collectDisksFast() smart status = %q, want unknown", got[0].SmartStatus)
	}
}

// APFS volumes (including snapshot devices such as disk8s1s1) in one
// container share a diskN base. Independent containers have distinct bases,
// even when their filesystem types and capacities match.
func TestCollectDisksDeduplicatesByDevice(t *testing.T) {
	origPartitions, origUsage := diskPartitionsFunc, diskUsageFunc
	origRunCmd, origCommandExists := runCmd, commandExists
	origCache, origCacheAt := diskMetadataCache, lastDiskCacheAt
	t.Cleanup(func() {
		diskPartitionsFunc, diskUsageFunc = origPartitions, origUsage
		runCmd, commandExists = origRunCmd, origCommandExists
		diskMetadataCache, lastDiskCacheAt = origCache, origCacheAt
	})

	type volume struct {
		device, mount, fstype string
		gib                   uint64
	}
	tests := []struct {
		name    string
		volumes []volume
		want    []string
	}{
		{
			name: "independent equal capacity APFS containers",
			volumes: []volume{
				{"/dev/disk8s1", "/Volumes/One", "apfs", 100},
				{"/dev/disk9s1", "/Volumes/Two", "apfs", 100},
			},
			want: []string{"/dev/disk8s1", "/dev/disk9s1"},
		},
		{
			name: "independent equal capacity exFAT disks",
			volumes: []volume{
				{"/dev/disk8s1", "/Volumes/One", "exfat", 100},
				{"/dev/disk9s1", "/Volumes/Two", "exfat", 100},
			},
			want: []string{"/dev/disk8s1", "/dev/disk9s1"},
		},
		{
			name: "independent different capacity disks",
			volumes: []volume{
				{"/dev/disk8s1", "/Volumes/One", "apfs", 101},
				{"/dev/disk9s1", "/Volumes/Two", "apfs", 100},
			},
			want: []string{"/dev/disk8s1", "/dev/disk9s1"},
		},
		{
			name: "shared APFS container with equal volume totals",
			volumes: []volume{
				{"/dev/disk8s1s1", "/", "apfs", 100},
				{"/dev/disk8s2", "/Volumes/Shared", "apfs", 100},
			},
			want: []string{"/dev/disk8s1s1"},
		},
		{
			name: "shared APFS container with snapshot and different volume totals",
			volumes: []volume{
				{"/dev/disk8s1s1", "/", "apfs", 100},
				{"/dev/disk8s2", "/Volumes/Shared", "apfs", 101},
				{"/dev/disk9s1", "/Volumes/Independent", "apfs", 100},
			},
			want: []string{"/dev/disk8s1s1", "/dev/disk9s1"},
		},
		{
			name: "internal first then largest external with three disk cap",
			volumes: []volume{
				{"/dev/disk8s1", "/Volumes/Small", "apfs", 100},
				{"/dev/disk9s1", "/Volumes/Large", "apfs", 300},
				{"/dev/disk3s1s1", "/", "apfs", 100},
				{"/dev/disk10s1", "/Volumes/Medium", "apfs", 200},
			},
			want: []string{"/dev/disk3s1s1", "/dev/disk9s1", "/dev/disk10s1"},
		},
	}
	for _, mode := range []string{"fast", "diskutil unavailable", "diskutil failed", "diskutil available"} {
		for _, tt := range tests {
			t.Run(mode+"/"+tt.name, func(t *testing.T) {
				if mode != "fast" && mode != "diskutil unavailable" && runtime.GOOS != "darwin" {
					t.Skip("diskutil corrections are macOS-only")
				}
				diskMetadataCache = make(map[string]diskMetadata)
				var parts []disk.PartitionStat
				for _, v := range tt.volumes {
					parts = append(parts, disk.PartitionStat{Device: v.device, Mountpoint: v.mount, Fstype: v.fstype})
				}
				diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) { return parts, nil }
				diskUsageFunc = func(path string) (*disk.UsageStat, error) {
					for _, v := range tt.volumes {
						if v.mount == path {
							total := v.gib << 30
							return &disk.UsageStat{Total: total, Used: total / 2, Free: total / 2, UsedPercent: 50}, nil
						}
					}
					t.Fatalf("unexpected usage path %q", path)
					return nil, errors.New("unexpected usage path")
				}
				commandExists = func(name string) bool {
					if mode == "fast" {
						t.Fatalf("fast collection checked external command %q", name)
					}
					return name == "diskutil" && mode != "diskutil unavailable"
				}
				runCmd = func(_ context.Context, name string, args ...string) (string, error) {
					if mode == "fast" || mode == "diskutil unavailable" || name != "diskutil" {
						t.Fatalf("unexpected command %q %q", name, args)
					}
					if mode == "diskutil failed" {
						return "", errors.New("diskutil failed")
					}
					if len(args) == 3 && args[1] == "-plist" {
						usage, _ := diskUsageFunc(args[2])
						return fmt.Sprintf("<plist><dict><key>TotalSize</key><integer>%d</integer></dict></plist>", usage.Total), nil
					}
					if args[1] == "disk3" {
						return "Internal: Yes", nil
					}
					return "Internal: No", nil
				}
				want := tt.want
				if mode == "diskutil unavailable" && len(tt.volumes) > 3 {
					// Without metadata all entries retain their existing External=false
					// default, so only capacity determines their order.
					want = []string{"/dev/disk9s1", "/dev/disk10s1", "/dev/disk8s1"}
				}
				got, err := collectDisksWithCorrections(mode != "fast", nil)
				if err != nil {
					t.Fatal(err)
				}
				if len(got) != len(want) {
					t.Fatalf("got %d disks, want %d: %#v", len(got), len(want), got)
				}
				for i, device := range want {
					if got[i].Device != device {
						t.Errorf("disk %d = %q, want %q", i, got[i].Device, device)
					}
				}
			})
		}
	}
}

func TestCorrectDiskTotalBytes(t *testing.T) {
	origRunCmd := runCmd
	origCommandExists := commandExists
	t.Cleanup(func() {
		runCmd = origRunCmd
		commandExists = origCommandExists
	})

	commandExists = func(name string) bool {
		return name == "diskutil"
	}

	t.Run("uses diskutil total when meaningfully different", func(t *testing.T) {
		runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
			if name != "diskutil" {
				return "", errors.New("unexpected command")
			}
			return `<plist><dict><key>TotalSize</key><integer>1099511627776</integer></dict></plist>`, nil
		}

		got := correctDiskTotalBytes("/Volumes/Backup", 2199023255552)
		if got != 1099511627776 {
			t.Fatalf("correctDiskTotalBytes() = %d, want %d", got, uint64(1099511627776))
		}
	})

	t.Run("keeps raw total for small differences", func(t *testing.T) {
		runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
			return `<plist><dict><key>TotalSize</key><integer>1000500000000</integer></dict></plist>`, nil
		}

		const rawTotal = 1000000000000
		got := correctDiskTotalBytes("/Volumes/FastSSD", rawTotal)
		if got != rawTotal {
			t.Fatalf("correctDiskTotalBytes() = %d, want %d", got, uint64(rawTotal))
		}
	})

	t.Run("keeps raw total when diskutil fails", func(t *testing.T) {
		runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
			return "", errors.New("diskutil failed")
		}

		const rawTotal = 1099511627776
		got := correctDiskTotalBytes("/Volumes/FastSSD", rawTotal)
		if got != rawTotal {
			t.Fatalf("correctDiskTotalBytes() = %d, want %d", got, uint64(rawTotal))
		}
	})
}

// A collector reads a volume's diskutil total once and reuses the corrected
// total until the statfs total says the volume changed. A failed read is not
// remembered.
func TestCollectorDiskTotalsSpareDiskutilUntilTheVolumeChanges(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("diskutil corrections are macOS-only")
	}
	origPartitions := diskPartitionsFunc
	origUsage := diskUsageFunc
	origRunCmd := runCmd
	origCommandExists := commandExists
	t.Cleanup(func() {
		diskPartitionsFunc = origPartitions
		diskUsageFunc = origUsage
		runCmd = origRunCmd
		commandExists = origCommandExists
		delete(diskMetadataCache, "disk87")
	})

	const mountpoint = "/Volumes/CachedTotal"
	const plistTotal = uint64(1) << 40 // 1 TiB
	rawTotal := uint64(2) << 40        // 2 TiB, doubled statfs
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		// Not APFS, so the container-free fallback never needs the probe.
		return []disk.PartitionStat{{Device: "/dev/disk87s1", Mountpoint: mountpoint, Fstype: "hfs"}}, nil
	}
	diskUsageFunc = func(path string) (*disk.UsageStat, error) {
		return &disk.UsageStat{Path: path, Fstype: "hfs", Total: rawTotal, Free: rawTotal / 2, Used: rawTotal / 2}, nil
	}
	commandExists = func(name string) bool { return name == "diskutil" }
	var probes int
	fail := true
	runCmd = func(_ context.Context, name string, args ...string) (string, error) {
		if name != "diskutil" {
			t.Fatalf("unexpected command %q", name)
		}
		probes++
		if fail {
			return "", errors.New("diskutil failed")
		}
		return `<plist><dict>
<key>TotalSize</key><integer>1099511627776</integer>
<key>Internal</key><false/>
<key>SMARTStatus</key><string>Verified</string>
</dict></plist>`, nil
	}

	var totals diskTotalCache
	pass := func(wantProbes int, wantTotal uint64) {
		t.Helper()
		got, err := collectDisksWith(&totals)
		if err != nil {
			t.Fatalf("collectDisksWith() error = %v", err)
		}
		if probes != wantProbes || len(got) != 1 || got[0].Total != wantTotal {
			t.Fatalf("after %d diskutil reads, disks = %#v; want %d reads and total %d", probes, got, wantProbes, wantTotal)
		}
	}

	// The text fallback for metadata runs too when the plist read fails.
	pass(2, rawTotal)
	fail = false
	pass(3, plistTotal) // the failure was not remembered
	pass(3, plistTotal)
	pass(3, plistTotal)
	rawTotal = uint64(3) << 40 // resized: read again
	pass(4, plistTotal)
	pass(4, plistTotal)
}

func TestCollectDisksReadsDiskutilPlistOncePerVolume(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("diskutil corrections are macOS-only")
	}
	origPartitions := diskPartitionsFunc
	origUsage := diskUsageFunc
	origRunCmd := runCmd
	origCommandExists := commandExists
	t.Cleanup(func() {
		diskPartitionsFunc = origPartitions
		diskUsageFunc = origUsage
		runCmd = origRunCmd
		commandExists = origCommandExists
	})

	const plistTotal = uint64(1) << 40               // 1 TiB
	const containerFree = uint64(600) << 30          // 600 GiB
	const rawTotal = uint64(2) << 40                 // 2 TiB, doubled statfs
	const rawFree = uint64(700) << 30                // 700 GiB
	const rawUsed = rawTotal - rawFree               // ~1.3 TiB
	const correctedUsed = plistTotal - containerFree // 424 GiB
	const fallbackUsed = 324 << 30
	const fallbackPercent = 31.640625
	const mountpoint = "/Volumes/Correction"

	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{
			{Device: "/dev/disk9s1", Mountpoint: mountpoint, Fstype: "apfs"},
		}, nil
	}
	diskUsageFunc = func(path string) (*disk.UsageStat, error) {
		if path != mountpoint {
			t.Fatalf("unexpected disk usage path %q", path)
		}
		return &disk.UsageStat{Path: path, Fstype: "apfs", Total: rawTotal, Used: rawUsed, Free: rawFree}, nil
	}
	commandExists = func(name string) bool { return name == "diskutil" }
	plistCalls := 0
	runCmd = func(_ context.Context, name string, args ...string) (string, error) {
		if name != "diskutil" {
			t.Fatalf("unexpected command %q", name)
		}
		for _, arg := range args {
			if arg == "-plist" {
				plistCalls++
				if plistCalls == 2 {
					return "", context.DeadlineExceeded
				}
			}
		}
		return `<plist><dict>
<key>TotalSize</key><integer>1099511627776</integer>
<key>APFSContainerFree</key><integer>644245094400</integer>
</dict></plist>`, nil
	}

	var totals diskTotalCache
	got, err := collectDisksWith(&totals)
	if err != nil {
		t.Fatalf("collectDisksWith() error = %v", err)
	}
	if plistCalls != 1 {
		t.Fatalf("collectDisksWith() ran %d `diskutil info -plist` probes for one volume, want 1", plistCalls)
	}
	if len(got) != 1 {
		t.Fatalf("collectDisksWith() returned %d disks, want 1: %#v", len(got), got)
	}
	if got[0].Total != plistTotal {
		t.Fatalf("Total = %d, want corrected %d", got[0].Total, plistTotal)
	}
	if got[0].Used != correctedUsed || got[0].Purgeable != 0 {
		t.Fatalf("Used/Purgeable = %d/%d, want %d/0", got[0].Used, got[0].Purgeable, correctedUsed)
	}

	// The total stays cached even if this pass cannot read container free
	// space. Use the 700 GiB that statfs still reports free on the 1 TiB disk.
	got, err = collectDisksWith(&totals)
	if err != nil || len(got) != 1 || plistCalls != 2 {
		t.Fatalf("second pass: disks = %#v, error = %v, plist calls = %d", got, err, plistCalls)
	}
	if d := got[0]; d.Total != plistTotal || d.Used != fallbackUsed || d.UsedPercent != fallbackPercent || d.Purgeable != 0 {
		t.Fatalf("after diskutil timeout: got %#v, want 324 GiB used of 1 TiB (31.640625%%), no purgeable space", d)
	}

	got, err = collectDisksWith(&totals)
	if err != nil || len(got) != 1 || plistCalls != 3 || got[0].Used != correctedUsed {
		t.Fatalf("after diskutil recovery: disks = %#v, error = %v, plist calls = %d", got, err, plistCalls)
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

	check(map[string]disk.IOCountersStat{"disk0": counter(100, 200)}, 0, 0)
	// A new disk contributes nothing until it has two samples.
	check(map[string]disk.IOCountersStat{"disk0": counter(102, 204), "disk1": counter(8192, 4096)}, 1, 2)
	check(map[string]disk.IOCountersStat{"disk0": counter(104, 208), "disk1": counter(8196, 4102)}, 3, 5)
	// Removing and reconnecting it must not distort disk0's rates.
	check(map[string]disk.IOCountersStat{"disk0": counter(106, 212)}, 1, 2)
	check(map[string]disk.IOCountersStat{"disk0": counter(108, 216), "disk1": counter(9000, 8000)}, 1, 2)
	// A reset affects only that counter on that disk.
	check(map[string]disk.IOCountersStat{"disk0": counter(110, 0), "disk1": counter(0, 8006)}, 1, 3)
	check(map[string]disk.IOCountersStat{"disk0": counter(112, 4), "disk1": counter(6, 8008)}, 4, 3)
	check(map[string]disk.IOCountersStat{}, 0, 0)
	check(map[string]disk.IOCountersStat{"disk1": counter(10000, 9000)}, 0, 0)
}

func TestCounterDeltaClampsCounterReset(t *testing.T) {
	if got := counterDelta(150, 100); got != 50 {
		t.Fatalf("counterDelta increasing = %d, want 50", got)
	}
	if got := counterDelta(10, 100); got != 0 {
		t.Fatalf("counterDelta reset = %d, want 0", got)
	}
}

func TestAPFSUsageWithCorrectedTotal(t *testing.T) {
	origRun, origExists := runCmd, commandExists
	t.Cleanup(func() { runCmd, commandExists = origRun, origExists })
	commandExists = func(name string) bool { return name == "diskutil" }

	// All sizes are in GiB. The reported total is 1024 GiB.
	const missing = -1
	for _, tc := range []struct {
		name             string
		rawUsed, rawFree uint64
		containerFree    int64
		wantUsed         uint64
	}{
		{"used fits but comes from a larger total", 836, 700, missing, 324},
		{"all space free", 1024, 1024, missing, 0},
		{"statfs free exceeds capacity", 1023, 1025, missing, 0},
		{"container free equals capacity", 1348, 700, 1024, 0},
		{"container free exceeds capacity", 1348, 700, 1025, 324},
		{"container agrees with used", 836, 700, 188, 836},
		{"container within one GiB", 836, 700, 189, 836},
		{"full container with impossible used", 1025, 1023, 0, 1024},
	} {
		t.Run(tc.name, func(t *testing.T) {
			runCmd = func(context.Context, string, ...string) (string, error) {
				if tc.containerFree == missing {
					return "<dict/>", nil
				}
				return fmt.Sprintf("<dict><key>APFSContainerFree</key><integer>%d</integer></dict>", tc.containerFree<<30), nil
			}
			used, pct, purgeable := correctAPFSDiskUsage("/Volumes/Data", 1<<40, tc.rawUsed<<30, tc.rawFree<<30)
			if used != tc.wantUsed<<30 || pct != float64(tc.wantUsed)*100/1024 || purgeable != 0 {
				t.Errorf("got %d bytes, %g%%, %d purgeable, want %d GiB used of 1 TiB and no purgeable space", used, pct, purgeable, tc.wantUsed)
			}
		})
	}
}

func TestAPFSContainerUsageCorrectionThreshold(t *testing.T) {
	origRun, origExists := runCmd, commandExists
	t.Cleanup(func() { runCmd, commandExists = origRun, origExists })
	commandExists = func(name string) bool { return name == "diskutil" }

	const gib = 1 << 30
	const total, rawUsed = 8 * gib, 5 * gib
	for _, tc := range []struct {
		name          string
		containerFree uint64
		wantUsed      uint64
		wantPercent   float64
	}{
		{"exactly one GiB lower", 4 * gib, rawUsed, 62.5},
		{"one byte past threshold", 4*gib + 1, 4*gib - 1, 50 - 100.0/total},
		{"two GiB higher", gib, rawUsed, 62.5},
	} {
		t.Run(tc.name, func(t *testing.T) {
			runCmd = func(context.Context, string, ...string) (string, error) {
				return fmt.Sprintf("<dict><key>APFSContainerFree</key><integer>%d</integer></dict>", tc.containerFree), nil
			}
			used, percent, purgeable := correctAPFSDiskUsage("/Volumes/Data", total, rawUsed, total-rawUsed)
			if used != tc.wantUsed || percent != tc.wantPercent || purgeable != 0 {
				t.Errorf("got %d bytes, %g%%, %d purgeable; want %d bytes, %g%%, 0 purgeable",
					used, percent, purgeable, tc.wantUsed, tc.wantPercent)
			}
		})
	}
}

func TestCorrectAPFSDiskUsageReportsFinderPurgeable(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("APFS Finder corrections are macOS-only")
	}
	// scripts/test.sh exports MOLE_TEST_NO_AUTH=1, which skips the Finder tier.
	t.Setenv("MOLE_TEST_MODE", "")
	t.Setenv("MOLE_TEST_NO_AUTH", "")

	origRunCmd := runCmd
	origCommandExists := commandExists
	origCachedAt := finderDiskCachedAt
	origFree := finderDiskFree
	origTotal := finderDiskTotal
	t.Cleanup(func() {
		runCmd = origRunCmd
		commandExists = origCommandExists
		finderDiskCachedAt = origCachedAt
		finderDiskFree = origFree
		finderDiskTotal = origTotal
	})
	finderDiskCachedAt = time.Time{}

	commandExists = func(name string) bool { return name == "/usr/bin/osascript" }
	// Finder: 663.7 GB free of 1.8897 TB, i.e. statfs free (522.7 GB) plus
	// 141 GB purgeable, matching the #1357 scenario.
	runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
		if name != "/usr/bin/osascript" {
			t.Errorf("startup disk query ran %q, want the absolute system path", name)
		}
		if script := strings.Join(args, " "); strings.Contains(script, "tell application") {
			t.Errorf("startup disk query sends an Apple event, which needs a permission: %s", script)
		}
		return "663700000000, 1889700000000", nil
	}

	total := uint64(1889700000000)
	rawFree := uint64(522700000000)
	rawUsed := total - rawFree
	used, usedPercent, purgeable := correctAPFSDiskUsage("/", total, rawUsed, rawFree)

	if want := total - uint64(663700000000); used != want {
		t.Fatalf("used = %d, want %d", used, want)
	}
	if usedPercent < 64.87 || usedPercent > 64.89 {
		t.Fatalf("usedPercent = %f, want ~64.88", usedPercent)
	}
	if purgeable != uint64(141000000000) {
		t.Fatalf("purgeable = %d, want %d", purgeable, uint64(141000000000))
	}
}

// Runs the real script: it sends no Apple event, so it raises no prompt.
func TestStartupDiskCapacityScriptReadsTheVolume(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("the startup disk script is macOS-only")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	out, err := runCmd(ctx, osascriptBinary, "-l", "JavaScript", "-e", startupDiskCapacityScript)
	if err != nil {
		t.Fatal(err)
	}
	var free, total uint64
	if _, err := fmt.Sscanf(out, "%d, %d", &free, &total); err != nil {
		t.Fatalf("script printed %q: %v", out, err)
	}
	usage, err := disk.Usage("/")
	if err != nil {
		t.Fatal(err)
	}
	if total != usage.Total || free > total {
		t.Fatalf("script read %d free of %d, want a total of %d", free, total, usage.Total)
	}
}

func TestAPFSFinderFailureKeepsFallbackUntilRetry(t *testing.T) {
	t.Setenv("MOLE_TEST_MODE", "")
	t.Setenv("MOLE_TEST_NO_AUTH", "")
	origRun, origExists := runCmd, commandExists
	oldAt, oldFree, oldTotal := finderDiskCachedAt, finderDiskFree, finderDiskTotal
	t.Cleanup(func() {
		runCmd, commandExists = origRun, origExists
		finderDiskCachedAt, finderDiskFree, finderDiskTotal = oldAt, oldFree, oldTotal
	})
	finderDiskCachedAt = time.Time{}
	commandExists = func(name string) bool { return name == "/usr/bin/osascript" || name == "diskutil" }
	calls := 0
	runCmd = func(_ context.Context, name string, _ ...string) (string, error) {
		if name == "diskutil" {
			return "<dict><key>APFSContainerFree</key><integer>25000000000</integer></dict>", nil
		}
		calls++
		if calls == 2 {
			return "", context.DeadlineExceeded
		}
		if calls == 4 {
			return ", 100000000000", nil // macOS had no free figure.
		}
		return "40000000000, 100000000000", nil
	}

	check := func(wantUsed, wantPurgeable uint64, wantCalls int) {
		t.Helper()
		used, _, purgeable := correctAPFSDiskUsage("/", 100e9, 90e9, 10e9)
		if used != wantUsed || purgeable != wantPurgeable || calls != wantCalls {
			t.Fatalf("got %d used, %d purgeable, %d Finder calls, want %d, %d, %d",
				used, purgeable, calls, wantUsed, wantPurgeable, wantCalls)
		}
	}
	check(60e9, 30e9, 1)
	finderDiskCachedAt = time.Now().Add(-diskCacheTTL)
	check(75e9, 0, 2) // Timeout falls back to diskutil.
	check(75e9, 0, 2) // Backoff must not revive the expired sample.
	commandExists = func(name string) bool { return name == "/usr/bin/osascript" }
	check(90e9, 0, 2) // Without diskutil, use raw statfs.
	if _, _, err := getFinderStartupDiskFreeBytes(); err == nil {
		t.Fatal("cached failure reported as a successful Finder reading")
	}
	finderDiskCachedAt = time.Now().Add(-diskCacheTTL)
	check(60e9, 30e9, 3)
	check(60e9, 30e9, 3) // The new reading is cached again.
	finderDiskCachedAt = time.Now().Add(-diskCacheTTL)
	check(90e9, 0, 4)
	check(90e9, 0, 4) // An answer without a figure backs off too.
}

func TestCorrectAPFSDiskUsageClampsPurgeableToZero(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("APFS Finder corrections are macOS-only")
	}
	// scripts/test.sh exports MOLE_TEST_NO_AUTH=1, which skips the Finder tier.
	t.Setenv("MOLE_TEST_MODE", "")
	t.Setenv("MOLE_TEST_NO_AUTH", "")

	origRunCmd := runCmd
	origCommandExists := commandExists
	origCachedAt := finderDiskCachedAt
	origFree := finderDiskFree
	origTotal := finderDiskTotal
	t.Cleanup(func() {
		runCmd = origRunCmd
		commandExists = origCommandExists
		finderDiskCachedAt = origCachedAt
		finderDiskFree = origFree
		finderDiskTotal = origTotal
	})
	finderDiskCachedAt = time.Time{}

	commandExists = func(name string) bool { return name == "/usr/bin/osascript" }
	// Finder free below the statfs free means there is no purgeable space.
	runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
		return "500000000000, 1889700000000", nil
	}

	total := uint64(1889700000000)
	rawFree := uint64(522700000000)
	rawUsed := total - rawFree
	_, _, purgeable := correctAPFSDiskUsage("/", total, rawUsed, rawFree)
	if purgeable != 0 {
		t.Fatalf("purgeable = %d, want 0", purgeable)
	}
}

func TestCorrectAPFSDiskUsageSkipsFinderUnderTestMode(t *testing.T) {
	for _, env := range []string{"MOLE_TEST_MODE", "MOLE_TEST_NO_AUTH"} {
		t.Run(env, func(t *testing.T) {
			t.Setenv("MOLE_TEST_MODE", "")
			t.Setenv("MOLE_TEST_NO_AUTH", "")
			t.Setenv(env, "1")

			origRunCmd := runCmd
			origCommandExists := commandExists
			origCachedAt := finderDiskCachedAt
			origFree := finderDiskFree
			origTotal := finderDiskTotal
			t.Cleanup(func() {
				runCmd = origRunCmd
				commandExists = origCommandExists
				finderDiskCachedAt = origCachedAt
				finderDiskFree = origFree
				finderDiskTotal = origTotal
			})
			finderDiskCachedAt = time.Time{}

			commandExists = func(name string) bool { return name == "/usr/bin/osascript" || name == "diskutil" }
			var ran []string
			runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
				ran = append(ran, name)
				switch name {
				case "/usr/bin/osascript":
					return "663700000000, 1889700000000", nil
				case "diskutil":
					return "<dict><key>APFSContainerFree</key><integer>600000000000</integer></dict>", nil
				}
				return "", errors.New("unexpected command")
			}

			total := uint64(1889700000000)
			rawFree := uint64(522700000000)
			rawUsed := total - rawFree
			used, _, purgeable := correctAPFSDiskUsage("/", total, rawUsed, rawFree)

			for _, name := range ran {
				if name == "/usr/bin/osascript" {
					t.Fatalf("%s=1 must not start osascript, ran %v", env, ran)
				}
			}
			// Positive trace: the diskutil tier answered instead.
			if want := total - uint64(600000000000); used != want || purgeable != 0 {
				t.Fatalf("used = %d purgeable = %d, want diskutil fallback %d and 0 (ran %v)", used, purgeable, want, ran)
			}
		})
	}
}

func TestFinderPurgeableBytesIgnoresCorrectedTotal(t *testing.T) {
	// The regression this pins: purgeable was once derived from the
	// diskutil-corrected total minus statfs used, so the correction itself
	// showed up as purgeable space. The statfs free figure is the only
	// valid baseline.
	rawFree := uint64(500 << 30)
	finderFree := uint64(520 << 30)
	if got, want := finderPurgeableBytes(rawFree, finderFree), uint64(20<<30); got != want {
		t.Fatalf("purgeable = %d, want %d", got, want)
	}
	if got := finderPurgeableBytes(finderFree, rawFree); got != 0 {
		t.Fatalf("purgeable when finder below statfs = %d, want 0", got)
	}
}

// Test-only shortcuts; production code passes the diskPlistProbe it already
// built for the mount.

func correctDiskTotalBytes(mountpoint string, rawTotal uint64) uint64 {
	return correctDiskTotalBytesWithProbe(rawTotal, newDiskPlistProbe(mountpoint))
}

func correctAPFSDiskUsage(mountpoint string, total, rawUsed, rawFree uint64) (used uint64, usedPercent float64, purgeable uint64) {
	return correctAPFSDiskUsageWithProbe(mountpoint, total, rawUsed, rawFree, newDiskPlistProbe(mountpoint))
}

func TestExtractPlistBoolAndString(t *testing.T) {
	plist := "<dict>\n\t<key>Internal</key>\n\t<true/>\n\t<key>Ejectable</key>\n\t<false/>\n\t<key>SMARTStatus</key>\n\t<string>Not Supported</string>\n\t<key>Empty</key>\n\t<string></string>\n\t<key>Size</key>\n\t<integer>1</integer>\n</dict>"
	if v, ok := extractPlistBool(plist, "Internal"); !ok || !v {
		t.Fatalf("Internal = %v, %v; want true, true", v, ok)
	}
	if v, ok := extractPlistBool(plist, "Ejectable"); !ok || v {
		t.Fatalf("Ejectable = %v, %v; want false, true", v, ok)
	}
	if _, ok := extractPlistBool(plist, "Size"); ok {
		t.Fatal("a non-boolean value must not read as a boolean")
	}
	if _, ok := extractPlistBool(plist, "Missing"); ok {
		t.Fatal("a missing key must not read as a boolean")
	}
	if v, ok := extractPlistString(plist, "SMARTStatus"); !ok || v != "Not Supported" {
		t.Fatalf("SMARTStatus = %q, %v", v, ok)
	}
	if v, ok := extractPlistString(plist, "Empty"); !ok || v != "" {
		t.Fatalf("Empty = %q, %v", v, ok)
	}
	if _, ok := extractPlistString(plist, "Internal"); ok {
		t.Fatal("a boolean value must not read as a string")
	}
}

// The volume plist already holds Internal and SMARTStatus, so a collection
// pass reads them from the probe it made for the size corrections and never
// spawns the text `diskutil info <disk>`. A plist missing either key keeps the
// text read and its result.
func TestCollectDisksReadsMetadataFromVolumePlist(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("diskutil metadata is macOS-only")
	}
	origPartitions, origUsage := diskPartitionsFunc, diskUsageFunc
	origRunCmd, origCommandExists := runCmd, commandExists
	origCache, origCacheAt := diskMetadataCache, lastDiskCacheAt
	t.Cleanup(func() {
		diskPartitionsFunc, diskUsageFunc = origPartitions, origUsage
		runCmd, commandExists = origRunCmd, origCommandExists
		diskMetadataCache, lastDiskCacheAt = origCache, origCacheAt
	})
	t.Setenv("MOLE_TEST_NO_AUTH", "1")

	const total = uint64(500) << 30
	plists := map[string]string{
		// Internal startup volume: both keys present.
		"/": "<plist><dict><key>Internal</key>\n\t<true/>\n\t<key>SMARTStatus</key>\n\t<string>Verified</string></dict></plist>",
		// Disk image: both keys present, external.
		"/Volumes/Image": "<plist><dict><key>Internal</key><false/><key>SMARTStatus</key><string>Not Supported</string></dict></plist>",
		// USB disk whose volume plist omits SMARTStatus: keep the text read.
		"/Volumes/USB": "<plist><dict><key>Internal</key><false/></dict></plist>",
	}
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{
			{Device: "/dev/disk3s1s1", Mountpoint: "/", Fstype: "apfs"},
			{Device: "/dev/disk5s1", Mountpoint: "/Volumes/Image", Fstype: "hfs"},
			{Device: "/dev/disk6s1", Mountpoint: "/Volumes/USB", Fstype: "exfat"},
		}, nil
	}
	diskUsageFunc = func(string) (*disk.UsageStat, error) {
		return &disk.UsageStat{Total: total, Used: total / 2, Free: total / 2, UsedPercent: 50}, nil
	}
	commandExists = func(name string) bool { return name == "diskutil" }
	diskMetadataCache = make(map[string]diskMetadata)
	lastDiskCacheAt = time.Time{}
	var textCalls []string
	runCmd = func(_ context.Context, name string, args ...string) (string, error) {
		if name != "diskutil" {
			t.Fatalf("unexpected command %q %q", name, args)
		}
		if len(args) == 3 && args[1] == "-plist" {
			return plists[args[2]], nil
		}
		textCalls = append(textCalls, args[len(args)-1])
		return "Device Location: External\nSMART Status: Verified\n", nil
	}

	got, err := collectDisks()
	if err != nil {
		t.Fatal(err)
	}
	if len(textCalls) != 1 || textCalls[0] != "disk6" {
		t.Fatalf("text diskutil calls = %q, want only disk6", textCalls)
	}
	want := map[string]diskMetadata{
		"/dev/disk3s1s1": {External: false, SmartStatus: smartStatusVerified},
		"/dev/disk5s1":   {External: true, SmartStatus: smartStatusUnsupported},
		"/dev/disk6s1":   {External: true, SmartStatus: smartStatusVerified},
	}
	if len(got) != len(want) {
		t.Fatalf("got %d disks, want %d: %#v", len(got), len(want), got)
	}
	for _, d := range got {
		w := want[d.Device]
		if d.External != w.External || d.SmartStatus != w.SmartStatus {
			t.Errorf("%s metadata = external %v smart %q, want %+v", d.Device, d.External, d.SmartStatus, w)
		}
	}
}

func TestScanTrashSizeReportsIncompleteRead(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	trash := filepath.Join(home, ".Trash")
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

func TestScanTrashSizeCountsAllocatedBytesOfSparseFiles(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	trash := filepath.Join(home, ".Trash")
	if err := os.MkdirAll(trash, 0o700); err != nil {
		t.Fatal(err)
	}

	sparse := filepath.Join(trash, "disk.raw")
	f, err := os.Create(sparse)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.Write(bytes.Repeat([]byte{0xA5}, 64<<10)); err != nil {
		t.Fatal(err)
	}
	const logical = int64(1) << 30
	if err := f.Truncate(logical); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}

	var st syscall.Stat_t
	if err := syscall.Stat(sparse, &st); err != nil {
		t.Fatal(err)
	}
	allocated := uint64(st.Blocks) * 512
	if allocated == 0 || allocated >= uint64(logical) {
		t.Skipf("filesystem did not keep sparse file: %d of %d bytes allocated", allocated, logical)
	}

	size, approx := scanTrashSize()
	if approx {
		t.Fatalf("scanTrashSize() approx = true, want false")
	}
	if size != allocated {
		t.Fatalf("scanTrashSize() = %d, want %d allocated bytes (not %d logical)", size, allocated, logical)
	}
}

func TestScanTrashSizeCountsHardlinksOnce(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	trash := filepath.Join(home, ".Trash")
	dirA := filepath.Join(trash, "a")
	dirB := filepath.Join(trash, "b")
	for _, dir := range []string{dirA, dirB} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}

	const unit = 1 << 20
	first := filepath.Join(dirA, "shared.bin")
	second := filepath.Join(dirB, "shared-link.bin")
	other := filepath.Join(dirB, "other.bin")
	if err := os.WriteFile(first, bytes.Repeat([]byte{0x5A}, unit), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(first, second); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(other, bytes.Repeat([]byte{0x3C}, unit/2), 0o600); err != nil {
		t.Fatal(err)
	}

	size, approx := scanTrashSize()
	if approx {
		t.Fatalf("scanTrashSize() approx = true, want false")
	}
	const want = uint64(unit + unit/2)
	if size != want {
		t.Fatalf("scanTrashSize() = %d, want %d (hardlinked inode counted once)", size, want)
	}
}

func TestScanTrashSizeSkipsCrossDeviceMountPoints(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	trash := filepath.Join(home, ".Trash")
	localDir := filepath.Join(trash, "local")
	mountDir := filepath.Join(trash, "mnt")
	for _, dir := range []string{localDir, mountDir} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	const localSize = 64 << 10
	if err := os.WriteFile(filepath.Join(localDir, "data.bin"), bytes.Repeat([]byte{0x11}, localSize), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(mountDir, "remote.bin"), bytes.Repeat([]byte{0x22}, 1<<20), 0o600); err != nil {
		t.Fatal(err)
	}

	orig := trashFileDeviceFunc
	trashFileDeviceFunc = func(path string, info fs.FileInfo) (uint64, bool) {
		if path == mountDir || strings.HasPrefix(path, mountDir+string(filepath.Separator)) {
			return 999999, true
		}
		return orig(path, info)
	}
	t.Cleanup(func() { trashFileDeviceFunc = orig })

	size, approx := scanTrashSize()
	if approx {
		t.Fatalf("scanTrashSize() approx = true, want false")
	}
	if size != localSize {
		t.Fatalf("scanTrashSize() = %d, want %d (mounted directory skipped)", size, localSize)
	}
}

func resetTrashSizeCacheForTest(t *testing.T) {
	t.Helper()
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

	trashSizeCacheMu.Lock()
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

	// Trash is emptied: mtime advances, so after normal 5s TTL backoff is bypassed.
	now = now.Add(6 * time.Second)
	trashMod = now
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
	// Give waiters a moment to park on the in-flight channel before releasing.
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
			// Mutate mtime while the scan is running.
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

func TestExtractPlistUintRequiresAnchoredInteger(t *testing.T) {
	raw := `<plist><dict>
		<key>APFSContainerFree</key><string>N/A</string>
		<key>Available</key><false/>
		<key>BlockSize</key><integer>4096</integer>
	</dict></plist>`
	if got, err := extractPlistUint(raw, "APFSContainerFree", "Available"); err == nil {
		t.Fatalf("extractPlistUint returned (%d, nil), want error when target keys are non-integer", got)
	}

	fallback := `<plist><dict>
		<key>APFSContainerFree</key><string>N/A</string>
		<key>BlockSize</key><integer>4096</integer>
		<key>Available</key><integer>1234</integer>
	</dict></plist>`
	got, err := extractPlistUint(fallback, "APFSContainerFree", "Available")
	if err != nil || got != 1234 {
		t.Fatalf("extractPlistUint fallback = (%d, %v), want (1234, nil)", got, err)
	}

	malformed := `<plist><dict><key>APFSContainerFree</key><integer>oops</integer></dict></plist>`
	if got, err := extractPlistUint(malformed, "APFSContainerFree"); err == nil {
		t.Fatalf("extractPlistUint malformed = (%d, nil), want parse error", got)
	}
}

func TestDiskIORatesFloorsSubsecondInterval(t *testing.T) {
	c := NewCollector(ProcessWatchOptions{})
	base := time.Date(2026, 12, 26, 1, 0, 0, 0, time.UTC)
	c.diskIORates(base, map[string]disk.IOCountersStat{
		"disk0": {ReadBytes: 0, WriteBytes: 0},
	})

	const oneMiB = 1 << 20
	// 1ms gap must clamp to minNetworkSampleInterval (100ms), capping rate at 10 MiB/s.
	got := c.diskIORates(base.Add(time.Millisecond), map[string]disk.IOCountersStat{
		"disk0": {ReadBytes: oneMiB, WriteBytes: 2 * oneMiB},
	})
	if got.ReadRate != 10 || got.WriteRate != 20 {
		t.Fatalf("subsecond rates = (read=%.2f, write=%.2f), want (10.00, 20.00) MiB/s", got.ReadRate, got.WriteRate)
	}

	// Non-positive elapsed time falls back to 1s.
	fallback := c.diskIORates(base, map[string]disk.IOCountersStat{
		"disk0": {ReadBytes: 3 * oneMiB, WriteBytes: 2 * oneMiB},
	})
	if fallback.ReadRate != 2 || fallback.WriteRate != 0 {
		t.Fatalf("non-positive elapsed rates = (read=%.2f, write=%.2f), want (2.00, 0.00) MiB/s", fallback.ReadRate, fallback.WriteRate)
	}
}

// A one-shot run collects once: the baseline comes from startup, and the window
// ends when the counters are read, after the CPU sample, not before it.
func TestCollectReportsDiskIOSinceStartup(t *testing.T) {
	origRunCmd, origCommandExists := runCmd, commandExists
	origPartitions, origUsage := diskPartitionsFunc, diskUsageFunc
	origIOCounters := diskIOCountersFunc
	origCPU, origMemory, origProcesses := collectCPUFunc, collectMemoryFunc, collectProcessesFunc
	t.Cleanup(func() {
		runCmd, commandExists = origRunCmd, origCommandExists
		diskPartitionsFunc, diskUsageFunc = origPartitions, origUsage
		diskIOCountersFunc = origIOCounters
		collectCPUFunc, collectMemoryFunc, collectProcessesFunc = origCPU, origMemory, origProcesses
	})
	t.Setenv("HOME", t.TempDir())
	runCmd = func(context.Context, string, ...string) (string, error) {
		return "", errors.New("optional metric unavailable")
	}
	commandExists = func(string) bool { return false }
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) { return nil, nil }
	diskUsageFunc = func(string) (*disk.UsageStat, error) { return nil, errors.New("no disk") }
	const cpuSample = 500 * time.Millisecond
	collectCPUFunc = func() (CPUStatus, error) {
		time.Sleep(cpuSample)
		return CPUStatus{LogicalCPU: 2}, nil
	}
	collectMemoryFunc = func() (MemoryStatus, error) { return MemoryStatus{Total: 8 << 30}, nil }
	collectProcessesFunc = func(processNameNeeds) (processSample, error) { return processSample{}, nil }
	var reads uint64
	diskIOCountersFunc = func(...string) (map[string]disk.IOCountersStat, error) {
		stat := disk.IOCountersStat{ReadBytes: reads * (5 << 20), WriteBytes: reads * (10 << 20)}
		reads++
		return map[string]disk.IOCountersStat{"disk0": stat}, nil
	}

	got, err := NewCollector(ProcessWatchOptions{}).Collect()
	if err != nil {
		t.Fatalf("Collect() error = %v", err)
	}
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
	diskIOCountersFunc = func(...string) (map[string]disk.IOCountersStat, error) { panic("probe failed") }

	c := NewCollector(ProcessWatchOptions{})
	diskIOCountersFunc = func(...string) (map[string]disk.IOCountersStat, error) {
		return map[string]disk.IOCountersStat{"disk0": {ReadBytes: 1 << 30}}, nil
	}
	if got := c.collectDiskIO(); got.ReadRate != 0 || got.WriteRate != 0 {
		t.Fatalf("first good sample = %+v, want zero rates", got)
	}
}
