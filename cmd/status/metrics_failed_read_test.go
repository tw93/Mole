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
	origRun, origExists, origVersion := runCmd, commandExists, readOSProductVersionFunc
	t.Cleanup(func() { runCmd, commandExists, readOSProductVersionFunc = origRun, origExists, origVersion })
	readOSProductVersionFunc = nil
	commandExists = func(string) bool { return true }
	runCmd = func(_ context.Context, name string, args ...string) (string, error) {
		switch {
		case failing[name]:
			return "", context.DeadlineExceeded
		case name == "pmset" && strings.Join(args, " ") == "-g batt":
			return *pmset, nil
		case name == "system_profiler" && strings.Contains(strings.Join(args, " "), "SPHardwareDataType"):
			return `{"SPHardwareDataType":[{"machine_name":"MacBook Pro","chip_type":"Apple M3 Pro"}]}`, nil
		case name == "system_profiler":
			return "Displays:\n  Color LCD:\n    UI Looks like: 1728 x 1117 @ 120.00Hz\n", nil
		case name == "sw_vers":
			return "26.1\n", nil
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

func TestCollectFullReportsFirstPMSetFailure(t *testing.T) {
	pmset := ""
	c := stubStatusCommands(t, &pmset, map[string]bool{"pmset": true})
	if _, err := c.Collect(); err == nil || !strings.Contains(err.Error(), "pmset") {
		t.Fatalf("Collect() error = %v, want the pmset failure: there is no earlier reading to show", err)
	}
}

func TestCollectFullKeepsHardwareWhenItsCommandsFail(t *testing.T) {
	pmset := ""
	failing := map[string]bool{}
	c := stubStatusCommands(t, &pmset, failing)

	first, _ := c.Collect()
	if hw := first.Hardware; hw.Model != "MacBook Pro" || hw.OSVersion != "macOS 26.1" || hw.RefreshRate != "120Hz" {
		t.Fatalf("first read = %#v, want every field", hw)
	}

	failing["system_profiler"], failing["sw_vers"] = true, true
	expired := time.Now().Add(-11 * time.Minute)
	c.lastHWAt = expired
	second, _ := c.Collect()
	want := first.Hardware
	want.readFailed = true
	if second.Hardware != want {
		t.Fatalf("hardware after a failed refresh = %#v, want %#v", second.Hardware, want)
	}
	if !c.lastHWAt.Equal(expired) {
		t.Fatal("a failed hardware read waits ten minutes to try again")
	}
}
