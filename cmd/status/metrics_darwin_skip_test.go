//go:build darwin

package main

import (
	"context"
	"errors"
	"slices"
	"sync/atomic"
	"testing"

	"github.com/shirou/gopsutil/v4/disk"
	"github.com/shirou/gopsutil/v4/host"
	gopsutilnet "github.com/shirou/gopsutil/v4/net"
)

func TestSkipTUIUnusedDoesNotAlterJSON(t *testing.T) {
	origRunCmd := runCmd
	origOSVer := readOSProductVersionFunc
	origCommandExists := commandExists
	origPartitions := diskPartitionsFunc
	origUsage := diskUsageFunc
	origIOCounters := ioCountersFunc
	origCPU := collectCPUFunc
	origMemory := collectMemoryFunc
	origProcesses := collectProcessesFunc
	origHostInfo := collectHostInfoFunc
	t.Cleanup(func() {
		runCmd = origRunCmd
		readOSProductVersionFunc = origOSVer
		commandExists = origCommandExists
		diskPartitionsFunc = origPartitions
		diskUsageFunc = origUsage
		ioCountersFunc = origIOCounters
		collectCPUFunc = origCPU
		collectMemoryFunc = origMemory
		collectProcessesFunc = origProcesses
		collectHostInfoFunc = origHostInfo
	})

	readOSProductVersionFunc = func() (string, error) { return "26.2", nil }
	var btCalls atomic.Int32
	runCmd = func(_ context.Context, name string, args ...string) (string, error) {
		if name == "system_profiler" {
			if slices.Contains(args, "SPBluetoothDataType") {
				btCalls.Add(1)
				if !slices.Contains(args, "-json") {
					return "Bluetooth:\n", nil
				}
			}
			if slices.Contains(args, "-json") {
				return `{"SPHardwareDataType":[{"machine_name":"MacBook Air","chip_type":"Apple M4"}],"SPDisplaysDataType":[{"_name":"Apple M4","_spdisplays_ndrvs":[]},{"_name":"Apple M4","spdisplays_ndrvs":[{"_spdisplays_resolution":"1440 x 932 @ 60.00Hz"}]}]}`, nil
			}
		}
		return "", errors.New("not mocked")
	}
	commandExists = func(name string) bool { return name == "system_profiler" }
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{{Device: "/dev/disk3s1", Mountpoint: "/", Fstype: "apfs"}}, nil
	}
	diskUsageFunc = func(string) (*disk.UsageStat, error) {
		return &disk.UsageStat{Total: 2 << 30, Used: 1 << 30, Free: 1 << 30, UsedPercent: 50}, nil
	}
	ioCountersFunc = func(bool) ([]gopsutilnet.IOCountersStat, error) {
		return []gopsutilnet.IOCountersStat{{Name: "en0"}}, nil
	}
	collectCPUFunc = func() (CPUStatus, error) { return CPUStatus{LogicalCPU: 4}, nil }
	collectMemoryFunc = func() (MemoryStatus, error) { return MemoryStatus{Total: 8 << 30}, nil }
	collectProcessesFunc = func(processNameNeeds) (processSample, error) { return processSample{}, nil }
	var counted []bool
	collectHostInfoFunc = func(countProcs bool) *host.InfoStat {
		counted = append(counted, countProcs)
		if !countProcs {
			return &host.InfoStat{}
		}
		return &host.InfoStat{Procs: 42}
	}

	tuiCollector := NewCollector(ProcessWatchOptions{})
	tuiCollector.skipTUIUnused = true
	tuiMetrics, _ := tuiCollector.Collect()
	if btCalls.Load() != 0 {
		t.Fatalf("skipTUIUnused collector still queried SPBluetoothDataType (%d calls)", btCalls.Load())
	}
	if slices.Contains(counted, true) {
		t.Fatalf("skipTUIUnused collector still counted processes: %v", counted)
	}
	if tuiMetrics.Procs != 0 {
		t.Fatalf("skipTUIUnused Procs = %d, want 0", tuiMetrics.Procs)
	}

	counted = nil
	jsonCollector := NewCollector(ProcessWatchOptions{})
	jsonMetrics, _ := jsonCollector.Collect()
	if btCalls.Load() == 0 {
		t.Fatal("JSON collector expected SPBluetoothDataType call")
	}
	if len(counted) == 0 || slices.Contains(counted, false) || jsonMetrics.Procs != 42 {
		t.Fatalf("JSON collector countProcs calls %v, Procs = %d; want every call counting and 42", counted, jsonMetrics.Procs)
	}
}
