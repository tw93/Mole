package main

import (
	"context"
	"encoding/json"
	"errors"
	"runtime"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/shirou/gopsutil/v4/disk"
)

// The hardware subprocesses must run inside the full collection burst, not as
// a serial tail after it. The process probe blocks until sw_vers starts; when
// hardware only runs after the burst, that wait times out.
func TestCollectFullRunsHardwareInsideConcurrentBurst(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("hardware subprocesses only run on darwin")
	}
	origRunCmd := runCmd
	origOSVer := readOSProductVersionFunc
	origCommandExists := commandExists
	origPartitions := diskPartitionsFunc
	origUsage := diskUsageFunc
	origCPU := collectCPUFunc
	origMemory := collectMemoryFunc
	origProcesses := collectProcessesFunc
	t.Cleanup(func() {
		runCmd = origRunCmd
		readOSProductVersionFunc = origOSVer
		commandExists = origCommandExists
		diskPartitionsFunc = origPartitions
		diskUsageFunc = origUsage
		collectCPUFunc = origCPU
		collectMemoryFunc = origMemory
		collectProcessesFunc = origProcesses
	})
	t.Setenv("HOME", t.TempDir())

	hwStarted := make(chan struct{})
	var startOnce sync.Once
	var osVerCalls atomic.Int32
	readOSProductVersionFunc = func() (string, error) {
		osVerCalls.Add(1)
		startOnce.Do(func() { close(hwStarted) })
		return "15.0", nil
	}
	runCmd = func(_ context.Context, name string, _ ...string) (string, error) {
		if name == "system_profiler" {
			return "", nil
		}
		return "", errors.New("optional metric unavailable")
	}
	commandExists = func(name string) bool { return name == "system_profiler" }
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{{Device: "/dev/disk3s1", Mountpoint: "/", Fstype: "apfs"}}, nil
	}
	diskUsageFunc = func(string) (*disk.UsageStat, error) {
		return &disk.UsageStat{Total: 2 << 30, Used: 1 << 30, Free: 1 << 30, UsedPercent: 50}, nil
	}
	collectCPUFunc = func() (CPUStatus, error) { return CPUStatus{LogicalCPU: 2}, nil }
	collectMemoryFunc = func() (MemoryStatus, error) { return MemoryStatus{Total: 8 << 30}, nil }
	var overlapped atomic.Bool
	collectProcessesFunc = func(processNameNeeds) (processSample, error) {
		select {
		case <-hwStarted:
			overlapped.Store(true)
		case <-time.After(3 * time.Second):
		}
		return processSample{}, nil
	}

	collector := NewCollector(ProcessWatchOptions{})
	snapshot, _ := collector.Collect()
	if !overlapped.Load() {
		t.Fatal("hardware subprocesses did not run inside the concurrent burst")
	}
	hw := snapshot.Hardware
	if hw.OSVersion != "macOS 15.0" || hw.TotalRAM != humanBytes(8<<30) || hw.DiskSize != humanBytes(2<<30) {
		t.Fatalf("hardware info = %+v", hw)
	}

	// Within the 10 minute window the cached card is reused without new probes.
	collectProcessesFunc = func(processNameNeeds) (processSample, error) { return processSample{}, nil }
	again, _ := collector.Collect()
	if osVerCalls.Load() != 1 {
		t.Fatalf("readOSProductVersionFunc calls = %d, want 1", osVerCalls.Load())
	}
	if again.Hardware != hw {
		t.Fatalf("cached hardware changed: %+v, want %+v", again.Hardware, hw)
	}
}

// The SPHardware, sw_vers and SPDisplays probes run at once: each stub blocks
// until all three have started, which a serial chain never reaches. The card
// still carries every field from its own probe.
func TestCollectHardwareStaticRunsProbesConcurrently(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("hardware subprocesses only run on darwin")
	}
	origRunCmd := runCmd
	origOSVer := readOSProductVersionFunc
	t.Cleanup(func() {
		runCmd = origRunCmd
		readOSProductVersionFunc = origOSVer
	})

	var started sync.WaitGroup
	started.Add(3)
	allStarted := make(chan struct{})
	go func() { started.Wait(); close(allStarted) }()
	var overlapped atomic.Int32
	wait := func() {
		started.Done()
		select {
		case <-allStarted:
			overlapped.Add(1)
		case <-time.After(900 * time.Millisecond):
		}
	}
	readOSProductVersionFunc = func() (string, error) {
		wait()
		return "26.1", nil
	}
	runCmd = func(_ context.Context, name string, args ...string) (string, error) {
		wait()
		switch {
		case name == "system_profiler" && len(args) == 1 && args[0] == "SPHardwareDataType":
			return "Hardware:\n\n    Hardware Overview:\n\n      Model Name: MacBook Pro\n      Chip: Apple M5 Pro\n", nil
		case name == "system_profiler" && len(args) == 3 && args[2] == "SPDisplaysDataType":
			return "Graphics/Displays:\n        Displays:\n          Color LCD:\n            Resolution: 3456 x 2234 Retina\n            UI Looks like: 1728 x 1117 @ 120.00Hz\n", nil
		}
		return "", errors.New("unexpected command")
	}

	hw := collectHardwareStatic()
	if overlapped.Load() != 3 {
		t.Fatalf("%d of 3 hardware probes overlapped, want all three to run concurrently", overlapped.Load())
	}
	want := HardwareInfo{Model: "MacBook Pro", CPUModel: "Apple M5 Pro", OSVersion: "macOS 26.1", RefreshRate: "120Hz"}
	if hw != want {
		t.Fatalf("collectHardwareStatic() = %+v, want %+v", hw, want)
	}
}

func TestCollectFullSharesSingleDisplaysProfilerRead(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("system_profiler display probe is macOS-only")
	}
	origRunCmd := runCmd
	origOSVer := readOSProductVersionFunc
	origCommandExists := commandExists
	origPartitions := diskPartitionsFunc
	origUsage := diskUsageFunc
	origCPU := collectCPUFunc
	origMemory := collectMemoryFunc
	origProcesses := collectProcessesFunc
	t.Cleanup(func() {
		runCmd = origRunCmd
		readOSProductVersionFunc = origOSVer
		commandExists = origCommandExists
		diskPartitionsFunc = origPartitions
		diskUsageFunc = origUsage
		collectCPUFunc = origCPU
		collectMemoryFunc = origMemory
		collectProcessesFunc = origProcesses
	})
	t.Setenv("HOME", t.TempDir())

	readOSProductVersionFunc = func() (string, error) { return "26.1", nil }
	var displayCalls atomic.Int32
	runCmd = func(_ context.Context, name string, args ...string) (string, error) {
		switch {
		case name == "system_profiler" && len(args) >= 2 && args[0] == "-json" && args[1] == "SPDisplaysDataType":
			displayCalls.Add(1)
			return `{
				"SPDisplaysDataType": [{
					"_name": "Apple M2",
					"spdisplays_vendor": "sppci_vendor_Apple",
					"spdisplays_metal": "spdisplays_metal3",
					"sppci_cores": "10",
					"spdisplays_ndrvs": [{
						"_spdisplays_resolution": "1440 x 932 @ 120.00Hz"
					}]
				}]
			}`, nil
		case name == "system_profiler" && len(args) == 1 && args[0] == "SPHardwareDataType":
			return "Hardware:\n    Model Name: MacBook Pro\n    Chip: Apple M2\n", nil
		}
		return "", errors.New("optional probe skipped")
	}
	commandExists = func(name string) bool { return name == "system_profiler" }
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{{Device: "/dev/disk3s1", Mountpoint: "/", Fstype: "apfs"}}, nil
	}
	diskUsageFunc = func(string) (*disk.UsageStat, error) {
		return &disk.UsageStat{Total: 2 << 30, Used: 1 << 30, Free: 1 << 30, UsedPercent: 50}, nil
	}
	collectCPUFunc = func() (CPUStatus, error) { return CPUStatus{LogicalCPU: 8}, nil }
	collectMemoryFunc = func() (MemoryStatus, error) { return MemoryStatus{Total: 8 << 30}, nil }
	collectProcessesFunc = func(processNameNeeds) (processSample, error) { return processSample{}, nil }

	collector := NewCollector(ProcessWatchOptions{})
	snapshot, _ := collector.Collect()

	if got := displayCalls.Load(); got != 1 {
		t.Fatalf("SPDisplaysDataType system_profiler calls = %d, want 1", got)
	}
	if snapshot.Hardware.RefreshRate != "120Hz" {
		t.Fatalf("Hardware.RefreshRate = %q, want 120Hz", snapshot.Hardware.RefreshRate)
	}
	if len(snapshot.GPU) != 1 || snapshot.GPU[0].Name != "Apple M2" || snapshot.GPU[0].CoreCount != 10 {
		t.Fatalf("GPU = %+v, want Apple M2 with 10 cores", snapshot.GPU)
	}
}

func TestCollectHardwareStaticUsesNativeSysctlOSVersionWithoutSubprocess(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("hardware probes only run on darwin")
	}
	origRunCmd := runCmd
	origOSVer := readOSProductVersionFunc
	t.Cleanup(func() {
		runCmd = origRunCmd
		readOSProductVersionFunc = origOSVer
	})

	var swVersCalls atomic.Int32
	runCmd = func(_ context.Context, name string, _ ...string) (string, error) {
		if name == "sw_vers" {
			swVersCalls.Add(1)
		}
		return "", errors.New("optional metric unavailable")
	}
	readOSProductVersionFunc = func() (string, error) { return "26.2", nil }

	hw := collectHardwareStatic()
	if hw.OSVersion != "macOS 26.2" {
		t.Fatalf("OSVersion = %q, want %q", hw.OSVersion, "macOS 26.2")
	}
	if swVersCalls.Load() != 0 {
		t.Fatalf("sw_vers called %d times, want 0", swVersCalls.Load())
	}
}

func TestParseRefreshRateDisplayName(t *testing.T) {
	const text = "    Gaming 240Hz:\n        Resolution: 1920 x 1080 @ 60Hz"
	if got := parseRefreshRate(text); got != "60Hz" {
		t.Fatalf("expected text mode 60Hz, got %q", got)
	}
	const raw = `{
		"SPDisplaysDataType": [{
			"spdisplays_ndrvs": [{
				"_name": "Gaming 240Hz",
				"_spdisplays_resolution": "1920 x 1080 @ 60Hz"
			}]
		}]
	}`
	if got := parseRefreshRate(raw); got != "60Hz" {
		t.Fatalf("expected active mode 60Hz, got %q", got)
	}
}

func TestParseHardwareModelJSON(t *testing.T) {
	model, cpu := parseHardwareModelJSON(json.RawMessage(`[{"machine_name":"MacBook Pro","chip_type":"Apple M5 Pro"}]`))
	if model != "MacBook Pro" || cpu != "Apple M5 Pro" {
		t.Fatalf("Apple Silicon parse = (%q, %q), want (MacBook Pro, Apple M5 Pro)", model, cpu)
	}

	model, cpu = parseHardwareModelJSON(json.RawMessage(`[{"machine_name":"iMac","cpu_type":"Intel Core i9"}]`))
	if model != "iMac" || cpu != "Intel Core i9" {
		t.Fatalf("Intel fallback parse = (%q, %q), want (iMac, Intel Core i9)", model, cpu)
	}

	model, cpu = parseHardwareModelJSON(json.RawMessage(`[]`))
	if model != "" || cpu != "" {
		t.Fatalf("empty parse = (%q, %q), want empty strings", model, cpu)
	}
}

func TestFinishHardwareUsesStartupDiskSize(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("disk size is macOS-only")
	}
	data := DiskStatus{Mount: "/Volumes/Data", Total: 1 << 40}
	root := DiskStatus{Mount: "/", Total: 200 << 30}
	hw := finishHardware(HardwareInfo{}, 0, []DiskStatus{data, root})
	if hw.DiskSize != humanBytes(root.Total) {
		t.Fatalf("hardware disk size = %q, want %q", hw.DiskSize, humanBytes(root.Total))
	}
}

func TestCollectFullDoesNotPinHardwareTTLOnTransientFailure(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("hardware disk caching check targets darwin")
	}
	origMem, origRun := collectMemoryFunc, runCmd
	t.Cleanup(func() { collectMemoryFunc, runCmd = origMem, origRun })
	runCmd = func(context.Context, string, ...string) (string, error) { return "", nil }

	memFail := true
	collectMemoryFunc = func() (MemoryStatus, error) {
		if memFail {
			return MemoryStatus{}, errors.New("transient memory error")
		}
		return MemoryStatus{Total: 16 << 30, Used: 4 << 30}, nil
	}

	c := NewCollector(ProcessWatchOptions{})
	c.skipTUIUnused = true
	snap1, _ := c.collectFull()
	if !c.lastHWAt.IsZero() {
		t.Fatalf("lastHWAt = %v after memory failure, want zero so next call retries", c.lastHWAt)
	}
	if snap1.Hardware.TotalRAM != "0 B" {
		t.Fatalf("first TotalRAM = %q, want 0 B on initial failure", snap1.Hardware.TotalRAM)
	}

	memFail = false
	snap2, _ := c.collectFull()
	if snap2.Hardware.TotalRAM != humanBytes(16<<30) {
		t.Fatalf("recovered TotalRAM = %q, want %q", snap2.Hardware.TotalRAM, humanBytes(16<<30))
	}
	if c.lastHWAt.IsZero() {
		t.Fatalf("lastHWAt stayed zero after recovery")
	}

	// Simulate TTL expiration followed by a transient memory failure:
	// the previously valid TotalRAM must not be overwritten with "0 B".
	c.lastHWAt = time.Now().Add(-15 * time.Minute)
	memFail = true
	snap3, _ := c.collectFull()
	if snap3.Hardware.TotalRAM != humanBytes(16<<30) {
		t.Fatalf("transient failure overwrote TotalRAM = %q, want preserved %q", snap3.Hardware.TotalRAM, humanBytes(16<<30))
	}
}
