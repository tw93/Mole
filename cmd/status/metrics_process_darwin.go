package main

import (
	"context"
	"encoding/binary"
	"errors"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/ebitengine/purego"
	"golang.org/x/sys/unix"
)

// /bin/ps can read every process because it is setuid root, and it pays for
// that on every run: it walks every thread of every process through Mach
// ports, and it copies every process's arguments twice just to size the comm
// column. Root is only needed for other users' processes. Mole reads its own
// user's processes here, from the same kernel fields ps reads, and runs ps
// only for the rest plus the few processes whose names are shown or watched.
// The sample is the one ps -Aceo would print, at a fraction of the cost.

// <sys/proc_info.h>
const (
	procPIDTaskAllInfo   = 2  // PROC_PIDTASKALLINFO: proc_bsdinfo, then proc_taskinfo
	procPIDThreadInfo    = 5  // PROC_PIDTHREADINFO
	procPIDListThreads   = 6  // PROC_PIDLISTTHREADS
	procPIDTShortBSDInfo = 13 // PROC_PIDT_SHORTBSDINFO
	procPIDCoalitionInfo = 20 // PROC_PIDCOALITIONINFO, private: coalition ids by type

	sizeofProcTaskAllInfo  = 232
	sizeofProcThreadInfo   = 112
	sizeofProcBSDShortInfo = 64
	sizeofCoalitionInfo    = 40 // struct proc_pidcoalitioninfo
	// The kernel copies at most its own struct coalition_resource_usage
	// (about 300 bytes today); the buffer leaves room for it to grow.
	sizeofCoalitionUsage = 1024

	taskAllInfoPPIDOff      = 16  // pbsd.pbi_ppid
	taskAllInfoStartOff     = 120 // pbsd.pbi_start_tvsec, then pbi_start_tvusec
	taskAllInfoResidentOff  = 144 // ptinfo.pti_resident_size
	taskAllInfoUserTimeOff  = 152 // ptinfo.pti_total_user
	taskAllInfoSysTimeOff   = 160 // ptinfo.pti_total_system
	taskAllInfoThreadNumOff = 220 // ptinfo.pti_threadnum
	threadInfoCPUUsageOff   = 16  // pth_cpu_usage
	coalitionUsageCPUOff    = 24  // coalition_resource_usage.cpu_time

	thUsageScale = 1000 // TH_USAGE_SCALE, the unit of pth_cpu_usage
	procStatZomb = 5    // SZOMB
)

// The ps invocation for processes Mole cannot read itself. -p replaces -A:
// selection happens before ps reads a task, so ps only pays for these pids.
var psProcessColumns = []string{"-co", "pid=,ppid=,state=,pcpu=,pmem=,rss=,comm="}

type libprocSymbols struct {
	listAllPIDs, pidInfo uintptr
	// coalitionUsage is coalition_info_resource_usage, or 0 where the
	// system lacks it, which turns off reusing other users' rows.
	coalitionUsage uintptr
}

// libproc is bound once; the release build has CGO_ENABLED=0.
var libprocFuncs = sync.OnceValue(func() libprocSymbols {
	lib, err := purego.Dlopen("/usr/lib/libSystem.B.dylib", purego.RTLD_LAZY|purego.RTLD_LOCAL)
	if err != nil {
		return libprocSymbols{}
	}
	listAllPIDs, errList := purego.Dlsym(lib, "proc_listallpids")
	pidInfo, errInfo := purego.Dlsym(lib, "proc_pidinfo")
	if errList != nil || errInfo != nil {
		_ = purego.Dlclose(lib)
		return libprocSymbols{}
	}
	coalitionUsage, _ := purego.Dlsym(lib, "coalition_info_resource_usage")
	return libprocSymbols{listAllPIDs: listAllPIDs, pidInfo: pidInfo, coalitionUsage: coalitionUsage}
})

var physicalMemoryBytes = sync.OnceValues(func() (uint64, error) {
	return unix.SysctlUint64("hw.memsize")
})

// libprocReader keeps its buffers between samples, so a steady refresh does
// not allocate per process or per thread.
type libprocReader struct {
	mu               sync.Mutex
	listAllPIDs      uintptr
	pidInfoFn        uintptr
	coalitionUsageFn uintptr
	memsize          uint64
	// args is passed to purego.SyscallN as an existing slice, which keeps a
	// call free of allocation; a sample makes one per process and per thread.
	args    [5]uintptr
	pids    []int32
	threads []byte // thread ids, 8 bytes each
	info    [sizeofProcTaskAllInfo]byte
	thread  [sizeofProcThreadInfo]byte
	short   [sizeofProcBSDShortInfo]byte
	coal    [sizeofCoalitionInfo]byte
	usage   [sizeofCoalitionUsage]byte
	// idle holds the processes whose threads summed to zero usage in the
	// last sample, and idleNext collects them for the next one.
	idle, idleNext map[int32]idleSample
	sampleAt       time.Time
	// others holds other users' rows that ps printed at zero pcpu in the
	// last sample, with the CPU time of their coalition then; othersNext
	// collects them for the next sample.
	others, othersNext map[int32]idleOtherProcess
	// otherKeys and coalitionCPU are this sample's readings, taken before ps
	// runs, so a process that runs while ps reads it changes the next key.
	otherKeys    map[int32]coalitionCPU
	coalitionCPU map[uint64]uint64
}

// Every task belongs to one resource coalition, usually one per app or
// launchd job, and the kernel reports the CPU time a coalition has used to
// any user. ps needs root to read another user's process, so while that
// process's coalition has used no CPU, its last row is reused instead.
type coalitionCPU struct {
	id, cpuTime uint64
}

type idleOtherProcess struct {
	key       coalitionCPU
	row       ProcessInfo
	confirmAt time.Time // zero once confirmed
}

// idleProcess identifies one process and its cumulative CPU time.
type idleProcess struct {
	startSec, startUsec uint64
	cpuTime             uint64
}

// idleKey reads a process's identity and CPU time from its TASKALLINFO.
func idleKey(info []byte) idleProcess {
	return idleProcess{
		startSec:  binary.LittleEndian.Uint64(info[taskAllInfoStartOff:]),
		startUsec: binary.LittleEndian.Uint64(info[taskAllInfoStartOff+8:]),
		cpuTime: binary.LittleEndian.Uint64(info[taskAllInfoUserTimeOff:]) +
			binary.LittleEndian.Uint64(info[taskAllInfoSysTimeOff:]),
	}
}

type idleSample struct {
	key       idleProcess
	confirmAt time.Time // zero once confirmed
}

// Task and coalition CPU time can advance before thread usage reflects a
// burst. A zero needs a fresh reading at least one refresh interval later.
// Earlier samples must neither confirm it nor postpone the deadline.
func (r *libprocReader) nextIdleCheck(unchanged bool, confirmAt time.Time) time.Time {
	if !unchanged {
		return r.sampleAt.Add(processWatchInterval)
	}
	if r.sampleAt.Before(confirmAt) {
		return confirmAt
	}
	return time.Time{}
}

// idleCandidate returns what to remember if usage is zero and whether the
// last sample already confirmed it, in which case no thread walk is needed.
func (r *libprocReader) idleCandidate(pid int32, key idleProcess) (idleSample, bool) {
	last, ok := r.idle[pid]
	unchanged := ok && last.key == key
	next := idleSample{key: key, confirmAt: r.nextIdleCheck(unchanged, last.confirmAt)}
	return next, unchanged && last.confirmAt.IsZero()
}

// beginSample makes the idle processes found by the last sample the ones
// this sample may skip.
func (r *libprocReader) beginSample() {
	r.sampleAt = time.Now()
	if r.idle == nil {
		r.idle, r.idleNext = make(map[int32]idleSample), make(map[int32]idleSample)
	}
	r.idle, r.idleNext = r.idleNext, r.idle
	clear(r.idleNext)
	if r.others == nil {
		r.others, r.othersNext = make(map[int32]idleOtherProcess), make(map[int32]idleOtherProcess)
		r.otherKeys, r.coalitionCPU = make(map[int32]coalitionCPU), make(map[uint64]uint64)
	}
	r.others, r.othersNext = r.othersNext, r.others
	clear(r.othersNext)
	clear(r.otherKeys)
	clear(r.coalitionCPU)
}

var darwinProcessReader libprocReader

func collectNativeProcesses(needs processNameNeeds) (processSample, error) {
	r := &darwinProcessReader
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.pidInfoFn == 0 {
		syms := libprocFuncs()
		if syms.pidInfo == 0 {
			return processSample{}, errors.New("libproc unavailable")
		}
		r.listAllPIDs, r.pidInfoFn, r.coalitionUsageFn = syms.listAllPIDs, syms.pidInfo, syms.coalitionUsage
	}
	if r.memsize == 0 {
		memsize, err := physicalMemoryBytes()
		if err != nil || memsize == 0 {
			return processSample{}, errors.New("hw.memsize unavailable")
		}
		r.memsize = memsize
	}
	r.beginSample()
	procs, err := assembleProcessSample(r, needs, runPSForPIDs)
	if err != nil {
		return processSample{}, err
	}
	return processSample{processes: procs, parentsAvailable: true}, nil
}

// pidInfo calls proc_pidinfo into buf and returns the byte count it read, or
// -1.
func (r *libprocReader) pidInfo(pid int32, flavor int, arg uint64, buf []byte) int {
	r.args = [5]uintptr{uintptr(pid), uintptr(flavor), uintptr(arg), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf))} //nolint:gosec // buf stays live across the call
	n, _, _ := purego.SyscallN(r.pidInfoFn, r.args[:]...)
	return int(int32(n))
}

func (r *libprocReader) listPIDs() ([]int32, error) {
	for range 3 {
		// With no buffer, proc_listallpids estimates the count with headroom.
		estimate, _, _ := purego.SyscallN(r.listAllPIDs, 0, 0)
		if int32(estimate) <= 0 {
			return nil, errors.New("proc_listallpids failed")
		}
		if need := int(int32(estimate)) + 64; cap(r.pids) < need {
			r.pids = make([]int32, need)
		}
		buf := r.pids[:cap(r.pids)]
		n, _, _ := purego.SyscallN(r.listAllPIDs, uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)*4)) //nolint:gosec // buffer stays live across the call
		count := int(int32(n))
		if count < 0 {
			return nil, errors.New("proc_listallpids failed")
		}
		// A full buffer may have cut the list short; size up and read again.
		if count < len(buf) {
			return buf[:count], nil
		}
		r.pids = make([]int32, 2*len(buf))
	}
	return nil, errors.New("process list kept growing")
}

// readOwn reads a process the way ps reads it, or reports that it cannot:
// another user's process, a zombie, which has no task left, or one that just
// exited. Those are left to ps. State stays empty: Mole reads it only to find
// zombies, and a process readOwn can read is never one.
func (r *libprocReader) readOwn(pid int32) (ProcessInfo, bool) {
	info := r.info[:]
	if r.pidInfo(pid, procPIDTaskAllInfo, 0, info) != len(info) {
		return ProcessInfo{}, false
	}
	ppid := binary.LittleEndian.Uint32(info[taskAllInfoPPIDOff:])
	resident := binary.LittleEndian.Uint64(info[taskAllInfoResidentOff:])
	threadCount := int(int32(binary.LittleEndian.Uint32(info[taskAllInfoThreadNumOff:])))
	next, skip := r.idleCandidate(pid, idleKey(info))
	var usage int64
	if !skip {
		var ok bool
		if usage, ok = r.cpuUsage(pid, threadCount); !ok {
			return ProcessInfo{}, false
		}
	}
	if usage == 0 && r.idleNext != nil {
		r.idleNext[pid] = next
	}
	return ProcessInfo{
		PID:         int(pid),
		PPID:        int(ppid),
		CPU:         psPercentCPU(usage),
		Memory:      psPercentMemory(resident, r.memsize),
		MemoryBytes: resident / 1024 * 1024, // ps prints whole KB
	}, true
}

// cpuUsage sums pth_cpu_usage over the process's threads: the kernel's
// decaying per-thread usage that ps -o pcpu sums. A thread that exits between
// listing and reading is skipped, as ps skips a failed thread_info.
func (r *libprocReader) cpuUsage(pid int32, threadCount int) (int64, bool) {
	if need := (max(threadCount, 0) + 16) * 8; cap(r.threads) < need {
		r.threads = make([]byte, need)
	}
	var ids []byte
	for range 3 {
		buf := r.threads[:cap(r.threads)]
		n := r.pidInfo(pid, procPIDListThreads, 0, buf)
		if n <= 0 {
			return 0, false
		}
		// A full buffer may have cut the list short; size up and read again.
		if n < len(buf) {
			ids = buf[:n]
			break
		}
		r.threads = make([]byte, 2*len(buf))
	}
	if ids == nil {
		return 0, false
	}
	thread := r.thread[:]
	var usage int64
	for off := 0; off+8 <= len(ids); off += 8 {
		id := binary.LittleEndian.Uint64(ids[off:])
		if r.pidInfo(pid, procPIDThreadInfo, id, thread) == len(thread) {
			usage += int64(int32(binary.LittleEndian.Uint32(thread[threadInfoCPUUsageOff:])))
		}
	}
	return usage, true
}

// zombieParent reports the parent of a pid readOwn could not read, when that
// pid is a zombie. Knowing it before ps runs lets one ps call also name the
// zombie's parent. A live process of another user answers the cheap short
// BSD query; a zombie answers only the kinfo one.
func (r *libprocReader) zombieParent(pid int32) (int, bool) {
	short := r.short[:]
	if r.pidInfo(pid, procPIDTShortBSDInfo, 0, short) == len(short) {
		return 0, false
	}
	kp, err := unix.SysctlKinfoProc("kern.proc.pid", int(pid))
	if err != nil || kp.Proc.P_pid != pid || kp.Proc.P_stat != procStatZomb {
		return 0, false
	}
	return int(kp.Eproc.Ppid), true
}

// idleOther reuses a row only after ps confirmed zero pcpu and the
// coalition has used no CPU since. The confirming sample still runs ps.
func (r *libprocReader) idleOther(pid int32) (ProcessInfo, bool) {
	key, ok := r.coalitionKey(pid)
	if !ok {
		return ProcessInfo{}, false
	}
	r.otherKeys[pid] = key
	last, ok := r.others[pid]
	if !ok || last.key != key || !last.confirmAt.IsZero() {
		return ProcessInfo{}, false
	}
	return last.row, true
}

// keepIdleOthers keeps the zero-pcpu rows of processes idleOther saw. A zombie
// is left out: its parent can change without it running.
func (r *libprocReader) keepIdleOthers(rows []ProcessInfo) {
	for _, row := range rows {
		if row.CPU != 0 || isZombieState(row.State) {
			continue
		}
		pid := int32(row.PID)
		if key, ok := r.otherKeys[pid]; ok {
			last, seen := r.others[pid]
			r.othersNext[pid] = idleOtherProcess{
				key:       key,
				row:       row,
				confirmAt: r.nextIdleCheck(seen && last.key == key, last.confirmAt),
			}
		}
	}
}

// coalitionKey reads pid's resource coalition and the CPU time it has used,
// one kernel call per coalition per sample.
func (r *libprocReader) coalitionKey(pid int32) (coalitionCPU, bool) {
	if r.coalitionUsageFn == 0 || r.pidInfo(pid, procPIDCoalitionInfo, 0, r.coal[:]) != len(r.coal) {
		return coalitionCPU{}, false
	}
	id := binary.LittleEndian.Uint64(r.coal[:]) // coalition_id[COALITION_TYPE_RESOURCE]
	cpuTime, ok := r.coalitionCPU[id]
	if !ok {
		r.args = [5]uintptr{uintptr(id), uintptr(unsafe.Pointer(&r.usage[0])), uintptr(len(r.usage))} //nolint:gosec // r.usage stays live across the call
		if rc, _, _ := purego.SyscallN(r.coalitionUsageFn, r.args[:3]...); int32(rc) != 0 {
			return coalitionCPU{}, false
		}
		cpuTime = binary.LittleEndian.Uint64(r.usage[coalitionUsageCPUOff:])
		r.coalitionCPU[id] = cpuTime
	}
	return coalitionCPU{id: id, cpuTime: cpuTime}, true
}

// runPSForPIDs runs ps for the given pids. A pid that exits first is simply
// absent from the output, as it would be from ps -A.
func runPSForPIDs(pids []int) ([]ProcessInfo, error) {
	list := make([]byte, 0, len(pids)*7)
	for i, pid := range pids {
		if i > 0 {
			list = append(list, ',')
		}
		list = strconv.AppendInt(list, int64(pid), 10)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	out, err := runCmd(ctx, "ps", slices.Concat(psProcessColumns, []string{"-p", string(list)})...)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(out) == "" {
		return nil, nil
	}
	return parseProcessOutputStrict(out)
}

// psPercentCPU is the pcpu ps prints for a process whose threads' usage sums
// to usage, read back the way Mole parses it, so both paths give equal floats.
func psPercentCPU(usage int64) float64 {
	return psDecimal(float64(usage) * 100.0 / thUsageScale)
}

// psPercentMemory is the pmem ps prints: the resident size, narrowed to a C
// float as ps narrows it, over physical memory.
func psPercentMemory(resident, memsize uint64) float64 {
	return psDecimal(100.0 * (float64(float32(resident)) / float64(memsize)))
}

// psDecimal rounds v as printf("%.1f") does and parses it back.
func psDecimal(v float64) float64 {
	var buf [32]byte
	f, _ := strconv.ParseFloat(string(strconv.AppendFloat(buf[:0], v, 'f', 1, 64)), 64)
	return f
}
