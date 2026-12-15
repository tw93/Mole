//go:build darwin

package main

import (
	"testing"

	gopsutilnet "github.com/shirou/gopsutil/v4/net"
)

func TestDarwinHostInfoParity(t *testing.T) {
	got := collectDarwinHostInfo(true)
	ref := collectGopsutilHostInfo(true)

	if got.Hostname != ref.Hostname {
		t.Fatalf("Hostname = %q, want %q", got.Hostname, ref.Hostname)
	}
	if got.Platform != ref.Platform {
		t.Fatalf("Platform = %q, want %q", got.Platform, ref.Platform)
	}
	if got.PlatformVersion != ref.PlatformVersion {
		t.Fatalf("PlatformVersion = %q, want %q", got.PlatformVersion, ref.PlatformVersion)
	}
	diff := int64(got.Uptime) - int64(ref.Uptime)
	if diff < -3 || diff > 3 {
		t.Fatalf("Uptime = %d, want within 3s of %d", got.Uptime, ref.Uptime)
	}
	if got.Procs == 0 || ref.Procs == 0 {
		t.Fatalf("Procs zero: got=%d ref=%d", got.Procs, ref.Procs)
	}
	procDiff := int64(got.Procs) - int64(ref.Procs)
	if procDiff < -3 || procDiff > 3 {
		t.Fatalf("Procs = %d, want within 3 of %d", got.Procs, ref.Procs)
	}
	if skipped := collectDarwinHostInfo(false); skipped.Procs != 0 || skipped.Hostname != got.Hostname {
		t.Fatalf("countProcs=false: Procs = %d, Hostname = %q; want 0 and %q", skipped.Procs, skipped.Hostname, got.Hostname)
	}
}

func TestNetworkIOCountersDarwinParity(t *testing.T) {
	// gopsutil Darwin IOCounters parses netstat and sums per-AF rows; absolute
	// byte totals are not comparable to a single NET_RT_IFLIST2 sample. Keep
	// name coverage against gopsutil and lock byte monotonicity on our path.
	got, err := readDarwinNetIOCounters(true)
	if err != nil {
		t.Fatalf("readDarwinNetIOCounters(true) error = %v", err)
	}
	ref, err := gopsutilnet.IOCounters(true)
	if err != nil {
		t.Fatalf("gopsutil IOCounters(true) error = %v", err)
	}

	gotMap := make(map[string]gopsutilnet.IOCountersStat, len(got))
	for _, s := range got {
		gotMap[s.Name] = s
	}
	checked := 0
	for _, want := range ref {
		g, ok := gotMap[want.Name]
		if !ok {
			t.Fatalf("missing interface %q in readDarwinNetIOCounters", want.Name)
		}
		if g.PacketsRecv == 0 && want.PacketsRecv > 0 && want.Name == "lo0" {
			t.Fatalf("expected non-zero loopback packets on %q", want.Name)
		}
		checked++
	}
	if checked == 0 {
		t.Fatal("expected at least one interface")
	}

	later, err := readDarwinNetIOCounters(true)
	if err != nil {
		t.Fatalf("second readDarwinNetIOCounters(true) error = %v", err)
	}
	laterMap := make(map[string]gopsutilnet.IOCountersStat, len(later))
	for _, s := range later {
		laterMap[s.Name] = s
	}
	for _, first := range got {
		second, ok := laterMap[first.Name]
		if !ok {
			t.Fatalf("interface %q missing on second Darwin sample", first.Name)
		}
		if second.BytesRecv < first.BytesRecv {
			t.Fatalf("%s BytesRecv went backwards: %d -> %d", first.Name, first.BytesRecv, second.BytesRecv)
		}
		if second.BytesSent < first.BytesSent {
			t.Fatalf("%s BytesSent went backwards: %d -> %d", first.Name, first.BytesSent, second.BytesSent)
		}
	}

	allStats, err := readDarwinNetIOCounters(false)
	if err != nil || len(allStats) != 1 || allStats[0].Name != "all" {
		t.Fatalf("readDarwinNetIOCounters(false) = %+v, err=%v", allStats, err)
	}
}

func TestDarwinDiskPartitionsIncludesRoot(t *testing.T) {
	parts, err := readDarwinDiskPartitions(false)
	if err != nil {
		t.Fatalf("readDarwinDiskPartitions(false) error = %v", err)
	}
	foundRoot := false
	for _, p := range parts {
		if p.Mountpoint == "/" {
			foundRoot = true
			break
		}
	}
	if !foundRoot {
		t.Fatalf("root mount not found in %+v", parts)
	}
}

func BenchmarkCountDarwinProcs(b *testing.B) {
	b.ReportAllocs()
	for b.Loop() {
		if n := countDarwinProcs(); n == 0 {
			b.Fatal("expected non-zero Darwin process count")
		}
	}
}
