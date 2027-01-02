package main

import (
	"context"
	"errors"
	"runtime"
	"slices"
	"testing"
)

type fakeOwnSource struct {
	pids    []int32
	own     map[int32]ProcessInfo
	zombies map[int32]int
	// idle holds other users' rows the source offers for reuse; kept records
	// the rows each finished sample offered back.
	idle map[int32]ProcessInfo
	kept *[][]ProcessInfo
}

func (f fakeOwnSource) listPIDs() ([]int32, error) { return f.pids, nil }

func (f fakeOwnSource) readOwn(pid int32) (ProcessInfo, bool) {
	proc, ok := f.own[pid]
	return proc, ok
}

func (f fakeOwnSource) zombieParent(pid int32) (int, bool) {
	ppid, ok := f.zombies[pid]
	return ppid, ok
}

func (f fakeOwnSource) idleOther(pid int32) (ProcessInfo, bool) {
	row, ok := f.idle[pid]
	return row, ok
}

func (f fakeOwnSource) keepIdleOthers(rows []ProcessInfo) {
	if f.kept != nil {
		*f.kept = append(*f.kept, slices.Clone(rows))
	}
}

// fakePS answers like ps -p: only the pids it knows, in the order asked.
type fakePS struct {
	rows  map[int]ProcessInfo
	calls [][]int
}

func (f *fakePS) run(pids []int) ([]ProcessInfo, error) {
	f.calls = append(f.calls, slices.Clone(pids))
	var out []ProcessInfo
	for _, pid := range pids {
		if row, ok := f.rows[pid]; ok {
			out = append(out, row)
		}
	}
	return out, nil
}

func psRow(pid, ppid int, state string, cpu, mem float64, name string) ProcessInfo {
	return ProcessInfo{PID: pid, PPID: ppid, State: state, CPU: cpu, Memory: mem, Name: name, Command: name}
}

func namesByPID(procs []ProcessInfo) map[int]string {
	names := make(map[int]string, len(procs))
	for _, proc := range procs {
		names[proc.PID] = proc.Name
	}
	return names
}

func TestAssembleProcessSampleNamesOnlyWhatASnapshotUses(t *testing.T) {
	own := map[int32]ProcessInfo{}
	ps := &fakePS{rows: map[int]ProcessInfo{}}
	pids := []int32{0, 1}
	// Twelve own processes; pid 110+i uses i percent CPU.
	for i := range 12 {
		pid := 110 + i
		own[int32(pid)] = ProcessInfo{PID: pid, PPID: 1, CPU: float64(i), Memory: 0.1}
		ps.rows[pid] = psRow(pid, 1, "S", float64(i), 0.1, "own"+string(rune('a'+i)))
		pids = append(pids, int32(pid))
	}
	// Another user's process outranks everything, and a zombie of pid 111.
	ps.rows[1] = psRow(1, 0, "Ss", 50, 0.1, "launchd")
	ps.rows[300] = psRow(300, 111, "Z", 0, 0, "<defunct>")
	pids = append(pids, 300)
	src := fakeOwnSource{pids: pids, own: own, zombies: map[int32]int{300: 111}}

	procs, err := assembleProcessSample(src, processNameNeeds{top: 5}, ps.run)
	if err != nil {
		t.Fatalf("assembleProcessSample() error = %v", err)
	}
	if len(ps.calls) != 1 {
		t.Fatalf("ps calls = %v, want one", ps.calls)
	}
	// Other users' processes, the own top five and the zombie's parent.
	want := []int{1, 300, 121, 120, 119, 118, 117, 111}
	if got := ps.calls[0]; !slices.Equal(slices.Sorted(slices.Values(got)), slices.Sorted(slices.Values(want))) {
		t.Fatalf("ps asked for %v, want %v", got, want)
	}
	if len(procs) != 14 {
		t.Fatalf("sample has %d processes, want 14 (12 own, launchd, the zombie)", len(procs))
	}
	names := namesByPID(procs)
	for _, pid := range []int{1, 300, 117, 118, 119, 120, 121, 111} {
		if names[pid] == "" {
			t.Errorf("pid %d has no name", pid)
		}
	}
	for _, pid := range []int{110, 112, 113, 114, 115, 116} {
		if names[pid] != "" {
			t.Errorf("pid %d was named %q; nothing shows or watches it", pid, names[pid])
		}
	}
	top := topProcesses(procs, 5)
	if got := []int{top[0].PID, top[1].PID, top[4].PID}; !slices.Equal(got, []int{1, 121, 118}) {
		t.Fatalf("top pids = %v", got)
	}
}

func TestAssembleProcessSampleNamesTheLargestMemoryUser(t *testing.T) {
	own := map[int32]ProcessInfo{
		10: {PID: 10, PPID: 1, CPU: 9, Memory: 0.4},
		11: {PID: 11, PPID: 1, CPU: 8, Memory: 0.6},
		12: {PID: 12, PPID: 1, CPU: 0, Memory: 45},
	}
	ps := &fakePS{rows: map[int]ProcessInfo{
		10: psRow(10, 1, "S", 9, 0.4, "Terminal"),
		11: psRow(11, 1, "S", 8, 0.6, "WindowServer"),
		12: psRow(12, 1, "S", 0, 45, "com.docker.virtualization"),
	}}
	src := fakeOwnSource{pids: []int32{10, 11, 12}, own: own}

	procs, err := assembleProcessSample(src, processNameNeeds{top: 2, topMemory: true}, ps.run)
	if err != nil {
		t.Fatalf("assembleProcessSample() error = %v", err)
	}
	if len(ps.calls) != 1 {
		t.Fatalf("ps calls = %v, want one", ps.calls)
	}
	if got := topMemoryProcess(procs).Name; got != "com.docker.virtualization" {
		t.Fatalf("largest memory user = %q, want the idle Docker VM", got)
	}
}

func TestAssembleProcessSampleNamesEveryWatchCandidate(t *testing.T) {
	own := map[int32]ProcessInfo{}
	ps := &fakePS{rows: map[int]ProcessInfo{}}
	var pids []int32
	for i := range 8 {
		pid := 200 + i
		own[int32(pid)] = ProcessInfo{PID: pid, PPID: 1, CPU: 120}
		ps.rows[pid] = psRow(pid, 1, "R", 120, 0, "busy")
		pids = append(pids, int32(pid))
	}
	src := fakeOwnSource{pids: pids, own: own}

	procs, err := assembleProcessSample(src, processNameNeeds{top: 5, watch: true, watchThreshold: 100}, ps.run)
	if err != nil {
		t.Fatalf("assembleProcessSample() error = %v", err)
	}
	for _, proc := range procs {
		if proc.Command == "" {
			t.Fatalf("pid %d is above the watch threshold but unnamed; its watcher key would change", proc.PID)
		}
	}
}

func TestAssembleProcessSampleRenamesAfterANamedProcessExits(t *testing.T) {
	own := map[int32]ProcessInfo{
		10: {PID: 10, PPID: 1, CPU: 9},
		11: {PID: 11, PPID: 1, CPU: 8},
		12: {PID: 12, PPID: 1, CPU: 7},
	}
	// pid 10 exits after readOwn and before ps.
	ps := &fakePS{rows: map[int]ProcessInfo{
		11: psRow(11, 1, "S", 8, 0, "b"),
		12: psRow(12, 1, "S", 7, 0, "c"),
	}}
	src := fakeOwnSource{pids: []int32{10, 11, 12}, own: own}

	procs, err := assembleProcessSample(src, processNameNeeds{top: 2}, ps.run)
	if err != nil {
		t.Fatalf("assembleProcessSample() error = %v", err)
	}
	if len(ps.calls) != 2 || !slices.Equal(ps.calls[1], []int{12}) {
		t.Fatalf("ps calls = %v, want a second call naming pid 12", ps.calls)
	}
	if names := namesByPID(procs); len(procs) != 2 || names[11] != "b" || names[12] != "c" {
		t.Fatalf("sample = %#v, want pids 11 and 12 named", procs)
	}
}

func TestAssembleProcessSampleSkipsPSWhenEverythingIsOwnAndUnwatched(t *testing.T) {
	// Running as root, every process is readable; with no top list and no
	// watcher, nothing needs ps at all.
	src := fakeOwnSource{
		pids: []int32{0, 1, 2},
		own:  map[int32]ProcessInfo{1: {PID: 1}, 2: {PID: 2, PPID: 1}},
	}
	ps := &fakePS{}
	procs, err := assembleProcessSample(src, processNameNeeds{}, ps.run)
	if err != nil {
		t.Fatalf("assembleProcessSample() error = %v", err)
	}
	if len(ps.calls) != 0 || len(procs) != 2 {
		t.Fatalf("ps calls = %v, sample = %#v", ps.calls, procs)
	}
}

func TestAssembleProcessSampleReportsPSFailure(t *testing.T) {
	src := fakeOwnSource{pids: []int32{1}, own: map[int32]ProcessInfo{}}
	failing := func([]int) ([]ProcessInfo, error) { return nil, errors.New("ps failed") }
	if _, err := assembleProcessSample(src, processNameNeeds{top: 5}, failing); err == nil {
		t.Fatal("assembleProcessSample() error = nil, want the ps failure so the caller falls back")
	}
}

func TestCollectProcessesFallsBackToPSWhenNativeReadFails(t *testing.T) {
	origNative := collectNativeProcessesFunc
	origRunCmd := runCmd
	t.Cleanup(func() {
		collectNativeProcessesFunc = origNative
		runCmd = origRunCmd
	})
	collectNativeProcessesFunc = func(processNameNeeds) (processSample, error) {
		return processSample{}, errors.New("libproc unavailable")
	}
	var asked []string
	runCmd = func(_ context.Context, name string, args ...string) (string, error) {
		asked = append([]string{name}, args...)
		return "1 0 Ss 0.1 0.0 1024 launchd\n", nil
	}

	sample, err := collectProcesses(processNameNeeds{top: topProcessLimit})
	if runtime.GOOS != "darwin" {
		if err != nil || len(sample.processes) != 0 {
			t.Fatalf("non-darwin sample = %#v, %v", sample, err)
		}
		return
	}
	if err != nil || len(sample.processes) != 1 || sample.processes[0].Name != "launchd" {
		t.Fatalf("fallback sample = %#v, err = %v", sample, err)
	}
	if len(asked) < 2 || asked[0] != "ps" || asked[1] != "-Aceo" {
		t.Fatalf("fallback ran %v, want the whole-table ps", asked)
	}
}

// reuseFixture has five busy other-user processes (pids 1-5), two idle ones
// the source offers for reuse (pids 50 and 51) and one idle own process.
func reuseFixture(busy float64) (fakeOwnSource, *fakePS, *[][]ProcessInfo) {
	ps := &fakePS{rows: map[int]ProcessInfo{}}
	pids := []int32{1, 2, 3, 4, 5, 50, 51, 900}
	for pid := 1; pid <= 5; pid++ {
		ps.rows[pid] = psRow(pid, 1, "S", busy, 0.1, "busy")
	}
	// ps now prints more memory for both idle rows than the reused rows hold.
	ps.rows[50] = psRow(50, 1, "S", 0, 9.0, "idle50")
	ps.rows[51] = psRow(51, 1, "S", 0, 0.2, "idle51")
	ps.rows[900] = psRow(900, 1, "S", 0, 0.1, "own")
	kept := &[][]ProcessInfo{}
	src := fakeOwnSource{
		pids: pids,
		own:  map[int32]ProcessInfo{900: {PID: 900, PPID: 1}},
		idle: map[int32]ProcessInfo{
			50: psRow(50, 1, "S", 0, 0.5, "idle50"),
			51: psRow(51, 1, "S", 0, 0.2, "idle51"),
		},
		kept: kept,
	}
	return src, ps, kept
}

func TestAssembleProcessSampleReusesIdleOtherRows(t *testing.T) {
	src, ps, kept := reuseFixture(2)

	procs, err := assembleProcessSample(src, processNameNeeds{top: 5}, ps.run)
	if err != nil {
		t.Fatalf("assembleProcessSample() error = %v", err)
	}
	if len(ps.calls) != 1 || slices.Contains(ps.calls[0], 50) || slices.Contains(ps.calls[0], 51) {
		t.Fatalf("ps calls = %v, want one call without the reused pids 50 and 51", ps.calls)
	}
	if len(procs) != 8 {
		t.Fatalf("sample has %d processes, want 8", len(procs))
	}
	if len(*kept) != 1 || len((*kept)[0]) != 8 {
		t.Fatalf("kept = %v, want the whole sample offered once", *kept)
	}
}

// When a zero-CPU process makes the top list, memory decides its place and
// the list shows it, so a reused row's memory must not be stale: the sample
// is read again without reuse.
func TestAssembleProcessSampleRereadsWhenIdleRowsReachTheTop(t *testing.T) {
	src, ps, kept := reuseFixture(0)

	procs, err := assembleProcessSample(src, processNameNeeds{top: 5}, ps.run)
	if err != nil {
		t.Fatalf("assembleProcessSample() error = %v", err)
	}
	if len(ps.calls) < 2 || !slices.Contains(ps.calls[len(ps.calls)-1], 50) {
		t.Fatalf("ps calls = %v, want a second pass that reads the reused pids", ps.calls)
	}
	top := topProcesses(procs, 5)
	if top[0].PID != 50 || top[0].Memory != 9.0 {
		t.Fatalf("top[0] = %+v, want pid 50 with the fresh 9.0%% memory", top[0])
	}
	if last := (*kept)[len(*kept)-1]; !slices.ContainsFunc(last, func(p ProcessInfo) bool { return p.PID == 50 && p.Memory == 9.0 }) {
		t.Fatalf("kept rows %v do not carry the fresh row for pid 50", last)
	}
}

// A watcher at threshold zero tracks every process by its parent, which can
// change while a process sleeps, so nothing is reused.
func TestAssembleProcessSampleSkipsReuseForZeroWatchThreshold(t *testing.T) {
	src, ps, _ := reuseFixture(2)

	if _, err := assembleProcessSample(src, processNameNeeds{top: 5, watch: true, watchThreshold: 0}, ps.run); err != nil {
		t.Fatalf("assembleProcessSample() error = %v", err)
	}
	if len(ps.calls) == 0 || !slices.Contains(ps.calls[0], 50) || !slices.Contains(ps.calls[0], 51) {
		t.Fatalf("ps calls = %v, want the idle pids read by ps", ps.calls)
	}
}
