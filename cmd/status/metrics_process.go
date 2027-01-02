package main

import (
	"context"
	"fmt"
	"runtime"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
)

type processSample struct {
	processes        []ProcessInfo
	parentsAvailable bool
}

var (
	collectProcessesFunc       = collectProcesses
	collectNativeProcessesFunc = collectNativeProcesses
)

const (
	zombieParentLimit = 3
	// topProcessLimit is how many processes a snapshot ranks: the TUI shows
	// the first three, JSON and NDJSON carry all five.
	topProcessLimit = 5
)

func collectProcesses(needs processNameNeeds) (processSample, error) {
	if runtime.GOOS != "darwin" {
		return processSample{}, nil
	}
	if sample, err := collectNativeProcessesFunc(needs); err == nil {
		return sample, nil
	}
	return collectProcessesWithPS()
}

// processNameNeeds says which processes a sample must name. A name is the
// costly part of a ps row, and a snapshot only uses a few: the top list, the
// largest memory user, the CPU watcher's candidates and the parents of zombies.
// Every other process
// still counts for ranking, zombie totals and the watcher, unnamed.
type processNameNeeds struct {
	top            int
	topMemory      bool
	watch          bool
	watchThreshold float64
}

// unnamedPIDs lists the processes in rows that must carry a name and do not
// yet. zombieParents adds parents of zombies that are not rows themselves.
// The watcher keys a process by pid, parent and command, so naming every
// process at or above its threshold, on every sample, keeps that key stable
// for as long as the process is tracked.
func (n processNameNeeds) unnamedPIDs(rows []ProcessInfo, zombieParents []int) []int {
	need := make(map[int]bool)
	for _, proc := range topProcesses(rows, n.top) {
		need[proc.PID] = true
	}
	if n.topMemory {
		need[topMemoryProcess(rows).PID] = true
	}
	for _, proc := range rows {
		if n.watch && proc.CPU >= n.watchThreshold {
			need[proc.PID] = true
		}
		if isZombieState(proc.State) && proc.PPID > 0 {
			need[proc.PPID] = true
		}
	}
	for _, ppid := range zombieParents {
		need[ppid] = true
	}
	var pids []int
	for _, proc := range rows {
		if proc.Command == "" && need[proc.PID] {
			pids = append(pids, proc.PID)
		}
	}
	return pids
}

// ownProcessSource reads the current user's processes without ps.
type ownProcessSource interface {
	listPIDs() ([]int32, error)
	// readOwn returns the row ps would print for pid, without its name, or
	// false when only ps can read pid.
	readOwn(pid int32) (ProcessInfo, bool)
	// zombieParent returns the parent of a zombie that readOwn could not read.
	zombieParent(pid int32) (int, bool)
	// idleOther returns the row the last sample read for a process readOwn
	// could not read, when that process has not run since. Its usage was
	// zero, so ps would print the same pcpu again.
	idleOther(pid int32) (ProcessInfo, bool)
	// keepIdleOthers offers a finished sample's rows to the next sample.
	keepIdleOthers(rows []ProcessInfo)
}

// maxProcessNameLookups bounds the ps calls one sample may make. The first
// call reads other users' processes and names own ones; a later call runs
// only when a named process exits before ps sees it and lets an unnamed one
// into the top list.
const maxProcessNameLookups = 3

// assembleProcessSample builds the table ps -Aceo would print. Own processes
// come from src, every other process from runPS, and runPS also names the own
// processes in needs, so a steady sample costs one ps call over a few hundred
// pids instead of a full ps over all of them.
func assembleProcessSample(src ownProcessSource, needs processNameNeeds, runPS func([]int) ([]ProcessInfo, error)) ([]ProcessInfo, error) {
	// A reused row is exact in pcpu only. A watcher at a zero threshold keys
	// every process by its parent, which can change while the process sleeps.
	reuse := !needs.watch || needs.watchThreshold > 0
	procs, reused, err := assembleProcessRows(src, needs, runPS, reuse)
	if err != nil {
		return nil, err
	}
	// Ranking breaks a pcpu tie by memory, which a sleeping process can lose
	// to compression, and the top list shows memory and parent. Both are exact
	// while every listed process ran; otherwise read every process afresh.
	if reused {
		if top := topProcesses(procs, needs.top); len(top) < needs.top || (len(top) > 0 && top[len(top)-1].CPU == 0) {
			if procs, _, err = assembleProcessRows(src, needs, runPS, false); err != nil {
				return nil, err
			}
		}
	}
	src.keepIdleOthers(procs)
	return procs, nil
}

func assembleProcessRows(src ownProcessSource, needs processNameNeeds, runPS func([]int) ([]ProcessInfo, error), reuse bool) ([]ProcessInfo, bool, error) {
	pids, err := src.listPIDs()
	if err != nil {
		return nil, false, err
	}
	procs := make([]ProcessInfo, 0, len(pids))
	var others, zombieParents []int
	var reused bool
	for _, pid := range pids {
		if pid <= 0 {
			continue // ps never lists the kernel task
		}
		if proc, ok := src.readOwn(pid); ok {
			procs = append(procs, proc)
			continue
		}
		if reuse {
			if row, ok := src.idleOther(pid); ok {
				procs = append(procs, row)
				reused = true
				continue
			}
		}
		others = append(others, int(pid))
		if ppid, ok := src.zombieParent(pid); ok {
			zombieParents = append(zombieParents, ppid)
		}
	}

	own := make(map[int]int, len(procs))
	for i, proc := range procs {
		own[proc.PID] = i
	}
	ask := slices.Concat(others, needs.unnamedPIDs(procs, zombieParents))
	for range maxProcessNameLookups {
		if len(ask) == 0 {
			break
		}
		rows, err := runPS(ask)
		if err != nil {
			return nil, false, err
		}
		named := make(map[int]bool, len(rows))
		for _, row := range rows {
			if i, ok := own[row.PID]; ok {
				procs[i].Name, procs[i].Command = row.Name, row.Command
				named[row.PID] = true
				continue
			}
			procs = append(procs, row)
		}
		// An own process ps could not find exited in between; ps -A would
		// not have listed it either.
		var gone bool
		for _, pid := range ask {
			if i, ok := own[pid]; ok && !named[pid] {
				procs[i].PID = 0
				gone = true
			}
		}
		if gone {
			procs = slices.DeleteFunc(procs, func(proc ProcessInfo) bool { return proc.PID == 0 })
			clear(own)
			for i, proc := range procs {
				if proc.Command == "" {
					own[proc.PID] = i
				}
			}
		}
		ask = needs.unnamedPIDs(procs, nil)
	}
	return procs, reused, nil
}

// collectProcessesWithPS reads the whole table through ps. It is the path
// when libproc cannot be used.
func collectProcessesWithPS() (processSample, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	out, err := runCmd(ctx, "ps", "-Aceo", "pid=,ppid=,state=,pcpu=,pmem=,rss=,comm=", "-r")
	if err == nil {
		if procs, parseErr := parseProcessOutputStrict(out); parseErr == nil {
			return processSample{processes: procs, parentsAvailable: true}, nil
		}
	}

	out, err = runCmd(ctx, "ps", "aux")
	if err != nil {
		return processSample{}, err
	}
	procs, err := parsePsAuxOutputStrict(out)
	if err != nil {
		return processSample{}, err
	}
	return processSample{processes: procs}, nil
}

func parseProcessOutputStrict(raw string) ([]ProcessInfo, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, fmt.Errorf("empty ps process table")
	}

	procs := make([]ProcessInfo, 0, strings.Count(raw, "\n")+1)
	// Reuse the field buffer across rows, including commands with spaces.
	fields := make([]string, 0, 7)
	for row := range strings.SplitSeq(raw, "\n") {
		fields = fields[:0]
		for field := range strings.FieldsSeq(row) {
			fields = append(fields, field)
		}
		if len(fields) < 7 || !isProcessStateToken(fields[2]) {
			return nil, fmt.Errorf("unexpected ps process row")
		}
		pid, pidErr := strconv.Atoi(fields[0])
		ppid, ppidErr := strconv.Atoi(fields[1])
		cpuVal, cpuErr := strconv.ParseFloat(fields[3], 64)
		memVal, memErr := strconv.ParseFloat(fields[4], 64)
		rssKB, rssErr := strconv.ParseUint(fields[5], 10, 64)
		command := strings.Join(fields[6:], " ")
		if pidErr != nil || ppidErr != nil || cpuErr != nil || memErr != nil || rssErr != nil ||
			pid <= 0 || ppid < 0 || command == "" {
			return nil, fmt.Errorf("unexpected ps process row")
		}
		procs = append(procs, ProcessInfo{
			PID:         pid,
			PPID:        ppid,
			State:       fields[2],
			Name:        processNameFromComm(command),
			Command:     command,
			CPU:         cpuVal,
			Memory:      memVal,
			MemoryBytes: rssKB * 1024,
		})
	}
	return procs, nil
}

func parsePsAuxOutputStrict(raw string) ([]ProcessInfo, error) {
	rows := strings.Split(strings.TrimSpace(raw), "\n")
	expectedHeader := []string{"USER", "PID", "%CPU", "%MEM", "VSZ", "RSS", "TT", "STAT", "STARTED", "TIME", "COMMAND"}
	if len(rows) < 2 || !slices.Equal(strings.Fields(rows[0]), expectedHeader) {
		return nil, fmt.Errorf("unexpected ps aux header")
	}

	procs := make([]ProcessInfo, 0, len(rows)-1)
	for _, row := range rows[1:] {
		fields := strings.Fields(row)
		if len(fields) < 11 || !isProcessStateToken(fields[7]) {
			return nil, fmt.Errorf("unexpected ps aux process row")
		}
		pid, pidErr := strconv.Atoi(fields[1])
		cpuVal, cpuErr := strconv.ParseFloat(fields[2], 64)
		memVal, memErr := strconv.ParseFloat(fields[3], 64)
		_, vszErr := strconv.ParseUint(fields[4], 10, 64)
		rssKB, rssErr := strconv.ParseUint(fields[5], 10, 64)
		command := strings.Join(fields[10:], " ")
		if pidErr != nil || cpuErr != nil || memErr != nil || vszErr != nil || rssErr != nil || pid <= 0 || command == "" {
			return nil, fmt.Errorf("unexpected ps aux process row")
		}
		procs = append(procs, ProcessInfo{
			PID:         pid,
			PPID:        0,
			State:       fields[7],
			Name:        processNameFromCommand(command),
			Command:     command,
			CPU:         cpuVal,
			Memory:      memVal,
			MemoryBytes: rssKB * 1024,
		})
	}
	return procs, nil
}

func isProcessStateToken(state string) bool {
	if state == "" {
		return false
	}
	// Darwin can report "?" while a process state is temporarily unknown.
	// Keep the row so one transient state does not invalidate the whole sample;
	// isZombieState still treats only Z-prefixed states as zombies.
	if !strings.ContainsRune("?DIRSTUWZ", rune(state[0])) {
		return false
	}
	for _, modifier := range state[1:] {
		if !strings.ContainsRune("+<>AELNSsVWX", modifier) {
			return false
		}
	}
	return true
}

func isZombieState(state string) bool {
	return strings.HasPrefix(strings.TrimSpace(state), "Z")
}

func summarizeZombies(processes []ProcessInfo, limit int, parentsAvailable bool) (int, []ZombieParent, bool) {
	var namesByPID map[int]string
	count := 0
	complete := parentsAvailable
	byParent := make(map[int]int)
	for _, proc := range processes {
		if !isZombieState(proc.State) {
			continue
		}
		count++
		if !parentsAvailable {
			continue
		}
		if proc.PPID <= 0 {
			complete = false
			continue
		}
		if namesByPID == nil {
			// Only build the index when a zombie needs a parent lookup.
			namesByPID = make(map[int]string, len(processes))
			for _, candidate := range processes {
				namesByPID[candidate.PID] = candidate.Name
			}
		}
		if namesByPID[proc.PPID] == "" {
			complete = false
			continue
		}
		byParent[proc.PPID]++
	}

	parents := make([]ZombieParent, 0, len(byParent))
	for ppid, zombieCount := range byParent {
		parents = append(parents, ZombieParent{
			PID:   ppid,
			Name:  namesByPID[ppid],
			Count: zombieCount,
		})
	}
	sort.Slice(parents, func(i, j int) bool {
		if parents[i].Count != parents[j].Count {
			return parents[i].Count > parents[j].Count
		}
		if parents[i].Name != parents[j].Name {
			return parents[i].Name < parents[j].Name
		}
		return parents[i].PID < parents[j].PID
	})
	if limit <= 0 {
		if len(parents) > 0 {
			complete = false
		}
		return count, nil, complete
	}
	if len(parents) > limit {
		parents = parents[:limit]
		complete = false
	}
	return count, parents, complete
}

func processNameFromComm(command string) string {
	name := command
	if idx := strings.LastIndex(name, "/"); idx >= 0 {
		name = name[idx+1:]
	}
	return strings.TrimSpace(name)
}

func processNameFromCommand(command string) string {
	name := command
	if idx := strings.LastIndex(name, "/"); idx >= 0 {
		name = name[idx+1:]
	}
	if spIdx := strings.Index(name, " "); spIdx >= 0 {
		name = name[:spIdx]
	}
	return name
}

func topProcesses(processes []ProcessInfo, limit int) []ProcessInfo {
	if limit <= 0 || len(processes) == 0 {
		return nil
	}

	// Status keeps at most five rows. Keep them in rank order so a rejected
	// candidate costs one comparison and replacements reuse the result slice.
	top := make([]ProcessInfo, 0, min(limit, len(processes)))
	for i := range processes {
		proc := &processes[i]
		pos := len(top)
		for pos > 0 && processRanksBefore(proc, &top[pos-1]) {
			pos--
		}
		if pos == limit {
			continue
		}
		if len(top) == limit {
			top = top[:limit-1]
		}
		top = slices.Insert(top, pos, *proc)
	}
	return top
}

// topMemoryProcess returns the process holding the most memory, which is often
// idle and so missing from the CPU-ranked top list.
func topMemoryProcess(processes []ProcessInfo) ProcessInfo {
	var top ProcessInfo
	for _, proc := range processes {
		if proc.Memory > top.Memory {
			top = proc
		}
	}
	return top
}

func formatProcessLabel(proc ProcessInfo) string {
	if proc.Name != "" {
		return fmt.Sprintf("%s (%d)", proc.Name, proc.PID)
	}
	return fmt.Sprintf("pid %d", proc.PID)
}

func processRanksBefore(a, b *ProcessInfo) bool {
	if a.CPU != b.CPU {
		return a.CPU > b.CPU
	}
	if a.Memory != b.Memory {
		return a.Memory > b.Memory
	}
	return a.PID < b.PID
}
