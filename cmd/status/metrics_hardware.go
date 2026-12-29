package main

import (
	"context"
	"encoding/json"
	"fmt"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var readOSProductVersionFunc func() (string, error)

// collectHardwareStatic runs the slow subprocess half of the hardware card.
// collectFull schedules it inside its concurrent burst; finishHardware fills
// the fields that depend on that burst's memory and disk results.
func collectHardwareStatic() HardwareInfo {
	return collectHardwareStaticWith(nil)
}

func collectHardwareStaticWith(dp *displaysProfilerReader) HardwareInfo {
	return collectHardwareStaticWithProfilers(dp, dp, HardwareInfo{})
}

// collectHardwareStaticWithProfilers keeps a field of previous when the command
// that reads it fails. An empty answer from a command that worked replaces it.
func collectHardwareStaticWithProfilers(dp, hwProfiler *displaysProfilerReader, previous HardwareInfo) HardwareInfo {
	if runtime.GOOS != "darwin" {
		return HardwareInfo{
			Model:       "Unknown",
			CPUModel:    runtime.GOARCH,
			OSVersion:   runtime.GOOS,
			RefreshRate: "",
		}
	}

	// The three probes are independent, so they run at once; each keeps its
	// own timeout and the card waits only for the slowest one.
	var (
		model, cpuModel        = previous.Model, previous.CPUModel
		osVersion, refreshRate = previous.OSVersion, previous.RefreshRate
		readFailed             atomic.Bool
		wg                     sync.WaitGroup
	)

	// Model and CPU from system_profiler (reuse batched JSON when available).
	wg.Go(func() {
		if hwProfiler != nil {
			if raw, ok := hwProfiler.sectionRaw("SPHardwareDataType"); ok {
				if name, chip := parseHardwareModelJSON(raw); name != "" || chip != "" {
					model, cpuModel = name, chip
					return
				}
			}
		}
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		out, err := runCmd(ctx, "system_profiler", "SPHardwareDataType")
		if err != nil {
			readFailed.Store(true)
			return
		}
		model, cpuModel = parseHardwareModel(out)
	})

	wg.Go(func() {
		if readOSProductVersionFunc != nil {
			if ver, err := readOSProductVersionFunc(); err == nil && strings.TrimSpace(ver) != "" {
				osVersion = "macOS " + strings.TrimSpace(ver)
				return
			}
		}
		ctx, cancel := context.WithTimeout(context.Background(), 1*time.Second)
		defer cancel()
		out, err := runCmd(ctx, "sw_vers", "-productVersion")
		if err != nil {
			readFailed.Store(true)
			return
		}
		osVersion = "macOS " + strings.TrimSpace(out)
	})

	// Get refresh rate from display info (reuses the shared SPDisplaysDataType read when provided).
	wg.Go(func() {
		var out string
		var err error
		if dp != nil {
			out, err = dp.read()
		} else {
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			out, err = runCmd(ctx, "system_profiler", "-detailLevel", "mini", "SPDisplaysDataType")
		}
		if err != nil {
			readFailed.Store(true)
			return
		}
		refreshRate = parseRefreshRate(out)
	})

	wg.Wait()

	return HardwareInfo{
		Model:       model,
		CPUModel:    cpuModel,
		OSVersion:   osVersion,
		RefreshRate: refreshRate,
		readFailed:  readFailed.Load(),
	}
}

func parseHardwareModelJSON(raw json.RawMessage) (model, cpuModel string) {
	var items []struct {
		MachineName string `json:"machine_name"`
		ChipType    string `json:"chip_type"`
		CPUType     string `json:"cpu_type"`
	}
	if json.Unmarshal(raw, &items) != nil || len(items) == 0 {
		return "", ""
	}
	model = strings.TrimSpace(items[0].MachineName)
	cpuModel = strings.TrimSpace(items[0].ChipType)
	if cpuModel == "" {
		cpuModel = strings.TrimSpace(items[0].CPUType)
	}
	return model, cpuModel
}

// parseHardwareModel reads the model name and chip (or Intel processor name)
// from `system_profiler SPHardwareDataType`.
func parseHardwareModel(out string) (model, cpuModel string) {
	for line := range strings.Lines(out) {
		lower := strings.ToLower(strings.TrimSpace(line))
		// Prefer "Model Name" over "Model Identifier".
		if strings.Contains(lower, "model name:") {
			parts := strings.Split(line, ":")
			if len(parts) == 2 {
				model = strings.TrimSpace(parts[1])
			}
		}
		if strings.Contains(lower, "chip:") {
			parts := strings.Split(line, ":")
			if len(parts) == 2 {
				cpuModel = strings.TrimSpace(parts[1])
			}
		}
		if strings.Contains(lower, "processor name:") && cpuModel == "" {
			parts := strings.Split(line, ":")
			if len(parts) == 2 {
				cpuModel = strings.TrimSpace(parts[1])
			}
		}
	}
	return model, cpuModel
}

func finishHardware(hw HardwareInfo, totalRAM uint64, disks []DiskStatus) HardwareInfo {
	hw.TotalRAM = humanBytes(totalRAM)
	hw.DiskSize = "Unknown"
	if disk, ok := rootDisk(disks); runtime.GOOS == "darwin" && ok {
		hw.DiskSize = humanBytes(disk.Total)
	}
	return hw
}

// parseRefreshRate extracts the highest refresh rate from system_profiler display output.
func parseRefreshRate(output string) string {
	// The shared GPU probe returns JSON. Monitor names can advertise a
	// higher refresh rate than the active mode.
	if strings.HasPrefix(strings.TrimSpace(output), "{") {
		var report struct {
			GPUs []struct {
				Displays []struct {
					Resolution string `json:"_spdisplays_resolution"`
					Mode       string `json:"spdisplays_resolution"`
					Refresh    string `json:"spdisplays_refresh-rate"`
				} `json:"spdisplays_ndrvs"`
			} `json:"SPDisplaysDataType"`
		}
		if json.Unmarshal([]byte(output), &report) != nil {
			return ""
		}
		var modes []string
		for _, gpu := range report.GPUs {
			for _, display := range gpu.Displays {
				modes = append(modes, display.Resolution, display.Mode, display.Refresh)
			}
		}
		output = strings.Join(modes, "\n")
	}
	maxHz := 0

	for line := range strings.Lines(output) {
		// In the text probe a display name is a section heading.
		if strings.HasSuffix(strings.TrimSpace(line), ":") {
			continue
		}
		lower := strings.ToLower(line)
		// Look for patterns like "@ 60Hz", "@ 60.00Hz", or "Refresh Rate: 120 Hz".
		if strings.Contains(lower, "hz") {
			fields := strings.Fields(lower)
			for i, field := range fields {
				cleanField := strings.TrimRight(field, `",`)
				if cleanField == "hz" && i > 0 {
					if hz := parseInt(fields[i-1]); hz > maxHz && hz < 500 {
						maxHz = hz
					}
					continue
				}
				if numStr, ok := strings.CutSuffix(cleanField, "hz"); ok {
					if numStr == "" && i > 0 {
						numStr = fields[i-1]
					}
					if hz := parseInt(numStr); hz > maxHz && hz < 500 {
						maxHz = hz
					}
				}
			}
		}
	}

	if maxHz > 0 {
		return fmt.Sprintf("%dHz", maxHz)
	}
	return ""
}

// parseInt safely parses an integer from a string.
func parseInt(s string) int {
	// Trim away non-numeric padding, keep digits and '.' for decimals.
	cleaned := strings.TrimSpace(s)
	cleaned = strings.TrimLeftFunc(cleaned, func(r rune) bool {
		return (r < '0' || r > '9') && r != '.'
	})
	cleaned = strings.TrimRightFunc(cleaned, func(r rune) bool {
		return (r < '0' || r > '9') && r != '.'
	})
	if cleaned == "" {
		return 0
	}
	var num int
	if _, err := fmt.Sscanf(cleaned, "%d", &num); err != nil {
		return 0
	}
	return num
}
