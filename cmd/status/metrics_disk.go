package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/shirou/gopsutil/v4/disk"
)

var skipDiskMounts = map[string]bool{
	"/System/Volumes/VM":       true,
	"/System/Volumes/Preboot":  true,
	"/System/Volumes/Update":   true,
	"/System/Volumes/xarts":    true,
	"/System/Volumes/Hardware": true,
	"/System/Volumes/Data":     true,
	"/dev":                     true,
}

var skipDiskFSTypes = map[string]bool{
	"afpfs":   true,
	"autofs":  true,
	"cifs":    true,
	"devfs":   true,
	"fuse":    true,
	"fuseblk": true,
	"fusefs":  true,
	"macfuse": true,
	"nfs":     true,
	"osxfuse": true,
	"procfs":  true,
	"smbfs":   true,
	"tmpfs":   true,
	"webdav":  true,
}

var (
	diskPartitionsFunc = disk.Partitions
	diskUsageFunc      = disk.Usage
	diskIOCountersFunc = disk.IOCounters
)

const (
	smartStatusVerified    = "verified"
	smartStatusFailing     = "failing"
	smartStatusUnsupported = "unsupported"
	smartStatusUnknown     = "unknown"
)

func collectDisks() ([]DiskStatus, error) {
	return collectDisksWithCorrections(true, nil)
}

// collectDisksWith is collectDisks for a collector, whose totals cache spares
// diskutil on later passes.
func collectDisksWith(totals *diskTotalCache) ([]DiskStatus, error) {
	return collectDisksWithCorrections(true, totals)
}

func collectDisksFast() ([]DiskStatus, error) {
	return collectDisksWithCorrections(false, nil)
}

func collectDisksWithCorrections(useCorrections bool, totals *diskTotalCache) ([]DiskStatus, error) {
	partitions, err := diskPartitionsFunc(false)
	if err != nil {
		return nil, err
	}

	var (
		disks      []DiskStatus
		probes     []*diskPlistProbe
		seenDevice = make(map[string]bool)
	)
	for _, part := range partitions {
		if shouldSkipDiskPartition(part) {
			continue
		}
		// APFS volumes and snapshots in one container share a diskN base.
		// Capacity is not an identity: independent disks can be equally sized.
		baseDevice := baseDeviceName(part.Device)
		if baseDevice == "" {
			baseDevice = part.Device
		}
		if seenDevice[baseDevice] {
			continue
		}
		usage, err := diskUsageFunc(part.Mountpoint)
		if err != nil || usage.Total == 0 {
			continue
		}
		total := usage.Total
		var plistProbe *diskPlistProbe
		if useCorrections && runtime.GOOS == "darwin" {
			// The total-size correction and the APFS container-free correction
			// both read the same `diskutil info -plist` document, so one bounded
			// probe per mount serves both instead of spawning diskutil twice.
			plistProbe = newDiskPlistProbe(part.Mountpoint)
			total = totals.correctTotal(diskTotalKey{part.Device, part.Mountpoint, total}, plistProbe)
		}
		// Skip <1GB volumes.
		if total < 1<<30 {
			continue
		}
		rawUsed, usedPercent := rawDiskUsage(runtime.GOOS, usage)
		used := rawUsed
		purgeable := uint64(0)
		if useCorrections && runtime.GOOS == "darwin" && strings.ToLower(part.Fstype) == "apfs" {
			used, usedPercent, purgeable = correctAPFSDiskUsageWithProbe(
				part.Mountpoint, total, rawUsed, usage.Free, plistProbe)
		}

		disks = append(disks, DiskStatus{
			Mount:       part.Mountpoint,
			Device:      part.Device,
			Used:        used,
			Total:       total,
			UsedPercent: usedPercent,
			Fstype:      part.Fstype,
			External:    !useCorrections && strings.HasPrefix(part.Mountpoint, "/Volumes/"),
			SmartStatus: smartStatusUnknown,
			Purgeable:   purgeable,
		})
		probes = append(probes, plistProbe)
		seenDevice[baseDevice] = true
	}

	if useCorrections {
		annotateDiskMetadataWithProbes(disks, probes)
	}

	sort.Slice(disks, func(i, j int) bool {
		// First, prefer internal disks over external
		if disks[i].External != disks[j].External {
			return !disks[i].External
		}
		// Then sort by size (largest first)
		return disks[i].Total > disks[j].Total
	})

	if len(disks) > 3 {
		disks = disks[:3]
	}

	return disks, nil
}

func shouldSkipDiskPartition(part disk.PartitionStat) bool {
	if strings.HasPrefix(part.Device, "/dev/loop") {
		return true
	}
	if skipDiskMounts[part.Mountpoint] {
		return true
	}
	if strings.HasPrefix(part.Mountpoint, "/System/Volumes/") {
		return true
	}
	if strings.HasPrefix(part.Mountpoint, "/private/") {
		return true
	}
	// Read-only hidden mounts are sealed images, not disks the user manages:
	// Xcode mounts each iOS simulator runtime that way under
	// /Library/Developer/CoreSimulator/Volumes, which otherwise showed as an
	// almost full EXTR disk. Both flags are required because Time Machine
	// mounts its writable backup disks nobrowse, and those must stay visible.
	if slices.Contains(part.Opts, "nobrowse") && slices.Contains(part.Opts, "ro") {
		return true
	}

	fstype := strings.ToLower(part.Fstype)
	if skipDiskFSTypes[fstype] || strings.Contains(fstype, "fuse") {
		return true
	}

	// On macOS, local disks should come from /dev. This filters sshfs/macFUSE-style
	// mounts that can mirror the root volume and show up as duplicate internal disks.
	if runtime.GOOS == "darwin" && part.Device != "" && !strings.HasPrefix(part.Device, "/dev/") {
		return true
	}

	return false
}

type diskMetadata struct {
	External    bool
	SmartStatus string
}

var (
	// Slow disk metadata cache.
	lastDiskCacheAt   time.Time
	diskMetadataCache = make(map[string]diskMetadata)
	diskCacheTTL      = 2 * time.Minute

	// Finder startup disk usage cache (macOS APFS purgeable-aware).
	finderDiskCacheMu  sync.Mutex
	finderDiskCachedAt time.Time
	finderDiskFree     uint64
	finderDiskTotal    uint64

	// Trash size cache. ~/.Trash can contain deep trees, and status refreshes
	// every second; a short cache prevents repeated WalkDir work without
	// hiding changes for long. When a scan hits the timeout or cannot read the
	// whole tree (approx == true), back off while ~/.Trash's mtime is unchanged
	// so slow disks do not spend 2s every 5s re-walking the same tree.
	trashSizeCacheMu         sync.Mutex
	trashSizeCachedAt        time.Time
	trashSizeCachedValue     uint64
	trashSizeCachedApprox    bool
	trashSizeCachedModTime   time.Time
	trashSizeCachedHasMod    bool
	trashSizeInFlight        *trashSizeFlight
	trashSizeCacheTTL        = 5 * time.Second
	trashSizeApproxBackoff   = 30 * time.Second
	trashSizeNowFunc         = time.Now
	trashSizeStatModTimeFunc = trashDirModTime
	scanTrashSizeFunc        = scanTrashSize
	trashFileDeviceFunc      = defaultTrashFileDevice
	trashCloneIdentityFunc   = func(string) (uint64, bool, bool) { return 0, false, false }
)

type trashSizeFlight struct {
	done   chan struct{}
	value  uint64
	approx bool
}

func annotateDiskMetadata(disks []DiskStatus) {
	annotateDiskMetadataWithProbes(disks, nil)
}

// annotateDiskMetadataWithProbes fills External and SmartStatus. probes, when
// given, is parallel to disks and holds the `diskutil info -plist` read the
// collection pass already made for that volume; its Internal and SMARTStatus
// keys answer without a second diskutil call. A volume whose plist lacks
// either key keeps the text `diskutil info <disk>` read and its fallbacks.
func annotateDiskMetadataWithProbes(disks []DiskStatus, probes []*diskPlistProbe) {
	if len(disks) == 0 || runtime.GOOS != "darwin" || !commandExists("diskutil") {
		return
	}

	now := time.Now()
	// Clear stale cache.
	if now.Sub(lastDiskCacheAt) > diskCacheTTL {
		diskMetadataCache = make(map[string]diskMetadata)
		lastDiskCacheAt = now
	}

	for i := range disks {
		base := baseDeviceName(disks[i].Device)
		if base == "" {
			base = disks[i].Device
		}

		if metadata, ok := diskMetadataCache[base]; ok {
			disks[i].External = metadata.External
			disks[i].SmartStatus = metadata.SmartStatus
			continue
		}

		var probe *diskPlistProbe
		if i < len(probes) {
			probe = probes[i]
		}
		metadata, ok := diskMetadataFromPlistProbe(probe)
		var err error
		if !ok {
			metadata, err = readDiskMetadata(base)
		}
		if err != nil {
			metadata.External = strings.HasPrefix(disks[i].Mount, "/Volumes/")
		}
		disks[i].External = metadata.External
		disks[i].SmartStatus = metadata.SmartStatus
		diskMetadataCache[base] = metadata
	}
}

func baseDeviceName(device string) string {
	device = strings.TrimPrefix(device, "/dev/")
	if !strings.HasPrefix(device, "disk") {
		return device
	}
	for i := 4; i < len(device); i++ {
		if device[i] == 's' {
			return device[:i]
		}
	}
	return device
}

func readDiskMetadata(device string) (diskMetadata, error) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()

	out, err := runCmd(ctx, "diskutil", "info", device)
	if err != nil {
		return diskMetadata{SmartStatus: smartStatusUnknown}, err
	}
	return parseDiskMetadata(out)
}

func parseDiskMetadata(out string) (diskMetadata, error) {
	metadata := diskMetadata{SmartStatus: smartStatusUnknown}
	var (
		externalFound bool
		locationFound bool
		locationValue bool
	)
	for line := range strings.Lines(out) {
		trim := strings.TrimSpace(line)
		if strings.HasPrefix(trim, "Internal:") {
			externalFound = true
			metadata.External = strings.Contains(trim, "No")
		}
		if !externalFound && strings.HasPrefix(trim, "Device Location:") {
			locationFound = true
			locationValue = strings.Contains(trim, "External")
		}
		if smartValue, ok := strings.CutPrefix(trim, "SMART Status:"); ok {
			metadata.SmartStatus = normalizeSmartStatus(smartValue)
		}
	}
	if !externalFound && locationFound {
		externalFound = true
		metadata.External = locationValue
	}
	if !externalFound {
		return metadata, errors.New("diskutil info missing Internal field")
	}
	return metadata, nil
}

func normalizeSmartStatus(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "verified":
		return smartStatusVerified
	case "failing", "failed":
		return smartStatusFailing
	case "not supported", "unsupported":
		return smartStatusUnsupported
	default:
		return smartStatusUnknown
	}
}

// diskMetadataFromPlistProbe reads External and SmartStatus from the plist
// probe. ok is false when there is no probe, it failed, or either key is
// absent (some external disks and disk images omit SMARTStatus).
func diskMetadataFromPlistProbe(probe *diskPlistProbe) (diskMetadata, bool) {
	if probe == nil {
		return diskMetadata{}, false
	}
	out, err := probe.output()
	if err != nil {
		return diskMetadata{}, false
	}
	internal, ok := extractPlistBool(out, "Internal")
	if !ok {
		return diskMetadata{}, false
	}
	smart, ok := extractPlistString(out, "SMARTStatus")
	if !ok {
		return diskMetadata{}, false
	}
	return diskMetadata{External: !internal, SmartStatus: normalizeSmartStatus(smart)}, true
}

// diskPlistProbe memoizes one bounded `diskutil info -plist <mount>` read for
// a single collection pass. The total-size correction and the APFS
// container-free correction ask about the same mountpoint and the plist
// already carries both values, so sharing the probe removes one diskutil
// subprocess per volume without changing either fallback chain.
type diskPlistProbe struct {
	mountpoint string
	once       sync.Once
	ran        bool
	raw        string
	err        error
}

func newDiskPlistProbe(mountpoint string) *diskPlistProbe {
	return &diskPlistProbe{mountpoint: mountpoint}
}

// output runs the probe at most once; concurrent callers are not expected (the
// collection loop is serial) but sync.Once keeps it safe and idempotent.
func (p *diskPlistProbe) output() (string, error) {
	p.once.Do(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		p.raw, p.err = runCmd(ctx, "diskutil", "info", "-plist", p.mountpoint)
		p.ran = true
	})
	return p.raw, p.err
}

func (p *diskPlistProbe) totalBytes() (uint64, error) {
	out, err := p.output()
	if err != nil {
		return 0, err
	}
	// Prefer TotalSize, but keep older/plainer keys as fallbacks.
	return extractPlistUint(out, "TotalSize", "DiskSize", "Size")
}

func (p *diskPlistProbe) containerFreeBytes() (uint64, error) {
	out, err := p.output()
	if err != nil {
		return 0, err
	}
	return extractPlistUint(out, "APFSContainerFree")
}

// rawDiskUsage returns the statfs-based used bytes and percent before any APFS
// correction. On darwin, gopsutil v4.26.11+ fills UsageStat.Used from
// ATTR_VOL_SPACEUSED, the space this one APFS volume uses: about 14 GB for the
// sealed system volume at "/" while the container holds hundreds of GB. Use
// Total-Free instead, which is (Blocks-Bavail)*Bsize; APFS reports Bfree equal
// to Bavail, so this equals the (Blocks-Bfree)*Bsize figure gopsutil returned
// before. Other platforms keep gopsutil's values, where Used still excludes
// the filesystem reserve.
func rawDiskUsage(goos string, usage *disk.UsageStat) (uint64, float64) {
	if goos != "darwin" {
		return usage.Used, usage.UsedPercent
	}
	return diskUsageFromFree(usage.Total, usage.Free)
}

func diskUsageFromFree(total, free uint64) (uint64, float64) {
	if free >= total {
		return 0, 0
	}
	used := total - free
	return used, float64(used) / float64(total) * 100.0
}

// diskTotalCache keeps each volume's corrected total between full passes.
// diskutil reports the size of a volume's partition or APFS container, which
// changes only when that is resized, and resizing changes the statfs total in
// the key too. Without it every full pass ran `diskutil info -plist /`, about
// 150 ms of CPU, to confirm a number that had not moved; the probe now runs
// only when the metadata cache or a container-free fallback needs it.
type diskTotalCache struct {
	mu      sync.Mutex
	entries map[diskTotalKey]uint64
}

type diskTotalKey struct {
	device     string
	mountpoint string
	rawTotal   uint64
}

// diskTotalCacheLimit bounds the volumes remembered; past it the cache starts
// over, which costs one diskutil read per mounted volume.
const diskTotalCacheLimit = 64

// correctTotal is correctDiskTotalBytesWithProbe, remembered per key. A total
// is remembered only once diskutil answered, so a failed probe is retried on
// the next pass as before. A nil cache remembers nothing.
func (c *diskTotalCache) correctTotal(key diskTotalKey, probe *diskPlistProbe) uint64 {
	if c == nil {
		return correctDiskTotalBytesWithProbe(key.rawTotal, probe)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if total, ok := c.entries[key]; ok {
		return total
	}
	total := correctDiskTotalBytesWithProbe(key.rawTotal, probe)
	if probe.ran && probe.err == nil {
		if c.entries == nil || len(c.entries) >= diskTotalCacheLimit {
			c.entries = make(map[diskTotalKey]uint64)
		}
		c.entries[key] = total
	}
	return total
}

// correctDiskTotalBytesWithProbe uses diskutil's plist output when macOS
// reports a meaningfully different disk size than gopsutil. This fixes
// external APFS volumes that can show doubled capacities through
// statfs/gopsutil.
func correctDiskTotalBytesWithProbe(rawTotal uint64, probe *diskPlistProbe) uint64 {
	if rawTotal == 0 || !commandExists("diskutil") {
		return rawTotal
	}

	diskutilTotal, err := probe.totalBytes()
	if err != nil || diskutilTotal == 0 {
		return rawTotal
	}

	if uint64AbsDiff(rawTotal, diskutilTotal) > 1<<30 {
		return diskutilTotal
	}

	return rawTotal
}

// correctAPFSDiskUsageWithProbe returns Finder-accurate used bytes, percent, and the
// purgeable bytes Finder counts as free, for an APFS volume. It accounts for
// purgeable caches and APFS local snapshots that statfs incorrectly counts as
// "used". Uses a three-tier fallback:
//  1. the free space Finder shows, read through osascript (startup disk only)
//  2. diskutil APFSContainerFree, corrects APFS snapshot space
//  3. statfs free space against the reported total
func correctAPFSDiskUsageWithProbe(mountpoint string, total, rawUsed, rawFree uint64, probe *diskPlistProbe) (used uint64, usedPercent float64, purgeable uint64) {
	// Tier 1: the free space Finder shows (startup disk at "/" only).
	if mountpoint == "/" && commandExists(osascriptBinary) {
		if finderFree, finderTotal, err := getFinderStartupDiskFreeBytes(); err == nil &&
			finderTotal > 0 && finderFree <= finderTotal {
			used = finderTotal - finderFree
			usedPercent = float64(used) / float64(finderTotal) * 100.0
			return used, usedPercent, finderPurgeableBytes(rawFree, finderFree)
		}
	}

	// Tier 2: diskutil APFSContainerFree (corrects APFS local snapshots).
	if commandExists("diskutil") {
		if containerFree, err := probe.containerFreeBytes(); err == nil && containerFree <= total {
			corrected := total - containerFree
			// Ignore small differences unless statfs used exceeds capacity.
			used = rawUsed
			if rawUsed > total || (rawUsed > corrected && rawUsed-corrected > 1<<30) {
				used = corrected
			}
			return used, float64(used) / float64(total) * 100.0, 0
		}
	}

	// Tier 3: statfs may have counted used bytes against a doubled total.
	// Pair its free space with the same capacity we report to the caller.
	used, usedPercent = diskUsageFromFree(total, rawFree)
	return used, usedPercent, 0
}

// finderPurgeableBytes returns the purgeable portion of Finder's free space:
// Finder counts reclaimable purgeable files as free, while statfs (df) does
// not, so the difference is the purgeable total. Both inputs must come from
// the same accounting: rawFree is the statfs free figure, never a value
// derived from the diskutil-corrected total, or the correction itself would
// be misreported as purgeable space.
func finderPurgeableBytes(rawFree, finderFree uint64) uint64 {
	if finderFree <= rawFree {
		return 0
	}
	return finderFree - rawFree
}

// authPromptsDisabled mirrors the shell test-mode guard: MOLE_TEST_MODE or
// MOLE_TEST_NO_AUTH set to 1 means nothing may raise an authorization prompt.
func authPromptsDisabled() bool {
	return os.Getenv("MOLE_TEST_MODE") == "1" || os.Getenv("MOLE_TEST_NO_AUTH") == "1"
}

// osascriptBinary is absolute, so a same-named tool on PATH never answers for
// macOS.
const osascriptBinary = "/usr/bin/osascript"

// startupDiskCapacityScript prints "free, total" for the startup disk. It reads
// the volume itself: asking Finder needs the Automation permission, and macOS
// holds that query until the user answers the prompt.
const startupDiskCapacityScript = `ObjC.import("Foundation");
const keys = ["NSURLVolumeAvailableCapacityForImportantUsageKey", "NSURLVolumeTotalCapacityKey"];
const values = $.NSURL.fileURLWithPath("/").resourceValuesForKeysError($(keys), null);
keys.map(key => ObjC.unwrap(values.objectForKey(key))).join(", ");`

// getFinderStartupDiskFreeBytes returns the startup disk free space Finder
// shows. The value includes purgeable caches and APFS snapshots, matching the
// "X GB of Y GB used" display. Results are cached for 2 minutes.
func getFinderStartupDiskFreeBytes() (free, total uint64, err error) {
	// Test and no-auth runs never start osascript; the diskutil and statfs
	// tiers answer instead.
	if authPromptsDisabled() {
		return 0, 0, errors.New("startup disk query disabled in test mode")
	}

	finderDiskCacheMu.Lock()
	defer finderDiskCacheMu.Unlock()

	if !finderDiskCachedAt.IsZero() && time.Since(finderDiskCachedAt) < diskCacheTTL {
		if finderDiskTotal == 0 {
			return 0, 0, errors.New("previous startup disk query failed")
		}
		return finderDiskFree, finderDiskTotal, nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	out, err := runCmd(ctx, osascriptBinary, "-l", "JavaScript", "-e", startupDiskCapacityScript)
	// Without two good numbers, back off for the full TTL and drop the expired
	// sample. macOS exits 0 even when it has no figure to give.
	finderDiskFree, finderDiskTotal = 0, 0
	finderDiskCachedAt = time.Now()
	if err != nil {
		return 0, 0, err
	}

	// Output format: "324892202048, 494384795648"
	parts := strings.SplitN(strings.TrimSpace(out), ",", 2)
	if len(parts) != 2 {
		return 0, 0, fmt.Errorf("unexpected osascript output: %q", out)
	}

	freeF, err1 := strconv.ParseFloat(strings.TrimSpace(parts[0]), 64)
	totalF, err2 := strconv.ParseFloat(strings.TrimSpace(parts[1]), 64)
	if err1 != nil || err2 != nil || freeF <= 0 || totalF <= 0 {
		return 0, 0, fmt.Errorf("failed to parse osascript output: %q", out)
	}

	finderDiskFree = uint64(freeF)
	finderDiskTotal = uint64(totalF)
	return finderDiskFree, finderDiskTotal, nil
}

func extractPlistUint(plist string, keys ...string) (uint64, error) {
	for _, key := range keys {
		marker := "<key>" + key + "</key>"
		_, rest, found := strings.Cut(plist, marker)
		if !found {
			continue
		}

		rest, found = strings.CutPrefix(strings.TrimSpace(rest), "<integer>")
		if !found {
			continue
		}

		value, _, found := strings.Cut(rest, "</integer>")
		if !found {
			continue
		}

		parsed, err := strconv.ParseUint(strings.TrimSpace(value), 10, 64)
		if err != nil {
			return 0, fmt.Errorf("failed to parse %s: %v", key, err)
		}
		return parsed, nil
	}

	return 0, fmt.Errorf("%s not found", strings.Join(keys, "/"))
}

// extractPlistBool reads the <true/> or <false/> that follows <key>key</key>.
func extractPlistBool(plist, key string) (bool, bool) {
	_, rest, found := strings.Cut(plist, "<key>"+key+"</key>")
	if !found {
		return false, false
	}
	rest = strings.TrimSpace(rest)
	switch {
	case strings.HasPrefix(rest, "<true/>"):
		return true, true
	case strings.HasPrefix(rest, "<false/>"):
		return false, true
	}
	return false, false
}

// extractPlistString reads the <string> value that follows <key>key</key>.
func extractPlistString(plist, key string) (string, bool) {
	_, rest, found := strings.Cut(plist, "<key>"+key+"</key>")
	if !found {
		return "", false
	}
	rest, found = strings.CutPrefix(strings.TrimSpace(rest), "<string>")
	if !found {
		return "", false
	}
	value, _, found := strings.Cut(rest, "</string>")
	if !found {
		return "", false
	}
	return value, true
}

func uint64AbsDiff(a, b uint64) uint64 {
	if a > b {
		return a - b
	}
	return b - a
}

func (c *Collector) collectDiskIO() DiskIOStatus {
	counters, err := diskIOCountersFunc()
	if err != nil {
		return DiskIOStatus{}
	}
	// Time the read itself: a full collection gets here after the CPU sample,
	// and a start-of-collection stamp would shrink the first window.
	return c.diskIORates(time.Now(), counters)
}

func (c *Collector) diskIORates(now time.Time, counters map[string]disk.IOCountersStat) DiskIOStatus {
	// Take ownership of the fresh map from disk.IOCounters. A new or
	// returning disk can already have a large byte count from before this interval.
	prev, last := c.prevDiskIO, c.lastDiskAt
	c.prevDiskIO, c.lastDiskAt = counters, now
	if len(prev) == 0 {
		return DiskIOStatus{}
	}

	var readBytes, writeBytes uint64
	for name, cur := range counters {
		if old, ok := prev[name]; ok {
			readBytes += counterDelta(cur.ReadBytes, old.ReadBytes)
			writeBytes += counterDelta(cur.WriteBytes, old.WriteBytes)
		}
	}

	elapsed := now.Sub(last).Seconds()
	if elapsed <= 0 {
		elapsed = 1
	} else {
		elapsed = max(elapsed, minNetworkSampleInterval.Seconds())
	}
	return DiskIOStatus{
		ReadRate:  float64(readBytes) / 1024 / 1024 / elapsed,
		WriteRate: float64(writeBytes) / 1024 / 1024 / elapsed,
	}
}

func counterDelta(current, previous uint64) uint64 {
	if current < previous {
		return 0
	}
	return current - previous
}

// collectTrashSize returns the total size in bytes of ~/.Trash and whether
// the result is approximate (true when the 2s timeout was reached or any entry
// could not be read).
func collectTrashSize() (uint64, bool) {
	trashSizeCacheMu.Lock()
	now := trashSizeNowFunc()
	if !trashSizeCachedAt.IsZero() {
		age := now.Sub(trashSizeCachedAt)
		if age < trashSizeCacheTTL {
			value := trashSizeCachedValue
			approx := trashSizeCachedApprox
			trashSizeCacheMu.Unlock()
			return value, approx
		}
		if trashSizeCachedApprox && trashSizeCachedHasMod && age < trashSizeApproxBackoff {
			value := trashSizeCachedValue
			approx := trashSizeCachedApprox
			cachedMod := trashSizeCachedModTime
			trashSizeCacheMu.Unlock()

			if modTime, ok := trashSizeStatModTimeFunc(); ok && modTime.Equal(cachedMod) {
				return value, approx
			}

			trashSizeCacheMu.Lock()
			now = trashSizeNowFunc()
			if !trashSizeCachedAt.IsZero() && now.Sub(trashSizeCachedAt) < trashSizeCacheTTL {
				value := trashSizeCachedValue
				approx := trashSizeCachedApprox
				trashSizeCacheMu.Unlock()
				return value, approx
			}
		}
	}
	if trashSizeInFlight != nil {
		flight := trashSizeInFlight
		trashSizeCacheMu.Unlock()
		<-flight.done
		return flight.value, flight.approx
	}
	flight := &trashSizeFlight{done: make(chan struct{})}
	trashSizeInFlight = flight
	trashSizeCacheMu.Unlock()

	modBefore, hasModBefore := trashSizeStatModTimeFunc()
	total, approx := scanTrashSizeFunc()
	modAfter, hasModAfter := trashSizeStatModTimeFunc()
	hasMod := hasModBefore && hasModAfter && modBefore.Equal(modAfter)

	trashSizeCacheMu.Lock()
	trashSizeCachedValue = total
	trashSizeCachedApprox = approx
	trashSizeCachedAt = trashSizeNowFunc()
	trashSizeCachedModTime = modBefore
	trashSizeCachedHasMod = hasMod
	flight.value = total
	flight.approx = approx
	trashSizeInFlight = nil
	close(flight.done)
	trashSizeCacheMu.Unlock()

	return total, approx
}

func trashDirModTime() (time.Time, bool) {
	home, err := os.UserHomeDir()
	if err != nil {
		return time.Time{}, false
	}
	info, err := os.Stat(filepath.Join(home, ".Trash"))
	if err != nil {
		return time.Time{}, false
	}
	return info.ModTime(), true
}

type trashInodeKey struct {
	dev uint64
	ino uint64
}

type trashCloneKey struct {
	dev uint64
	id  uint64
}

func defaultTrashFileDevice(_ string, info fs.FileInfo) (uint64, bool) {
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, false
	}
	return uint64(st.Dev), true
}

func trashActualFileSize(info fs.FileInfo) uint64 {
	logical := info.Size()
	if logical <= 0 {
		return 0
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return uint64(logical)
	}
	if st.Blocks <= 0 {
		return 0
	}
	allocated := st.Blocks * 512
	if allocated < logical {
		return uint64(allocated)
	}
	return uint64(logical)
}

func countableTrashFileSize(path string, info fs.FileInfo, seenInodes map[trashInodeKey]struct{}, seenClones map[trashCloneKey]struct{}) uint64 {
	size := trashActualFileSize(info)
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return size
	}
	if st.Nlink > 1 {
		key := trashInodeKey{dev: uint64(st.Dev), ino: uint64(st.Ino)}
		if _, exists := seenInodes[key]; exists {
			return 0
		}
		seenInodes[key] = struct{}{}
	}
	if size == 0 {
		return 0
	}
	if cloneID, sharesAll, known := trashCloneIdentityFunc(path); known && sharesAll {
		key := trashCloneKey{dev: uint64(st.Dev), id: cloneID}
		if _, exists := seenClones[key]; exists {
			return 0
		}
		seenClones[key] = struct{}{}
	}
	return size
}

func scanTrashSize() (uint64, bool) {
	home, err := os.UserHomeDir()
	if err != nil {
		return 0, true
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	var total uint64
	var incomplete bool
	trashPath := filepath.Join(home, ".Trash")
	var rootDev uint64
	var hasRootDev bool
	if rootInfo, err := os.Lstat(trashPath); err == nil {
		rootDev, hasRootDev = trashFileDeviceFunc(trashPath, rootInfo)
	} else if errors.Is(err, fs.ErrNotExist) {
		return 0, false
	}
	seenInodes := make(map[trashInodeKey]struct{})
	seenClones := make(map[trashCloneKey]struct{})
	_ = filepath.WalkDir(trashPath, func(path string, d fs.DirEntry, err error) error {
		if ctx.Err() != nil {
			return fs.SkipAll
		}
		if err != nil {
			// An absent Trash is empty. Other errors leave some of the
			// requested tree unmeasured.
			if path != trashPath || d != nil || !errors.Is(err, fs.ErrNotExist) {
				incomplete = true
			}
			return nil
		}
		if d.Type()&fs.ModeSymlink != 0 {
			return nil
		}
		if d.IsDir() {
			if path != trashPath && hasRootDev {
				if info, err := d.Info(); err == nil {
					if dev, ok := trashFileDeviceFunc(path, info); ok && dev != rootDev {
						return filepath.SkipDir
					}
				}
			}
			return nil
		}
		info, err := d.Info()
		if err != nil {
			incomplete = true
			return nil
		}
		if hasRootDev {
			if dev, ok := trashFileDeviceFunc(path, info); ok && dev != rootDev {
				return nil
			}
		}
		total += countableTrashFileSize(path, info, seenInodes, seenClones)
		return nil
	})
	return total, incomplete || ctx.Err() != nil
}
