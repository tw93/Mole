//go:build darwin

package main

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	stdnet "net"
	"os"
	"path/filepath"
	"strconv"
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
	// gopsutil parses netstat, which reads the full byte counters. They only
	// grow, so a reading taken between two netstat runs must lie between them.
	before, err := gopsutilnet.IOCounters(true)
	if err != nil {
		t.Fatalf("gopsutil IOCounters(true) error = %v", err)
	}
	// Without PATH the netstat fallback cannot stand in for the native read.
	path := os.Getenv("PATH")
	t.Setenv("PATH", "")
	got, err := readDarwinNetIOCounters(true)
	if err != nil {
		t.Fatalf("readDarwinNetIOCounters(true) error = %v", err)
	}
	t.Setenv("PATH", path)
	ref, err := gopsutilnet.IOCounters(true)
	if err != nil {
		t.Fatalf("second gopsutil IOCounters(true) error = %v", err)
	}

	gotMap := make(map[string]gopsutilnet.IOCountersStat, len(got))
	for _, s := range got {
		gotMap[s.Name] = s
	}
	beforeMap := make(map[string]gopsutilnet.IOCountersStat, len(before))
	for _, s := range before {
		beforeMap[s.Name] = s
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
		if first, ok := beforeMap[want.Name]; ok {
			if g.BytesRecv < first.BytesRecv || g.BytesRecv > want.BytesRecv {
				t.Errorf("%s BytesRecv = %d, netstat read %d then %d", want.Name, g.BytesRecv, first.BytesRecv, want.BytesRecv)
			}
			if g.BytesSent < first.BytesSent || g.BytesSent > want.BytesSent {
				t.Errorf("%s BytesSent = %d, netstat read %d then %d", want.Name, g.BytesSent, first.BytesSent, want.BytesSent)
			}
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

func TestReadDarwinFullByteCountersKeepsValuesWhenReadFails(t *testing.T) {
	lo, err := stdnet.InterfaceByName("lo0")
	if err != nil {
		t.Fatalf("InterfaceByName(lo0) error = %v", err)
	}
	for name, tc := range map[string]struct {
		iface string
		index int
	}{
		"no such row":            {iface: "lo0", index: 0},
		"row of other interface": {iface: "en0", index: lo.Index},
	} {
		s := gopsutilnet.IOCountersStat{Name: tc.iface, BytesRecv: 7, BytesSent: 9}
		ok := readDarwinFullByteCounters(&s, uint16(tc.index))
		if ok || s.BytesRecv != 7 || s.BytesSent != 9 {
			t.Errorf("%s: ok = %v, counters = %d/%d, want false and 7/9 kept", name, ok, s.BytesRecv, s.BytesSent)
		}
	}
}

func TestParseDarwinIfmibRow(t *testing.T) {
	// struct ifmibdata holds the name at 0, ifi_ibytes at 116 and ifi_obytes
	// at 124.
	const above, below = uint64(0x0000_0005_0000_0007), uint64(0x0000_0000_ffff_fff0)
	for name, tc := range map[string]struct {
		iface      string
		size       uintptr
		recv, sent uint64
		ok         bool
	}{
		"received above 4 GiB": {iface: "en0", size: 180, recv: above, sent: below, ok: true},
		"sent above 4 GiB":     {iface: "en0", size: 180, recv: below, sent: above, ok: true},
		"132 bytes":            {iface: "en0", size: 132, recv: above, sent: above + 1, ok: true},
		"131 bytes":            {iface: "en0", size: 131, recv: above, sent: above},
		"other name":           {iface: "en1", size: 180, recv: above, sent: above},
	} {
		row := make([]byte, 180)
		copy(row, "en0")
		binary.LittleEndian.PutUint64(row[116:], tc.recv)
		binary.LittleEndian.PutUint64(row[124:], tc.sent)

		s := gopsutilnet.IOCountersStat{Name: tc.iface, BytesRecv: 7, BytesSent: 9}
		recv, sent := uint64(7), uint64(9)
		if tc.ok {
			recv, sent = tc.recv, tc.sent
		}
		ok := parseDarwinIfmibRow(&s, row, tc.size)
		if ok != tc.ok || s.BytesRecv != recv || s.BytesSent != sent {
			t.Errorf("%s: ok = %v, counters = %d/%d, want %v and %d/%d", name, ok, s.BytesRecv, s.BytesSent, tc.ok, recv, sent)
		}
	}
}

func TestNetworkRatesAcrossFailedFullCounterReads(t *testing.T) {
	const mib = 1 << 20
	// Above 4 GiB, so a cut counter can never pass for one of these.
	rx, tx := uint64(8192*mib), uint64(12288*mib)
	var loFails, allFail bool
	old := fullByteCountersFunc
	t.Cleanup(func() { fullByteCountersFunc = old })
	fullByteCountersFunc = func(s *gopsutilnet.IOCountersStat, _ uint16) bool {
		if allFail || (loFails && s.Name == "lo0") {
			return false
		}
		s.BytesRecv, s.BytesSent = rx, tx
		return true
	}

	// A netstat stand-in that prints the same counters for lo0.
	bin := t.TempDir()
	script := "#!/bin/sh\necho \"lo0 16384 <Link#1> 1 0 $LO_RX 1 0 $LO_TX 0 0\"\n"
	if err := os.WriteFile(filepath.Join(bin, "netstat"), []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin)

	// lo0 exists on every Mac; as the default route it passes the noise filter.
	base := time.Now()
	c := Collector{cachedNetIPs: map[string]string{}, lastNetIPAt: base, defaultNetInterface: "lo0"}
	for tick, step := range []struct {
		loFails, allFail bool
		rows             int
		down, up         float64
	}{
		{rows: 1},
		{rows: 1, down: 1, up: 2},
		{loFails: true},
		{rows: 1, down: 1, up: 2},
		{allFail: true, rows: 1, down: 1, up: 2},
		{rows: 1, down: 1, up: 2},
	} {
		loFails, allFail = step.loFails, step.allFail
		t.Setenv("LO_RX", strconv.FormatUint(rx, 10))
		t.Setenv("LO_TX", strconv.FormatUint(tx, 10))
		now := base.Add(time.Duration(tick) * time.Second)
		var lo []NetworkStatus
		for _, row := range c.collectNetwork(now) {
			if row.Name == "lo0" {
				lo = append(lo, row)
			}
		}
		if len(lo) != step.rows || (step.rows == 1 && (lo[0].RxRateMBs != step.down || lo[0].TxRateMBs != step.up)) {
			t.Errorf("tick %d: lo0 rows = %+v, want %d at %g down and %g up (MiB/s)", tick, lo, step.rows, step.down, step.up)
		}
		// One interface that cannot be read must not cost the others a sample.
		others := 0
		for name, sample := range c.prevNet {
			if name != "lo0" && sample.at.Equal(now) {
				others++
			}
		}
		if step.loFails && others == 0 {
			t.Errorf("tick %d: no other interface was sampled while lo0 failed", tick)
		}
		rx += mib
		tx += 2 * mib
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
