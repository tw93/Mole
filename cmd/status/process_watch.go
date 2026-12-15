package main

import (
	"sort"
	"time"
)

type ProcessWatchOptions struct {
	Enabled      bool
	CPUThreshold float64
	Window       time.Duration
}

type ProcessWatchConfig struct {
	Enabled      bool    `json:"enabled"`
	CPUThreshold float64 `json:"cpu_threshold"`
	Window       string  `json:"window"`
}

type ProcessAlert struct {
	PID         int       `json:"pid"`
	Name        string    `json:"name"`
	Command     string    `json:"command,omitempty"`
	CPU         float64   `json:"cpu"`
	Threshold   float64   `json:"threshold"`
	Window      string    `json:"window"`
	TriggeredAt time.Time `json:"triggered_at"`
	Status      string    `json:"status"`
}

// trackedProcess is a process at or above the CPU threshold.
type trackedProcess struct {
	info        ProcessInfo
	firstAbove  time.Time
	triggeredAt time.Time
	seen        uint64 // the Update generation that last saw it above
}

type processIdentity struct {
	pid     int
	ppid    int
	command string
}

type ProcessWatcher struct {
	options    ProcessWatchOptions
	tracks     map[processIdentity]*trackedProcess
	generation uint64
}

func NewProcessWatcher(options ProcessWatchOptions) *ProcessWatcher {
	return &ProcessWatcher{
		options: options,
		tracks:  make(map[processIdentity]*trackedProcess),
	}
}

func (o ProcessWatchOptions) SnapshotConfig() ProcessWatchConfig {
	return ProcessWatchConfig{
		Enabled:      o.Enabled,
		CPUThreshold: o.CPUThreshold,
		Window:       o.Window.String(),
	}
}

func (w *ProcessWatcher) Update(now time.Time, processes []ProcessInfo) []ProcessAlert {
	if w == nil || !w.options.Enabled {
		return nil
	}

	// Only a process at or above the threshold has state worth keeping: one
	// below it has no start time and no trigger, which is also what a process
	// seen for the first time starts with. So a process that drops below the
	// threshold loses its track, and the watcher holds a few tracks instead of
	// one per running process, rebuilt every sample.
	w.generation++
	for _, proc := range processes {
		if proc.PID <= 0 || proc.CPU < w.options.CPUThreshold {
			continue
		}
		key := processIdentity{
			pid:     proc.PID,
			ppid:    proc.PPID,
			command: proc.Command,
		}
		track, ok := w.tracks[key]
		if !ok {
			track = &trackedProcess{firstAbove: now}
			w.tracks[key] = track
		}
		track.info = proc
		track.seen = w.generation
		if now.Sub(track.firstAbove) >= w.options.Window && track.triggeredAt.IsZero() {
			track.triggeredAt = now
		}
	}

	for key, track := range w.tracks {
		if track.seen != w.generation {
			delete(w.tracks, key)
		}
	}

	return w.Snapshot()
}

func (w *ProcessWatcher) Snapshot() []ProcessAlert {
	if w == nil || !w.options.Enabled {
		return nil
	}

	// Empty but not nil, so JSON keeps printing [] rather than null.
	alerts := make([]ProcessAlert, 0)
	for _, track := range w.tracks {
		if track.triggeredAt.IsZero() {
			continue
		}

		alerts = append(alerts, ProcessAlert{
			PID:         track.info.PID,
			Name:        track.info.Name,
			Command:     track.info.Command,
			CPU:         track.info.CPU,
			Threshold:   w.options.CPUThreshold,
			Window:      w.options.Window.String(),
			TriggeredAt: track.triggeredAt,
			Status:      "active",
		})
	}

	if len(alerts) > 1 {
		sort.Slice(alerts, func(i, j int) bool {
			if alerts[i].Status != alerts[j].Status {
				return alerts[i].Status == "active"
			}
			if !alerts[i].TriggeredAt.Equal(alerts[j].TriggeredAt) {
				return alerts[i].TriggeredAt.Before(alerts[j].TriggeredAt)
			}
			if alerts[i].CPU != alerts[j].CPU {
				return alerts[i].CPU > alerts[j].CPU
			}
			return alerts[i].PID < alerts[j].PID
		})
	}

	return alerts
}
