package main

import (
	"context"
	"encoding/binary"
	"fmt"
	"math"
	"os"
	"os/exec"
	"strconv"
	"testing"
	"time"

	"github.com/ebitengine/purego"
)

// The C expressions ps uses for pcpu and pmem, printed with %.1f and parsed
// back, must equal what the native reader computes for the same inputs.
func TestPSPercentsMatchPSFormulas(t *testing.T) {
	for usage := range int64(20000) {
		want, _ := strconv.ParseFloat(fmt.Sprintf("%.1f", float64(usage)*100.0/1000.0), 64)
		if got := psPercentCPU(usage); got != want {
			t.Fatalf("psPercentCPU(%d) = %v, want %v", usage, got, want)
		}
	}
	const memsize = 48 << 30
	for resident := uint64(0); resident < memsize; resident += 7919 * 4096 {
		want, _ := strconv.ParseFloat(fmt.Sprintf("%.1f", 100.0*(float64(float32(resident))/float64(memsize))), 64)
		if got := psPercentMemory(resident, memsize); got != want {
			t.Fatalf("psPercentMemory(%d) = %v, want %v", resident, got, want)
		}
	}
}

// A native sample is the table ps -Aceo prints. An idle child is stable
// enough to compare exactly; every other process can move between the two
// reads, so only its parent and name are compared.
func TestNativeProcessSampleMatchesPS(t *testing.T) {
	child := exec.Command("/bin/sleep", "30")
	if err := child.Start(); err != nil {
		t.Fatalf("start child: %v", err)
	}
	t.Cleanup(func() { _ = child.Process.Kill(); _ = child.Wait() })

	// The child's startup CPU can still decay by more than the tolerance
	// between the native and ps reads. Let ps see the startup cost first,
	// then wait until even a drop to zero fits the comparison below.
	const cpuTolerance = 0.5
	deadline := time.Now().Add(5 * time.Second)
	for {
		time.Sleep(300 * time.Millisecond)
		rows, err := runPSForPIDs([]int{child.Process.Pid})
		if err != nil || len(rows) != 1 {
			t.Fatalf("ps for idle child: rows=%v, err=%v", rows, err)
		}
		if rows[0].CPU <= cpuTolerance {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("idle child CPU did not settle: %.1f%%", rows[0].CPU)
		}
	}

	// Watching everything names every process, so names compare too.
	native, err := collectNativeProcesses(processNameNeeds{top: topProcessLimit, watch: true, watchThreshold: 0})
	if err != nil {
		t.Fatalf("collectNativeProcesses() error = %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	out, err := runCmd(ctx, "ps", "-Aceo", "pid=,ppid=,state=,pcpu=,pmem=,rss=,comm=")
	if err != nil {
		t.Fatalf("ps error = %v", err)
	}
	reference, err := parseProcessOutputStrict(out)
	if err != nil {
		t.Fatalf("parse ps: %v", err)
	}

	byPID := make(map[int]ProcessInfo, len(native.processes))
	for _, proc := range native.processes {
		byPID[proc.PID] = proc
	}
	common, differ := 0, 0
	for _, want := range reference {
		got, ok := byPID[want.PID]
		if !ok {
			continue
		}
		common++
		if want.PID == child.Process.Pid {
			// State feeds only zombie detection and a native row is never a
			// zombie; CPU is a decaying average that moves between reads.
			if got.PPID != want.PPID || got.Name != want.Name || got.Command != want.Command ||
				got.Memory != want.Memory || got.MemoryBytes != want.MemoryBytes || math.Abs(got.CPU-want.CPU) > cpuTolerance {
				t.Errorf("idle child: native %#v != ps %#v", got, want)
			}
		}
		// A process mid-exec or mid-exit can make one of the two ps runs fall
		// back to "(comm)"; anything else would be a real difference.
		if got.PPID != want.PPID || got.Command != want.Command {
			differ++
			t.Logf("pid %d: native (%d, %q), ps (%d, %q)", want.PID, got.PPID, got.Command, want.PPID, want.Command)
		}
	}
	if _, ok := byPID[child.Process.Pid]; !ok {
		t.Fatal("native sample missed the child process")
	}
	if common < len(reference)*95/100 {
		t.Fatalf("native sample shares %d of ps's %d processes", common, len(reference))
	}
	if differ > common/100 {
		t.Fatalf("%d of %d shared processes differ in parent or name", differ, common)
	}
}

// The process time can stop changing before the last burst appears in
// pth_cpu_usage. Two close samples can both see zero before the update.
func TestReadOwnRechecksZeroBeforeSkippingThreads(t *testing.T) {
	r := &libprocReader{memsize: 1 << 30}
	var usage uint32
	var walked bool
	cpuTime := uint64(123)
	r.pidInfoFn = purego.NewCallback(func(_, flavor, _, _, size uintptr) uintptr {
		switch flavor {
		case procPIDTaskAllInfo:
			binary.LittleEndian.PutUint64(r.info[taskAllInfoUserTimeOff:], cpuTime)
		case procPIDListThreads:
			walked = true
			return 8 // one thread
		case procPIDThreadInfo:
			binary.LittleEndian.PutUint32(r.thread[threadInfoCPUUsageOff:], usage)
		}
		return size
	})

	start := time.Now()
	check := func(at time.Duration, wantCPU float64, wantWalk bool) {
		t.Helper()
		r.beginSample()
		r.sampleAt = start.Add(at)
		walked = false
		row, ok := r.readOwn(42)
		if !ok || row.CPU != wantCPU || walked != wantWalk {
			t.Fatalf("at %v: CPU = %g, walked = %t, ok = %t, want %g, %t", at, row.CPU, walked, ok, wantCPU, wantWalk)
		}
	}
	check(0, 0, true)
	check(75*time.Millisecond, 0, true)
	usage = 75
	check(150*time.Millisecond, 7.5, true)

	usage = 0
	check(processWatchInterval, 0, true)
	check(2*processWatchInterval-time.Nanosecond, 0, true)
	check(2*processWatchInterval, 0, true)
	check(3*processWatchInterval, 0, false)
	cpuTime++
	usage = 50
	check(4*processWatchInterval, 5, true)
}

// A process skipped as idle must be one whose threads still sum to zero, or
// the skip would show 0.0% for a process ps shows as busy. This walks every
// skipped process anyway and compares.
func TestIdleProcessSkipMatchesThreadWalk(t *testing.T) {
	syms := libprocFuncs()
	if syms.pidInfo == 0 {
		t.Skip("libproc unavailable")
	}
	r := &libprocReader{listAllPIDs: syms.listAllPIDs, pidInfoFn: syms.pidInfo}
	r.memsize, _ = physicalMemoryBytes()
	var skipped int
	for sample := range 3 {
		if sample > 0 {
			time.Sleep(time.Second)
		}
		r.beginSample()
		pids, err := r.listPIDs()
		if err != nil {
			t.Fatalf("listPIDs() error = %v", err)
		}
		for _, pid := range pids {
			info := r.info[:]
			if pid <= 0 || r.pidInfo(pid, procPIDTaskAllInfo, 0, info) != len(info) {
				continue
			}
			next, skip := r.idleCandidate(pid, idleKey(info))
			threadCount := int(int32(binary.LittleEndian.Uint32(info[taskAllInfoThreadNumOff:])))
			usage, ok := r.cpuUsage(pid, threadCount)
			if !ok {
				continue
			}
			if skip {
				skipped++
				if usage != 0 {
					t.Errorf("pid %d would be skipped as idle, but its threads sum to %d", pid, usage)
				}
			}
			if usage == 0 {
				r.idleNext[pid] = next
			}
		}
	}
	if skipped == 0 {
		t.Fatal("no process was idle across samples; the skip never applies")
	}
}

// ps can report a burst one sample after the coalition's CPU time settles.
func TestIdleOtherRechecksZeroBeforeReuse(t *testing.T) {
	r := &libprocReader{}
	id, cpuTime := uint64(7), uint64(123)
	r.pidInfoFn = purego.NewCallback(func(_, flavor, _, _, size uintptr) uintptr {
		if flavor != procPIDCoalitionInfo {
			return 0
		}
		binary.LittleEndian.PutUint64(r.coal[:], id)
		return size
	})
	r.coalitionUsageFn = purego.NewCallback(func(_, _, _ uintptr) uintptr {
		binary.LittleEndian.PutUint64(r.usage[coalitionUsageCPUOff:], cpuTime)
		return 0
	})

	start := time.Now()
	check := func(at time.Duration, psCPU float64, wantReuse bool) {
		t.Helper()
		r.beginSample()
		r.sampleAt = start.Add(at)
		row, reused := r.idleOther(42)
		if !reused {
			row = psRow(42, 1, "S", psCPU, 0, "worker")
		}
		if reused != wantReuse || row.PID != 42 || row.CPU != psCPU {
			t.Fatalf("at %v: pid %d, CPU %.1f%%, reused %t; want pid 42, CPU %.1f%%, reused %t", at, row.PID, row.CPU, reused, psCPU, wantReuse)
		}
		r.keepIdleOthers([]ProcessInfo{row})
	}

	check(0, 0, false)
	check(processWatchInterval, 0.2, false)
	check(2*processWatchInterval, 0, false)
	check(3*processWatchInterval-time.Nanosecond, 0, false)
	check(3*processWatchInterval, 0, false)
	check(4*processWatchInterval, 0, true)
	check(5*processWatchInterval, 0, true)
	cpuTime++
	check(6*processWatchInterval, 0, false)
	check(7*processWatchInterval, 0, false)
	id++
	check(8*processWatchInterval, 0, false)
	check(9*processWatchInterval, 0.2, false)
}

// A reused row of another user's process must be the row ps would print now.
// ps runs over every reused process anyway; where the coalition's CPU time is
// still unchanged after ps returns, nothing ran in between, so ps must print
// zero pcpu as the reused row says. MOLE_TEST_REUSE_SAMPLES runs it longer.
func TestIdleOtherReuseMatchesPS(t *testing.T) {
	syms := libprocFuncs()
	if syms.pidInfo == 0 || syms.coalitionUsage == 0 {
		t.Skip("libproc coalition usage unavailable")
	}
	r := &libprocReader{listAllPIDs: syms.listAllPIDs, pidInfoFn: syms.pidInfo, coalitionUsageFn: syms.coalitionUsage}
	r.memsize, _ = physicalMemoryBytes()
	samples := 3
	if n, err := strconv.Atoi(os.Getenv("MOLE_TEST_REUSE_SAMPLES")); err == nil && n > samples {
		samples = n
	}
	var reused, checked int
	for sample := range samples {
		if sample > 0 {
			time.Sleep(time.Second)
		}
		r.beginSample()
		asked := make(map[int]bool)
		procs, err := assembleProcessSample(r, processNameNeeds{}, func(pids []int) ([]ProcessInfo, error) {
			for _, pid := range pids {
				asked[pid] = true
			}
			return runPSForPIDs(pids)
		})
		if err != nil {
			t.Fatalf("assembleProcessSample() error = %v", err)
		}
		// A row of another user's process that ps never read was reused.
		var pids []int
		for _, proc := range procs {
			if _, other := r.otherKeys[int32(proc.PID)]; other && !asked[proc.PID] {
				pids = append(pids, proc.PID)
			}
		}
		reused += len(pids)
		if len(pids) == 0 {
			continue
		}
		fresh, err := runPSForPIDs(pids)
		if err != nil {
			t.Fatalf("runPSForPIDs() error = %v", err)
		}
		clear(r.coalitionCPU)
		for _, row := range fresh {
			key, ok := r.coalitionKey(int32(row.PID))
			if !ok || key != r.otherKeys[int32(row.PID)] {
				continue // it ran since, or exited
			}
			checked++
			if row.CPU != 0 {
				t.Errorf("pid %d (%s) was reused at 0.0%% CPU, but ps prints %.1f%% with its coalition idle", row.PID, row.Name, row.CPU)
			}
		}
	}
	if checked == 0 {
		t.Fatalf("no reused row could be checked (%d reused); the reuse never applies", reused)
	}
	t.Logf("%d rows reused, %d checked against ps", reused, checked)
}
