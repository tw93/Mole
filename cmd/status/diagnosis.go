package main

import (
	"fmt"
	"strings"
)

func statusDiagnosisLine(m MetricsSnapshot) string {
	for _, disk := range m.Disks {
		if disk.SmartStatus == smartStatusFailing {
			return "SMART failing, back up now"
		}
	}
	if m.CPU.Usage > cpuHighThreshold {
		if processSnapshotFresh(m.ProcessStale) {
			if proc, ok := leadingCPUProcess(m.TopProcesses, 50); ok {
				return fmt.Sprintf("%s high CPU", shorten(proc.Name, 18))
			}
		}
		return "CPU load high"
	}
	if m.Memory.Pressure == "warn" || m.Memory.Pressure == "critical" || m.Memory.UsedPercent > memHighThreshold {
		if processSnapshotFresh(m.ProcessStale) {
			if proc, ok := leadingMemoryProcess(m.TopProcesses); ok && proc.Memory > 0 {
				return fmt.Sprintf("%s memory pressure", shorten(proc.Name, 18))
			}
		}
		return "Memory pressure high"
	}
	if disk, ok := rootDisk(m.Disks); ok && disk.UsedPercent > diskCritThreshold {
		free := uint64(0)
		if disk.Total > disk.Used {
			free = disk.Total - disk.Used
		}
		return fmt.Sprintf("Disk low, %s free", humanBytesShort(free))
	}
	for _, battery := range m.Batteries {
		if battery.Capacity > 0 && battery.Capacity < batteryCapWarn {
			return "Battery health low"
		}
		if battery.CycleCount > batteryCycleWarn {
			return "Battery cycles high"
		}
	}
	if totalIO := m.DiskIO.ReadRate + m.DiskIO.WriteRate; totalIO > ioHighThreshold {
		return "Disk I/O busy"
	}
	if strings.Contains(m.HealthScoreMsg, ":") {
		return m.HealthScoreMsg
	}
	return "All clear"
}

func leadingCPUProcess(procs []ProcessInfo, threshold float64) (ProcessInfo, bool) {
	var best ProcessInfo
	for i, proc := range procs {
		if i == 0 || proc.CPU > best.CPU {
			best = proc
		}
	}
	if best.CPU < threshold {
		return ProcessInfo{}, false
	}
	return best, true
}

func leadingMemoryProcess(procs []ProcessInfo) (ProcessInfo, bool) {
	var best ProcessInfo
	for i, proc := range procs {
		if i == 0 || proc.Memory > best.Memory {
			best = proc
		}
	}
	return best, len(procs) > 0
}

// Only the system drive can supply the cached hardware capacity.
func systemDisk(disks []DiskStatus) (DiskStatus, bool) {
	system := systemDriveMount()
	for _, disk := range disks {
		if strings.EqualFold(disk.Mount, system) {
			return disk, true
		}
	}
	return DiskStatus{}, false
}

// The live display can still fall back to another readable drive.
func rootDisk(disks []DiskStatus) (DiskStatus, bool) {
	if disk, ok := systemDisk(disks); ok {
		return disk, true
	}
	if len(disks) == 0 {
		return DiskStatus{}, false
	}
	return disks[0], true
}
