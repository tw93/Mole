//go:build !windows

package main

import "testing"

func TestParsePSEtimeAndExtractExeAndName(t *testing.T) {
	cases := []struct {
		in   string
		want int64
	}{
		{"00:45", 45},
		{"05:10", 5*60 + 10},
		{"02:03:04", 2*3600 + 3*60 + 4},
		{"3-04:05:06", 3*86400 + 4*3600 + 5*60 + 6},
		{"", 0},
	}
	for _, tc := range cases {
		if got := parsePSEtime(tc.in); got != tc.want {
			t.Errorf("parsePSEtime(%q) = %d, want %d", tc.in, got, tc.want)
		}
	}

	exe, name := extractExeAndName("/Applications/Trae CN.app/Contents/MacOS/Trae CN --type=renderer")
	if name != "Trae CN" || exe != "/Applications/Trae CN.app/Contents/MacOS/Trae CN" {
		t.Errorf("extractExeAndName(.app with space) = (%q, %q)", exe, name)
	}

	exe2, name2 := extractExeAndName("/usr/local/bin/opencode serve --port 4096")
	if name2 != "opencode" || exe2 != "/usr/local/bin/opencode" {
		t.Errorf("extractExeAndName(plain) = (%q, %q)", exe2, name2)
	}
}
