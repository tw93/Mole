package main

import (
	"errors"
	"testing"
	"time"

	"github.com/shirou/gopsutil/v4/net"
)

func TestNetworkRatesAcrossLongWatchIntervals(t *testing.T) {
	const mib = 1 << 20
	base := time.Now()
	c := Collector{cachedNetIPs: map[string]string{}}
	stats := []net.IOCountersStat{{Name: "en0"}, {Name: "en1"}}
	old := ioCountersFunc
	t.Cleanup(func() { ioCountersFunc = old })
	ioCountersFunc = func(bool) ([]net.IOCountersStat, error) { return stats, nil }

	c.lastNetIPAt = base
	c.collectNetwork(base)
	for tick := 1; tick <= 2; tick++ {
		now := base.Add(time.Duration(tick) * 90 * time.Second)
		c.lastNetIPAt = now
		stats[0].BytesRecv += 90 * mib
		stats[0].BytesSent += 180 * mib
		if tick == 1 {
			stats = stats[:1]
		} else {
			stats = append(stats, net.IOCountersStat{Name: "en1", BytesRecv: 900 * mib})
		}
		got := c.collectNetwork(now)
		if len(got) != 1 || got[0].Name != "en0" || got[0].RxRateMBs != 1 || got[0].TxRateMBs != 2 {
			t.Errorf("tick %d: want only en0 at 1 MiB/s down and 2 MiB/s up, got %+v", tick, got)
		}
	}
}

func TestNetworkRatesUseEachInterfacesLastSample(t *testing.T) {
	const mib = 1 << 20
	interfaceStats := func(name string, rx, tx uint64) net.IOCountersStat {
		return net.IOCountersStat{Name: name, BytesRecv: rx * mib, BytesSent: tx * mib}
	}
	primary := "en0"
	peer := "en1"
	for _, tc := range []struct {
		name  string
		omit  bool
		fail  bool
		reset bool
	}{
		{name: "present throughout"},
		{name: "missing from a successful sample", omit: true},
		{name: "failed collection", fail: true},
		{name: "reset while missing", omit: true, reset: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			base := time.Now()
			c := Collector{cachedNetIPs: map[string]string{}, lastNetIPAt: base}
			old := ioCountersFunc
			t.Cleanup(func() { ioCountersFunc = old })
			var stats []net.IOCountersStat
			var err error
			ioCountersFunc = func(bool) ([]net.IOCountersStat, error) { return stats, err }
			stats = []net.IOCountersStat{interfaceStats(primary, 10, 20), interfaceStats(peer, 100, 100)}
			initial := c.collectNetwork(base)
			if len(initial) != 2 || initial[0].RxRateMBs != 0 || initial[1].RxRateMBs != 0 {
				t.Fatalf("initial sample should establish a baseline: %+v", initial)
			}
			stats = []net.IOCountersStat{interfaceStats(peer, 102, 103)}
			if !tc.omit {
				stats = append(stats, interfaceStats(primary, 11, 24))
			}
			if tc.fail {
				err = errors.New("synthetic collection error")
			}
			middle := c.collectNetwork(base.Add(time.Second))
			if tc.fail && len(middle) != 0 {
				t.Fatalf("failed collection should have no rows: %+v", middle)
			}
			err = nil
			rx, tx := uint64(12), uint64(28)
			wantRx, wantTx := 1.0, 4.0
			if tc.reset {
				rx, tx, wantRx, wantTx = 0, 0, 0, 0
			}
			stats = []net.IOCountersStat{interfaceStats(primary, rx, tx), interfaceStats(peer, 104, 106)}
			stats = append(stats, interfaceStats("en2", 8192, 4096))
			rates := make(map[string]NetworkStatus)
			for _, row := range c.collectNetwork(base.Add(2 * time.Second)) {
				rates[row.Name] = row
			}
			if len(rates) != 2 {
				t.Fatalf("new interface should establish a baseline without publishing cumulative counters: %+v", rates)
			}
			if got := rates[peer]; got.RxRateMBs != 2 || got.TxRateMBs != 3 {
				t.Errorf("peer rates = (%g, %g), want (2, 3)", got.RxRateMBs, got.TxRateMBs)
			}
			if got := rates[primary]; got.RxRateMBs != wantRx || got.TxRateMBs != wantTx {
				t.Errorf("returning interface rates = (%g, %g), want (%g, %g)", got.RxRateMBs, got.TxRateMBs, wantRx, wantTx)
			}
			stats = []net.IOCountersStat{interfaceStats("en2", 8193, 4098)}
			next := c.collectNetwork(base.Add(3 * time.Second))
			if len(next) != 1 || next[0].Name != "en2" || next[0].RxRateMBs != 1 || next[0].TxRateMBs != 2 {
				t.Fatalf("new interface's second sample = %+v", next)
			}
		})
	}
}

func TestNetworkRatesForSubsecondSamples(t *testing.T) {
	base := time.Unix(100, 0)
	c := Collector{cachedNetIPs: map[string]string{}, lastNetIPAt: base}
	stats := []net.IOCountersStat{{Name: "en0", BytesRecv: 1 << 20, BytesSent: 2 << 20}}
	old := ioCountersFunc
	t.Cleanup(func() { ioCountersFunc = old })
	ioCountersFunc = func(bool) ([]net.IOCountersStat, error) { return stats, nil }
	c.collectNetwork(base)

	// Each poll transfers 256 KiB down and 64 KiB up. Only the first
	// interval needs the 100 ms floor to avoid inflating burst rates.
	now := base
	for _, step := range []struct {
		interval time.Duration
		down, up float64
	}{
		{25 * time.Millisecond, 2.5, 0.625},
		{250 * time.Millisecond, 1, 0.25},
	} {
		now = now.Add(step.interval)
		stats[0].BytesRecv += 256 << 10
		stats[0].BytesSent += 64 << 10
		got := c.collectNetwork(now)
		if len(got) != 1 || got[0].RxRateMBs != step.down || got[0].TxRateMBs != step.up {
			t.Errorf("after %v: got %+v, want %g down and %g up (MiB/s)", step.interval, got, step.down, step.up)
		}
	}
}
