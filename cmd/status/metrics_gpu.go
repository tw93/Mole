package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	systemProfilerTimeout = 4 * time.Second
	macGPUInfoTTL         = 10 * time.Minute
	macGPUUsageTTL        = 5 * time.Second
	powermetricsTimeout   = 2 * time.Second
)

// Regex for GPU usage parsing.
var (
	gpuActiveResidencyRe = regexp.MustCompile(`GPU HW active residency:\s+([\d.]+)%`)
	gpuIdleResidencyRe   = regexp.MustCompile(`GPU idle residency:\s+([\d.]+)%`)
)

type displaysProfilerReader struct {
	dataTypes []string
	once      sync.Once
	out       string
	sections  map[string]json.RawMessage
	err       error
}

func (r *displaysProfilerReader) read() (string, error) {
	r.once.Do(func() {
		if !commandExists("system_profiler") {
			r.err = errors.New("system_profiler unavailable")
			return
		}
		args := make([]string, 0, len(r.dataTypes)+1)
		args = append(args, "-json")
		if len(r.dataTypes) > 0 {
			args = append(args, r.dataTypes...)
		} else {
			args = append(args, "SPDisplaysDataType")
		}
		ctx, cancel := context.WithTimeout(context.Background(), systemProfilerTimeout)
		defer cancel()
		r.out, r.err = runCmd(ctx, "system_profiler", args...)
		if r.err == nil && r.out != "" {
			var parsed map[string]json.RawMessage
			if json.Unmarshal([]byte(r.out), &parsed) == nil {
				r.sections = parsed
			}
		}
	})
	return r.out, r.err
}

func (r *displaysProfilerReader) sectionRaw(key string) (json.RawMessage, bool) {
	if r == nil {
		return nil, false
	}
	if _, err := r.read(); err != nil {
		return nil, false
	}
	raw, ok := r.sections[key]
	if !ok || len(raw) == 0 {
		return nil, false
	}
	return raw, true
}

func (r *displaysProfilerReader) sectionJSON(key string) (string, bool) {
	raw, ok := r.sectionRaw(key)
	if !ok {
		return "", false
	}
	return `{"` + key + `":` + string(raw) + `}`, true
}

func (c *Collector) collectGPUWith(now time.Time, dp *displaysProfilerReader) ([]GPUStatus, error) {
	if runtime.GOOS == "darwin" {
		// Static GPU info (cached 10 min).
		if len(c.cachedGPU) == 0 || c.lastGPUAt.IsZero() || now.Sub(c.lastGPUAt) >= macGPUInfoTTL {
			if gpus, err := readMacGPUInfoWith(dp); err == nil && len(gpus) > 0 {
				c.cachedGPU = gpus
				c.lastGPUAt = now
			}
		}

		// Real-time GPU usage.
		if len(c.cachedGPU) > 0 {
			usage := c.getMacGPUUsage(now)
			result := make([]GPUStatus, len(c.cachedGPU))
			copy(result, c.cachedGPU)
			// Apply usage to first GPU (Apple Silicon).
			if len(result) > 0 {
				result[0].Usage = usage
			}
			return result, nil
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 600*time.Millisecond)
	defer cancel()

	if !commandExists("nvidia-smi") {
		return []GPUStatus{{
			Name: "No GPU metrics available",
			Note: "Install nvidia-smi or use platform-specific metrics",
		}}, nil
	}

	out, err := runCmd(ctx, "nvidia-smi", "--query-gpu=utilization.gpu,memory.used,memory.total,name", "--format=csv,noheader,nounits")
	if err != nil {
		return nil, err
	}

	var gpus []GPUStatus
	for line := range strings.Lines(strings.TrimSpace(out)) {
		fields := strings.Split(line, ",")
		if len(fields) < 4 {
			continue
		}
		util, _ := strconv.ParseFloat(strings.TrimSpace(fields[0]), 64)
		memUsed, _ := strconv.ParseFloat(strings.TrimSpace(fields[1]), 64)
		memTotal, _ := strconv.ParseFloat(strings.TrimSpace(fields[2]), 64)
		name := strings.TrimSpace(fields[3])

		gpus = append(gpus, GPUStatus{
			Name:        name,
			Usage:       util,
			MemoryUsed:  memUsed,
			MemoryTotal: memTotal,
		})
	}

	if len(gpus) == 0 {
		return []GPUStatus{{
			Name: "GPU read failed",
			Note: "Verify nvidia-smi availability",
		}}, nil
	}

	return gpus, nil
}

func readMacGPUInfoWith(dp *displaysProfilerReader) ([]GPUStatus, error) {
	var out string
	var err error
	if dp != nil {
		out, err = dp.read()
	} else {
		if !commandExists("system_profiler") {
			return nil, errors.New("system_profiler unavailable")
		}
		ctx, cancel := context.WithTimeout(context.Background(), systemProfilerTimeout)
		defer cancel()
		out, err = runCmd(ctx, "system_profiler", "-json", "SPDisplaysDataType")
	}
	if err != nil {
		return nil, err
	}

	var data struct {
		Displays []struct {
			Name   string `json:"_name"`
			VRAM   string `json:"spdisplays_vram"`
			Vendor string `json:"spdisplays_vendor"`
			Metal  string `json:"spdisplays_metal"`
			Cores  string `json:"sppci_cores"`
		} `json:"SPDisplaysDataType"`
	}
	if err := json.Unmarshal([]byte(out), &data); err != nil {
		return nil, err
	}

	var gpus []GPUStatus
	for _, d := range data.Displays {
		if d.Name == "" {
			continue
		}
		noteParts := []string{}
		if d.VRAM != "" {
			noteParts = append(noteParts, "VRAM "+d.VRAM)
		}
		if d.Metal != "" {
			noteParts = append(noteParts, d.Metal)
		}
		// system_profiler reports some vendors as identifiers, such as sppci_vendor_Apple.
		if vendor := strings.TrimPrefix(d.Vendor, "sppci_vendor_"); vendor != "" {
			noteParts = append(noteParts, vendor)
		}
		note := strings.Join(noteParts, " · ")
		coreCount, _ := strconv.Atoi(d.Cores)
		gpus = append(gpus, GPUStatus{
			Name:      d.Name,
			Usage:     -1, // Will be updated with real-time data
			CoreCount: coreCount,
			Note:      note,
		})
	}

	if len(gpus) == 0 {
		return []GPUStatus{{
			Name: "GPU info unavailable",
			Note: "Unable to parse system_profiler output",
		}}, nil
	}

	return gpus, nil
}

func (c *Collector) getMacGPUUsage(now time.Time) float64 {
	if !c.lastGPUUsageAt.IsZero() && now.Sub(c.lastGPUUsageAt) < macGPUUsageTTL {
		return c.cachedGPUUsage
	}

	usage := getMacGPUUsage()
	c.cachedGPUUsage = usage
	c.lastGPUUsageAt = now
	return usage
}

// getMacGPUUsage reads GPU active residency from powermetrics.
func getMacGPUUsage() float64 {
	// powermetrics requires root privileges; avoid spawning a doomed subprocess.
	if os.Geteuid() != 0 {
		return -1
	}
	ctx, cancel := context.WithTimeout(context.Background(), powermetricsTimeout)
	defer cancel()

	// powermetrics may require root.
	out, err := runCmd(ctx, "powermetrics", "--samplers", "gpu_power", "-i", "500", "-n", "1")
	if err != nil {
		return -1
	}

	// Parse "GPU HW active residency: X.XX%".
	matches := gpuActiveResidencyRe.FindStringSubmatch(out)
	if len(matches) >= 2 {
		usage, err := strconv.ParseFloat(matches[1], 64)
		if err == nil {
			return usage
		}
	}

	// Fallback: parse idle residency and derive active.
	matchesIdle := gpuIdleResidencyRe.FindStringSubmatch(out)
	if len(matchesIdle) >= 2 {
		idle, err := strconv.ParseFloat(matchesIdle[1], 64)
		if err == nil {
			return 100.0 - idle
		}
	}

	return -1
}
