package main

import (
	"context"
	"testing"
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
