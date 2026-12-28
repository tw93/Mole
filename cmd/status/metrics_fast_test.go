package main

import (
	"context"
	"encoding/json"
	"errors"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/shirou/gopsutil/v4/disk"
	gopsutilnet "github.com/shirou/gopsutil/v4/net"
)

func TestDesktopPowerRefreshKeepsRegistryFallback(t *testing.T) {
	thermal := parseAppleSmartBatteryThermal(`"BatteryInstalled" = No
"PowerTelemetryData" = {"SystemPowerIn"=0,"SystemVoltageIn"=12000,"SystemCurrentIn"=2000}`)
	c := &Collector{hasEnrichment: true, enrichment: snapshotEnrichment{thermal: thermal}}
	for _, tc := range []struct{ live, want float64 }{
		{44.819445, 44.819445}, {58.125, 58.125}, {0, 24}, {35.75, 35.75},
	} {
		c.readDesktopPower = func() float64 { return tc.live }
		var snapshot MetricsSnapshot
		c.applyEnrichment(&snapshot, false)
		if got := snapshot.Thermal.SystemPower; got != tc.want {
			t.Errorf("sample %v W: got %v W, want %v W", tc.live, got, tc.want)
		}
	}
}

func TestPowerRefreshPreservesReportedAndBatteryReadings(t *testing.T) {
	for _, tc := range []struct {
		battery, telemetry string
		want               float64
	}{
		{`"BatteryInstalled" = No`, `"SystemPowerIn"=19967`, 19.967},
		{`"BatteryInstalled" = Yes`, `"SystemVoltageIn"=12000,"SystemCurrentIn"=2000`, 24},
		{"", `"SystemVoltageIn"=12000,"SystemCurrentIn"=2000`, 24},
	} {
		thermal := parseAppleSmartBatteryThermal(tc.battery + "\n" + `"PowerTelemetryData" = {` + tc.telemetry + "}")
		c := &Collector{
			hasEnrichment: true, enrichment: snapshotEnrichment{thermal: thermal},
			readDesktopPower: func() float64 { return 90 },
		}
		var snapshot MetricsSnapshot
		c.applyEnrichment(&snapshot, false)
		if got := snapshot.Thermal.SystemPower; got != tc.want {
			t.Errorf("battery %q, telemetry %q: got %v W, want %v W", tc.battery, tc.telemetry, got, tc.want)
		}
	}
}

func TestApplyFansKeepsProfilerSpeedWithoutSMCFans(t *testing.T) {
	for _, tc := range []struct {
		name                 string
		count, rpm           int
		wantCount, wantSpeed int
	}{
		{"SMC wins", 2, 2487, 2, 2487},
		{"stopped fans", 2, 0, 2, 0},
		{"no SMC fan data", 0, 0, 0, 1800},
	} {
		c := &Collector{readFans: func() (int, int) { return tc.count, tc.rpm }}
		thermal := ThermalStatus{FanSpeed: 1800}
		c.applyFans(&thermal)
		if thermal.FanCount != tc.wantCount || thermal.FanSpeed != tc.wantSpeed {
			t.Errorf("%s: got %d fans at %d RPM, want %d at %d",
				tc.name, thermal.FanCount, thermal.FanSpeed, tc.wantCount, tc.wantSpeed)
		}
	}
}

func TestCollectFastAvoidsExternalCommands(t *testing.T) {
	origRunCmd := runCmd
	origCommandExists := commandExists
	origPartitions := diskPartitionsFunc
	origUsage := diskUsageFunc
	origIOCounters := ioCountersFunc
	t.Cleanup(func() {
		runCmd = origRunCmd
		commandExists = origCommandExists
		diskPartitionsFunc = origPartitions
		diskUsageFunc = origUsage
		ioCountersFunc = origIOCounters
	})

	var externalCalls atomic.Int32
	runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
		externalCalls.Add(1)
		return "", errors.New("unexpected command")
	}
	commandExists = func(name string) bool {
		externalCalls.Add(1)
		return false
	}
	diskPartitionsFunc = func(all bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{
			{Device: "/dev/disk3s1s1", Mountpoint: "/", Fstype: "apfs"},
		}, nil
	}
	diskUsageFunc = func(path string) (*disk.UsageStat, error) {
		return &disk.UsageStat{
			Path:        path,
			Fstype:      "apfs",
			Total:       2 * 1024 * 1024 * 1024,
			Free:        1024 * 1024 * 1024,
			Used:        1024 * 1024 * 1024,
			UsedPercent: 50,
		}, nil
	}
	ioCountersFunc = func(bool) ([]gopsutilnet.IOCountersStat, error) {
		return []gopsutilnet.IOCountersStat{
			{Name: "en0", BytesRecv: 1024, BytesSent: 2048},
		}, nil
	}

	collector := NewCollector(ProcessWatchOptions{})
	if _, err := collector.CollectFast(); err != nil {
		t.Fatalf("CollectFast() error = %v", err)
	}
	if externalCalls.Load() != 0 {
		t.Fatalf("CollectFast() made %d external command calls", externalCalls.Load())
	}
}

func TestCollectProcessesKeepsLiveProcessesWithCachedEnrichment(t *testing.T) {
	origPartitions := diskPartitionsFunc
	origUsage := diskUsageFunc
	origIOCounters := ioCountersFunc
	origCollectProcesses := collectProcessesFunc
	t.Cleanup(func() {
		diskPartitionsFunc = origPartitions
		diskUsageFunc = origUsage
		ioCountersFunc = origIOCounters
		collectProcessesFunc = origCollectProcesses
	})

	diskPartitionsFunc = func(all bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{
			{Device: "/dev/disk3s1s1", Mountpoint: "/", Fstype: "apfs"},
		}, nil
	}
	diskUsageFunc = func(path string) (*disk.UsageStat, error) {
		return &disk.UsageStat{
			Path:        path,
			Fstype:      "apfs",
			Total:       2 * 1024 * 1024 * 1024,
			Free:        1024 * 1024 * 1024,
			Used:        1024 * 1024 * 1024,
			UsedPercent: 50,
		}, nil
	}
	ioCountersFunc = func(bool) ([]gopsutilnet.IOCountersStat, error) {
		return []gopsutilnet.IOCountersStat{{Name: "en0", BytesRecv: 1024, BytesSent: 2048}}, nil
	}
	collectProcessesFunc = func(processNameNeeds) (processSample, error) {
		return processSample{processes: []ProcessInfo{
			{PID: 200, PPID: 1, Name: "new-hot-process", Command: "/usr/bin/new-hot-process", CPU: 240, Memory: 1.5},
			{PID: 201, PPID: 200, State: "Z+", Name: "defunct-child", Command: "defunct-child"},
		}, parentsAvailable: true}, nil
	}

	collector := NewCollector(ProcessWatchOptions{Enabled: true, CPUThreshold: 50})
	cachedZombieCount := 7
	cachedParentsComplete := true
	cached := MetricsSnapshot{
		CollectedAt: time.Now(),
		TopProcesses: []ProcessInfo{
			{PID: 100, Name: "old-process", CPU: 10},
		},
		ZombieCount: &cachedZombieCount,
		ZombieParents: []ZombieParent{
			{PID: 100, Name: "old-process", Count: 7},
		},
		ZombieParentsComplete: &cachedParentsComplete,
		ProcessAlerts: []ProcessAlert{
			{PID: 100, Name: "old-process", Status: "active"},
		},
	}
	collector.hasEnrichment = true
	collector.enrichment = snapshotEnrichment{hardware: HardwareInfo{Model: "MacBook Pro"}, trashSize: 99}
	collector.cacheProcessEnrichment(cached)

	snapshot, err := collector.CollectProcesses()
	if err != nil {
		t.Fatalf("CollectProcesses() error = %v", err)
	}

	if snapshot.Hardware.Model != "MacBook Pro" || snapshot.TrashSize != 99 {
		t.Fatalf("expected cached enrichment to be preserved, got hardware=%#v trash=%d", snapshot.Hardware, snapshot.TrashSize)
	}
	if len(snapshot.TopProcesses) < 1 || snapshot.TopProcesses[0].Name != "new-hot-process" {
		t.Fatalf("expected live top process data, got %#v", snapshot.TopProcesses)
	}
	if len(snapshot.ProcessAlerts) != 1 || snapshot.ProcessAlerts[0].Name != "new-hot-process" {
		t.Fatalf("expected live process alert data, got %#v", snapshot.ProcessAlerts)
	}
	if snapshot.ZombieCount == nil || *snapshot.ZombieCount != 1 || len(snapshot.ZombieParents) != 1 || snapshot.ZombieParents[0].PID != 200 {
		t.Fatalf("expected live zombie summary, got count=%v parents=%#v", snapshot.ZombieCount, snapshot.ZombieParents)
	}
	if snapshot.ZombieParentsComplete == nil || !*snapshot.ZombieParentsComplete {
		t.Fatalf("expected complete live parent attribution, got %v", snapshot.ZombieParentsComplete)
	}
	if snapshot.ProcessCollectedAt == nil || snapshot.ProcessStale == nil || *snapshot.ProcessStale {
		t.Fatalf("live process freshness = collected_at %v stale %v", snapshot.ProcessCollectedAt, snapshot.ProcessStale)
	}
	processCollectedAt := *snapshot.ProcessCollectedAt

	fastSnapshot, err := collector.CollectFast()
	if err != nil {
		t.Fatalf("CollectFast() error = %v", err)
	}
	if fastSnapshot.ZombieCount == nil || *fastSnapshot.ZombieCount != 1 ||
		len(fastSnapshot.ZombieParents) != 1 || fastSnapshot.ZombieParents[0].PID != 200 {
		t.Fatalf("fast refresh restored stale zombies: count=%v parents=%#v", fastSnapshot.ZombieCount, fastSnapshot.ZombieParents)
	}
	if fastSnapshot.ProcessCollectedAt == nil || !fastSnapshot.ProcessCollectedAt.Equal(processCollectedAt) ||
		fastSnapshot.ProcessStale == nil || !*fastSnapshot.ProcessStale {
		t.Fatalf("cached process freshness = collected_at %v stale %v", fastSnapshot.ProcessCollectedAt, fastSnapshot.ProcessStale)
	}
}

// The five busiest processes are small here; an idle one holds the memory.
func TestMemoryDiagnosisNamesAnIdleProcess(t *testing.T) {
	origCollectProcesses := collectProcessesFunc
	t.Cleanup(func() { collectProcessesFunc = origCollectProcesses })
	procs := []ProcessInfo{{PID: 10, Name: "com.docker.vm", Memory: 45}}
	for i := range topProcessLimit {
		procs = append(procs, ProcessInfo{PID: 20 + i, Name: "WindowServer", CPU: 20, Memory: 0.6})
	}
	collectProcessesFunc = func(needs processNameNeeds) (processSample, error) {
		if !needs.topMemory {
			t.Error("the sample was not asked to name the largest memory user")
		}
		return processSample{processes: procs, parentsAvailable: true}, nil
	}

	collector := &Collector{enrichment: snapshotEnrichment{memoryPressure: "warn"}, hasEnrichment: true}
	snapshot, err := collector.CollectProcesses()
	if err != nil {
		t.Fatalf("CollectProcesses() error = %v", err)
	}
	snapshot.CPU.Usage = 10 // The test machine may be busy.
	if got := statusDiagnosisLine(snapshot); got != "com.docker.vm memory pressure" {
		t.Fatalf("statusDiagnosisLine() = %q, want the process holding 45%% of memory", got)
	}

	var next MetricsSnapshot
	collector.applyEnrichment(&next, false)
	if next.topMemoryProcess.PID != 10 {
		t.Fatalf("a refresh without a new sample lost the largest memory user: %#v", next.topMemoryProcess)
	}
}

func TestSlowEnrichmentDoesNotReplaceLatestProcessSummary(t *testing.T) {
	collector := NewCollector(ProcessWatchOptions{})
	measured := 3
	complete := true
	collector.cacheProcessEnrichment(MetricsSnapshot{
		CollectedAt: time.Now(),
		ZombieCount: &measured,
		ZombieParents: []ZombieParent{
			{PID: 42, Name: "Chrome", Count: 3},
		},
		ZombieParentsComplete: &complete,
	})

	collector.hasEnrichment = true
	collector.enrichment = snapshotEnrichment{hardware: HardwareInfo{Model: "newer enrichment"}}
	var snapshot MetricsSnapshot
	collector.applyEnrichment(&snapshot, false)

	if snapshot.ZombieCount == nil || *snapshot.ZombieCount != 3 {
		t.Fatalf("latest measured zombie count was not preserved: %v", snapshot.ZombieCount)
	}
	if len(snapshot.ZombieParents) != 1 || snapshot.ZombieParents[0].PID != 42 {
		t.Fatalf("latest measured zombie parents were not preserved: %#v", snapshot.ZombieParents)
	}
	if snapshot.ZombieParentsComplete == nil || !*snapshot.ZombieParentsComplete {
		t.Fatalf("latest parent completeness was not preserved: %v", snapshot.ZombieParentsComplete)
	}
}

func TestCachedProcessSummaryKeepsOwnTimestampAndIsMarkedStale(t *testing.T) {
	collector := NewCollector(ProcessWatchOptions{})
	sampledAt := time.Date(2026, time.August, 29, 12, 30, 0, 0, time.UTC)
	count := 2
	complete := true
	collector.cacheProcessEnrichment(MetricsSnapshot{
		CollectedAt:           sampledAt,
		ZombieCount:           &count,
		ZombieParentsComplete: &complete,
	})

	next := MetricsSnapshot{CollectedAt: sampledAt.Add(5 * time.Minute)}
	collector.applyEnrichment(&next, false)
	payload, err := json.Marshal(next)
	if err != nil {
		t.Fatalf("json.Marshal() error = %v", err)
	}
	wantTime, _ := json.Marshal(sampledAt)
	if !strings.Contains(string(payload), `"process_collected_at":`+string(wantTime)) {
		t.Fatalf("cached process timestamp missing from snapshot: %s", payload)
	}
	if !strings.Contains(string(payload), `"process_stale":true`) {
		t.Fatalf("cached process summary was not marked stale: %s", payload)
	}
}

func TestCollectFullKeepsCachedProcessSummaryWhenProcessCollectionFails(t *testing.T) {
	origCollectProcesses := collectProcessesFunc
	t.Cleanup(func() {
		collectProcessesFunc = origCollectProcesses
	})
	collectProcessesFunc = func(processNameNeeds) (processSample, error) {
		return processSample{}, errors.New("transient process collection failure")
	}

	collector := NewCollector(ProcessWatchOptions{})
	sampledAt := time.Date(2026, time.August, 29, 14, 0, 0, 0, time.UTC)
	count := 2
	complete := true
	collector.cacheProcessEnrichment(MetricsSnapshot{
		CollectedAt: sampledAt,
		TopProcesses: []ProcessInfo{
			{PID: 42, Name: "cached-process", CPU: 12},
		},
		ZombieCount: &count,
		ZombieParents: []ZombieParent{
			{PID: 42, Name: "cached-process", Count: 2},
		},
		ZombieParentsComplete: &complete,
	})

	snapshot, err := collector.Collect()
	if err == nil {
		t.Fatal("Collect() error = nil, want process collection failure")
	}
	if len(snapshot.TopProcesses) != 1 || snapshot.TopProcesses[0].Name != "cached-process" {
		t.Fatalf("cached top processes were not preserved: %#v", snapshot.TopProcesses)
	}
	if snapshot.ZombieCount == nil || *snapshot.ZombieCount != 2 ||
		len(snapshot.ZombieParents) != 1 || snapshot.ZombieParents[0].PID != 42 {
		t.Fatalf("cached zombie summary was not preserved: count=%v parents=%#v", snapshot.ZombieCount, snapshot.ZombieParents)
	}
	if snapshot.ProcessCollectedAt == nil || !snapshot.ProcessCollectedAt.Equal(sampledAt) ||
		snapshot.ProcessStale == nil || !*snapshot.ProcessStale {
		t.Fatalf("cached process freshness = collected_at %v stale %v", snapshot.ProcessCollectedAt, snapshot.ProcessStale)
	}
}

func TestFullCollectionPublishesIndependentEnrichment(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("memory pressure is a macOS probe")
	}
	for _, failure := range []string{"error", "panic"} {
		t.Run(failure, func(t *testing.T) {
			t.Setenv("HOME", t.TempDir())
			origRunCmd, origCommandExists := runCmd, commandExists
			origPartitions, origUsage := diskPartitionsFunc, diskUsageFunc
			origProcesses := collectProcessesFunc
			origPressure := readMemoryPressureLevelFunc
			t.Cleanup(func() {
				runCmd, commandExists = origRunCmd, origCommandExists
				diskPartitionsFunc, diskUsageFunc = origPartitions, origUsage
				collectProcessesFunc = origProcesses
				readMemoryPressureLevelFunc = origPressure
			})

			level, total, failDisk := "1", uint64(2<<30), false
			readMemoryPressureLevelFunc = func() (string, error) {
				return level, nil
			}
			runCmd = func(_ context.Context, name string, args ...string) (string, error) {
				if name == "/usr/sbin/sysctl" && strings.Join(args, " ") == "-n kern.memorystatus_vm_pressure_level" {
					return level + "\n", nil
				}
				return "", errors.New("optional metric unavailable")
			}
			commandExists = func(string) bool { return false }
			diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
				if failDisk {
					if failure == "panic" {
						panic("disk probe failed")
					}
					return nil, errors.New("disk probe failed")
				}
				return []disk.PartitionStat{{Device: "/dev/disk3s1", Mountpoint: "/", Fstype: "apfs"}}, nil
			}
			diskUsageFunc = func(string) (*disk.UsageStat, error) {
				return &disk.UsageStat{Total: total, Used: total / 2, Free: total / 2, UsedPercent: 50}, nil
			}
			collectProcessesFunc = func(processNameNeeds) (processSample, error) {
				return processSample{parentsAvailable: true}, nil
			}
			assertMetrics := func(snapshot MetricsSnapshot, wantPressure string, wantTotal uint64) {
				t.Helper()
				if snapshot.Memory.Pressure != wantPressure || len(snapshot.Disks) != 1 || snapshot.Disks[0].Total != wantTotal {
					t.Fatalf("pressure=%q disks=%+v, want %q and %d bytes", snapshot.Memory.Pressure, snapshot.Disks, wantPressure, wantTotal)
				}
			}

			collector := NewCollector(ProcessWatchOptions{})
			first, err := collector.Collect()
			if err != nil {
				t.Fatal(err)
			}
			assertMetrics(first, "normal", 2<<30)
			// Published slices must not share ownership with the cache.
			first.Disks[0].Total = 1

			level, failDisk = "2", true
			for _, collect := range []func() (MetricsSnapshot, error){collector.Collect, collector.CollectProcesses, collector.CollectFast} {
				snapshot, err := collect()
				if err == nil || !strings.Contains(err.Error(), "disk probe failed") {
					t.Fatalf("disk failure lost: %v", err)
				}
				assertMetrics(snapshot, "warn", 2<<30)
			}

			level, total, failDisk = "1", 4<<30, false
			for _, collect := range []func() (MetricsSnapshot, error){collector.Collect, collector.CollectProcesses, collector.CollectFast} {
				snapshot, err := collect()
				if err != nil {
					t.Fatal(err)
				}
				assertMetrics(snapshot, "normal", 4<<30)
			}
		})
	}
}

func TestSensorJSONAfterUnavailableDesktopPower(t *testing.T) {
	thermal := parseAppleSmartBatteryThermal(`"BatteryInstalled" = No`)
	probes := 0
	c := &Collector{
		hasEnrichment:    true,
		enrichment:       snapshotEnrichment{thermal: thermal},
		readDesktopPower: func() float64 { probes++; return 0 },
	}
	for _, tc := range []struct {
		readings []SensorReading
		want     string
	}{
		{nil, "null"},
		{[]SensorReading{}, "[]"},
		{[]SensorReading{{Label: "Fan", Unit: "rpm", Value: 0}}, "zero"},
	} {
		c.enrichment.sensors = tc.readings
		var snapshot MetricsSnapshot
		c.applyEnrichment(&snapshot, false)
		data, err := json.Marshal(snapshot)
		if err != nil {
			t.Fatal(err)
		}
		var wire struct {
			Sensors json.RawMessage `json:"sensors"`
			Thermal struct {
				SystemPower json.RawMessage `json:"system_power"`
			} `json:"thermal"`
		}
		if err := json.Unmarshal(data, &wire); err != nil {
			t.Fatal(err)
		}
		if string(wire.Thermal.SystemPower) != "0" {
			t.Fatalf("unavailable power without a registry fallback: %s", wire.Thermal.SystemPower)
		}
		if tc.want == "zero" {
			var values []struct {
				Value *float64 `json:"value"`
			}
			if err := json.Unmarshal(wire.Sensors, &values); err != nil || len(values) != 1 || values[0].Value == nil || *values[0].Value != 0 {
				t.Fatalf("measured zero missing from %s: %v", wire.Sensors, err)
			}
		} else if string(wire.Sensors) != tc.want {
			t.Fatalf("sensors = %s, want %s", wire.Sensors, tc.want)
		}
	}
	if probes != 3 {
		t.Fatalf("desktop power probes = %d, want 3", probes)
	}
}
