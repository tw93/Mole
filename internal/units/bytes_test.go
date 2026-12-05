package units

import (
	"math"
	"strings"
	"testing"
)

func TestBytesSI(t *testing.T) {
	tests := []struct {
		input int64
		want  string
	}{
		{-100, "0 B"},
		{0, "0 B"},
		{512, "512 B"},
		{999, "999 B"},
		{1000, "1.0 kB"},
		{1500, "1.5 kB"},
		{10000, "10.0 kB"},
		{999949, "999.9 kB"},
		{999960, "1.0 MB"},
		{999999, "1.0 MB"},
		{1000000, "1.0 MB"},
		{1500000, "1.5 MB"},
		{999950000, "1.0 GB"},
		{1000000000, "1.0 GB"},
		{999999999999, "1.0 TB"},
		{1000000000000, "1.0 TB"},
		{1000000000000000, "1.0 PB"},
	}

	for _, tt := range tests {
		got := BytesSI(tt.input)
		if got != tt.want {
			t.Errorf("BytesSI(%d) = %q, want %q", tt.input, got, tt.want)
		}
	}
}

func TestBytesBin(t *testing.T) {
	tests := []struct {
		name  string
		input uint64
		want  string
	}{
		{"zero", 0, "0 B"},
		{"one byte", 1, "1 B"},
		{"1023 bytes", 1023, "1023 B"},

		{"exactly 1KB", 1 << 10, "1.0 KB"},
		{"just over 1KB", (1 << 10) + 1, "1.0 KB"},
		{"1.5KB", 1536, "1.5 KB"},

		{"largest that prints in KB", 1048524, "1023.9 KB"},
		{"just under 1MB", (1 << 20) - 1, "1.0 MB"},
		{"exactly 1MB", 1 << 20, "1.0 MB"},
		{"just over 1MB", (1 << 20) + 1, "1.0 MB"},
		{"500MB", 500 << 20, "500.0 MB"},

		{"largest that prints in MB", 1073689395, "1023.9 MB"},
		{"just under 1GB", (1 << 30) - 1, "1.0 GB"},
		{"exactly 1GB", 1 << 30, "1.0 GB"},
		{"just over 1GB", (1 << 30) + 1, "1.0 GB"},
		{"100GB", 100 << 30, "100.0 GB"},

		{"just under 1TB", (1 << 40) - 1, "1.0 TB"},
		{"exactly 1TB", 1 << 40, "1.0 TB"},
		{"just over 1TB", (1 << 40) + 1, "1.0 TB"},
		{"2TB", 2 << 40, "2.0 TB"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := BytesBin(tt.input)
			if got != tt.want {
				t.Errorf("BytesBin(%d) = %q, want %q", tt.input, got, tt.want)
			}
		})
	}
}

func TestBytesBinShort(t *testing.T) {
	tests := []struct {
		name  string
		input uint64
		want  string
	}{
		{"zero", 0, "0"},
		{"one byte", 1, "1"},
		{"999 bytes", 999, "999"},

		{"exactly 1KB", 1 << 10, "1K"},
		{"just under 1KB", (1 << 10) - 1, "1023"},
		{"1.5KB rounds to 2K", 1536, "2K"},
		{"999KB", 999 << 10, "999K"},

		{"exactly 1MB", 1 << 20, "1M"},
		{"largest that prints in K", 1048063, "1023K"},
		{"first that steps up to M", 1048064, "1M"},
		{"just under 1MB", (1 << 20) - 1, "1M"},
		{"500MB", 500 << 20, "500M"},

		{"exactly 1GB", 1 << 30, "1G"},
		{"just under 1GB", (1 << 30) - 1, "1G"},
		{"100GB", 100 << 30, "100G"},

		{"exactly 1TB", 1 << 40, "1T"},
		{"just under 1TB", (1 << 40) - 1, "1T"},
		{"2TB", 2 << 40, "2T"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := BytesBinShort(tt.input)
			if got != tt.want {
				t.Errorf("BytesBinShort(%d) = %q, want %q", tt.input, got, tt.want)
			}
		})
	}
}

func TestBytesBinCompact(t *testing.T) {
	tests := []struct {
		name  string
		input uint64
		want  string
	}{
		{"zero", 0, "0"},
		{"one byte", 1, "1"},
		{"1023 bytes", 1023, "1023"},

		{"exactly 1KB", 1 << 10, "1.0K"},
		{"1.5KB", 1536, "1.5K"},

		{"largest that prints in K", 1048524, "1023.9K"},
		{"just under 1MB", (1 << 20) - 1, "1.0M"},
		{"exactly 1MB", 1 << 20, "1.0M"},
		{"500MB", 500 << 20, "500.0M"},

		{"just under 1GB", (1 << 30) - 1, "1.0G"},
		{"exactly 1GB", 1 << 30, "1.0G"},
		{"100GB", 100 << 30, "100.0G"},

		{"just under 1TB", (1 << 40) - 1, "1.0T"},
		{"exactly 1TB", 1 << 40, "1.0T"},
		{"2TB", 2 << 40, "2.0T"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := BytesBinCompact(tt.input)
			if got != tt.want {
				t.Errorf("BytesBinCompact(%d) = %q, want %q", tt.input, got, tt.want)
			}
		})
	}
}

func FuzzBytesSI(f *testing.F) {
	for _, seed := range []int64{
		math.MinInt64, -1, 0, 1, 999, 1000, 999949, 999950, 999999,
		1000000, 999950000, 999999999999, math.MaxInt64 - 1, math.MaxInt64,
	} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, n int64) {
		got := BytesSI(n)
		if got == "" {
			t.Fatalf("BytesSI(%d) returned empty string", n)
		}
		if n < 0 && got != "0 B" {
			t.Fatalf("BytesSI(%d) = %q, want 0 B", n, got)
		}
		if strings.HasPrefix(got, "1000.0 ") {
			t.Fatalf("BytesSI(%d) = %q failed to step up unit", n, got)
		}
		if !strings.HasSuffix(got, "B") {
			t.Fatalf("BytesSI(%d) = %q missing B suffix", n, got)
		}
	})
}

func FuzzBytesBin(f *testing.F) {
	for _, seed := range []uint64{
		0, 1, 1023, 1024, 1048063, 1048064, 1048524, (1 << 20) - 1, 1 << 20,
		(1 << 30) - 1, 1 << 30, (1 << 40) - 1, 1 << 40, math.MaxUint64,
	} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, v uint64) {
		bin := BytesBin(v)
		short := BytesBinShort(v)
		compact := BytesBinCompact(v)
		if bin == "" || short == "" || compact == "" {
			t.Fatalf("empty formatting for %d: %q %q %q", v, bin, short, compact)
		}
		// Below TB, rounding must step up instead of printing 1024.0 of a smaller unit.
		if v < 1<<40 {
			for _, bad := range []string{"1024.0 KB", "1024.0 MB", "1024.0 GB"} {
				if bin == bad {
					t.Fatalf("BytesBin(%d) = %q failed to step up", v, bin)
				}
			}
			for _, bad := range []string{"1024K", "1024M", "1024G"} {
				if short == bad {
					t.Fatalf("BytesBinShort(%d) = %q failed to step up", v, short)
				}
			}
			for _, bad := range []string{"1024.0K", "1024.0M", "1024.0G"} {
				if compact == bad {
					t.Fatalf("BytesBinCompact(%d) = %q failed to step up", v, compact)
				}
			}
		}
	})
}
