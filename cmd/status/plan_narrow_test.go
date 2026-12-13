package main

import (
	"strings"
	"testing"
)

func planNarrowStatus() model {
	cpu := CPUStatus{Usage: 41, LogicalCPU: 20}
	for i := range 20 {
		cpu.PerCore = append(cpu.PerCore, float64(i))
	}
	return model{width: 80, height: 10, cpuCores: 20, fullCollected: true,
		schedule: collectionSchedule{hasSnapshot: true}, bodyCache: &statusBodyCache{}, metrics: MetricsSnapshot{
			CPU: cpu, Memory: MemoryStatus{Total: 16 << 30, Used: 7 << 30, Available: 9 << 30},
			Network:   []NetworkStatus{{Name: "en0", RxRateMBs: 1, TxRateMBs: 1}},
			Disks:     []DiskStatus{{Mount: "/", Device: "/dev/fixture", Fstype: "apfs", Total: 100 << 30, Used: 42 << 30}},
			Batteries: []BatteryStatus{{Percent: 70, Status: "Discharging"}},
		}}
}
func TestPlanNarrowStatusReusesRenderedCards(t *testing.T) {
	m := planNarrowStatus()
	first := m.renderView()
	if !strings.Contains(first, "Terminal too small") {
		t.Fatal("did not reach the narrow fallback")
	}
	if !m.bodyCache.valid {
		t.Fatal("each animation frame rebuilds cards even while they are hidden")
	}
	for frame := range 200 {
		m.animFrame = frame
		uncached := m
		uncached.bodyCache = nil
		if m.renderView() != uncached.renderView() {
			t.Fatalf("cached viewport changes frame %d", frame)
		}
	}
	m.width, m.height = 120, 44
	if view := m.renderView(); strings.Contains(view, "Terminal too small") || !strings.Contains(view, "CPU") {
		t.Fatal("wider viewport did not restore cards")
	}
	m.width, m.height = 40, 10
	m.catHidden = true
	fresh := m
	fresh.bodyCache = nil
	if m.renderView() != fresh.renderView() {
		t.Fatal("stale frame after viewport or preference changed")
	}
}
func BenchmarkPlanNarrowStatusAnimation(b *testing.B) {
	m := planNarrowStatus()
	m.renderView()
	b.ReportAllocs()
	for b.Loop() {
		m.animFrame++
		m.renderView()
	}
}
