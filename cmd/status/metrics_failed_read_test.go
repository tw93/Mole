//go:build darwin

package main

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

// stubStatusCommands answers pmset with *pmset and system_profiler with a
// MacBook Pro. A command named in failing returns an error.
func stubStatusCommands(t *testing.T, pmset *string, failing map[string]bool) *Collector {
	t.Helper()
	origRun, origExists := runCmd, commandExists
	t.Cleanup(func() { runCmd, commandExists = origRun, origExists })
	commandExists = func(string) bool { return true }
	runCmd = func(_ context.Context, name string, args ...string) (string, error) {
		switch {
		case failing[name]:
			return "", context.DeadlineExceeded
		case name == "pmset" && strings.Join(args, " ") == "-g batt":
			return *pmset, nil
		case name == "system_profiler" && strings.Contains(strings.Join(args, " "), "SPHardwareDataType"):
			return `{"SPHardwareDataType":[{"machine_name":"MacBook Pro","chip_type":"Apple M3 Pro"}]}`, nil
		}
		return "", errors.New("not stubbed")
	}
	c := NewCollector(ProcessWatchOptions{})
	c.skipTUIUnused = true
	return c
}

func TestCollectFullKeepsBatteryWhenPMSetFails(t *testing.T) {
	pmset := "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t65%; discharging; 1:15 remaining present: true\n"
	failing := map[string]bool{}
	c := stubStatusCommands(t, &pmset, failing)

	first, _ := c.Collect()
	if len(first.Batteries) != 1 || first.Batteries[0].Percent != 65 {
		t.Fatalf("first read = %#v, want one battery at 65%%", first.Batteries)
	}

	failing["pmset"] = true
	second, _ := c.Collect()
	if len(second.Batteries) != 1 || second.Batteries[0].Percent != 65 {
		t.Fatalf("batteries after one failed pmset = %#v, want the last reading", second.Batteries)
	}

	// A read that works and lists nothing is an answer: an unplugged UPS goes.
	failing["pmset"] = false
	pmset = "Now drawing from 'AC Power'\n"
	third, _ := c.Collect()
	if len(third.Batteries) != 0 {
		t.Fatalf("batteries after pmset listed none = %#v, want none", third.Batteries)
	}
}

func TestCollectFullKeepsModelWhenSystemProfilerFails(t *testing.T) {
	pmset := ""
	failing := map[string]bool{}
	c := stubStatusCommands(t, &pmset, failing)

	first, _ := c.Collect()
	if first.Hardware.Model != "MacBook Pro" {
		t.Fatalf("first read = %#v, want a MacBook Pro", first.Hardware)
	}

	failing["system_profiler"] = true
	expired := time.Now().Add(-11 * time.Minute)
	c.lastHWAt = expired
	second, _ := c.Collect()
	if second.Hardware.Model != "MacBook Pro" || second.Hardware.CPUModel != "Apple M3 Pro" {
		t.Fatalf("hardware after a failed refresh = %#v, want the last model and chip", second.Hardware)
	}
	if !c.lastHWAt.Equal(expired) {
		t.Fatal("a failed hardware read waits ten minutes to try again")
	}
}
