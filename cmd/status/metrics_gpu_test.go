package main

import (
	"context"
	"runtime"
	"slices"
	"testing"
	"time"
)

func TestReadMacGPUInfoUsesReadableVendor(t *testing.T) {
	origRunCmd, origCommandExists := runCmd, commandExists
	t.Cleanup(func() {
		runCmd, commandExists = origRunCmd, origCommandExists
	})
	commandExists = func(string) bool { return true }

	tests := []struct {
		vendor string
		want   string
	}{
		{vendor: "sppci_vendor_Apple", want: "Apple"},
		{vendor: "Intel", want: "Intel"},
		{vendor: "", want: ""},
	}
	for _, tt := range tests {
		t.Run(tt.vendor, func(t *testing.T) {
			runCmd = func(context.Context, string, ...string) (string, error) {
				return `{"SPDisplaysDataType": [{"_name": "GPU", "spdisplays_vendor": "` + tt.vendor + `"}]}`, nil
			}

			gpus, err := readMacGPUInfoWith(nil)
			if err != nil {
				t.Fatalf("readMacGPUInfoWith() error = %v", err)
			}
			if len(gpus) != 1 || gpus[0].Note != tt.want {
				t.Fatalf("GPUs = %+v, want one with note %q", gpus, tt.want)
			}
		})
	}
}

func TestCollectGPUReadsUsageEveryTime(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("GPU usage is only read on darwin")
	}
	now := time.Now()
	usage := 0.0
	c := &Collector{
		cachedGPU:    []GPUStatus{{Name: "Apple M3 Max", Usage: -1, CoreCount: 40}},
		lastGPUAt:    now,
		readGPUUsage: func() float64 { return usage },
	}
	for _, usage = range []float64{0, 59, -1} {
		gpus, err := c.collectGPUWith(now, nil)
		if err != nil || len(gpus) != 1 || gpus[0].Usage != usage || gpus[0].CoreCount != 40 {
			t.Fatalf("GPUs = %+v, %v, want usage %v", gpus, err, usage)
		}
	}
}

func TestGPUPlaceholdersReportNoUsage(t *testing.T) {
	origRunCmd, origCommandExists := runCmd, commandExists
	t.Cleanup(func() {
		runCmd, commandExists = origRunCmd, origCommandExists
	})
	for _, tc := range []struct {
		name     string
		tools    []string
		profiler string
	}{
		{name: "No GPU metrics available"},
		{name: "GPU read failed", tools: []string{"nvidia-smi"}},
		{name: "GPU info unavailable", tools: []string{"system_profiler"}, profiler: `{}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if tc.profiler != "" && runtime.GOOS != "darwin" {
				t.Skip("system_profiler is only read on darwin")
			}
			commandExists = func(name string) bool { return slices.Contains(tc.tools, name) }
			runCmd = func(context.Context, string, ...string) (string, error) { return tc.profiler, nil }

			gpus, err := new(Collector).collectGPUWith(time.Now(), nil)
			if err != nil || len(gpus) != 1 || gpus[0].Name != tc.name || gpus[0].Usage != -1 {
				t.Fatalf("GPUs = %+v, %v, want %q with usage -1", gpus, err, tc.name)
			}
		})
	}
}
