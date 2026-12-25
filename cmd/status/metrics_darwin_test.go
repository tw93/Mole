//go:build darwin

package main

import (
	"crypto/rand"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	gopsutilnet "github.com/shirou/gopsutil/v4/net"
	"golang.org/x/sys/unix"
)

func TestDarwinHostInfoParity(t *testing.T) {
	start := time.Now()
	got := collectDarwinHostInfo(true)
	ref := collectGopsutilHostInfo(true)
	elapsed := time.Since(start)

	if got.Hostname != ref.Hostname {
		t.Fatalf("Hostname = %q, want %q", got.Hostname, ref.Hostname)
	}
	if got.Platform != ref.Platform {
		t.Fatalf("Platform = %q, want %q", got.Platform, ref.Platform)
	}
	if got.PlatformVersion != ref.PlatformVersion {
		t.Fatalf("PlatformVersion = %q, want %q", got.PlatformVersion, ref.PlatformVersion)
	}
	maxUptimeDiff := int64(elapsed.Seconds()) + 2
	diff := int64(got.Uptime) - int64(ref.Uptime)
	if diff < -maxUptimeDiff || diff > maxUptimeDiff {
		t.Fatalf("Uptime = %d, want within %ds of %d", got.Uptime, maxUptimeDiff, ref.Uptime)
	}
	if got.Procs == 0 || ref.Procs == 0 {
		t.Fatalf("Procs zero: got=%d ref=%d", got.Procs, ref.Procs)
	}
	procTol := max(int64(16), int64(ref.Procs)/10)
	procDiff := int64(got.Procs) - int64(ref.Procs)
	if procDiff < -procTol || procDiff > procTol {
		t.Fatalf("Procs = %d, want within %d of %d", got.Procs, procTol, ref.Procs)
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

func TestScanTrashSizeCountsAPFSClonesOnce(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	trash := filepath.Join(home, ".Trash")
	for _, sub := range []string{"a", "b", "c"} {
		if err := os.MkdirAll(filepath.Join(trash, sub), 0o700); err != nil {
			t.Fatal(err)
		}
	}

	const unit = 1 << 20
	orig := filepath.Join(trash, "a", "orig.bin")
	clone1 := filepath.Join(trash, "b", "clone1.bin")
	clone2 := filepath.Join(trash, "b", "clone2.bin")
	edited := filepath.Join(trash, "c", "edited.bin")
	plain := filepath.Join(trash, "c", "plain.bin")

	for _, p := range []string{orig, plain} {
		data := make([]byte, unit)
		if _, err := rand.Read(data); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, data, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, dst := range []string{clone1, clone2, edited} {
		if err := unix.Clonefile(orig, dst, 0); err != nil {
			if errors.Is(err, unix.ENOTSUP) || errors.Is(err, unix.EXDEV) {
				t.Skipf("volume does not support APFS clones: %v", err)
			}
			t.Fatalf("clonefile %s: %v", dst, err)
		}
	}
	rw, err := os.OpenFile(edited, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := rw.WriteAt([]byte{0xAA}, 100); err != nil {
		_ = rw.Close()
		t.Fatal(err)
	}
	if err := rw.Close(); err != nil {
		t.Fatal(err)
	}

	size, approx := scanTrashSize()
	if approx {
		t.Fatalf("scanTrashSize() approx = true, want false")
	}
	// orig + clone1 + clone2 share all blocks (counted once); edited owns blocks
	// and counts in full alongside plain.
	const want = uint64(3 * unit)
	if size != want {
		t.Fatalf("scanTrashSize() = %d, want %d (shared APFS clones counted once)", size, want)
	}
}
