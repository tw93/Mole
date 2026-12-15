package main

import (
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"
)

func sampleLinuxCachedViewMetrics() MetricsSnapshot {
	return MetricsSnapshot{
		CollectedAt: time.Date(2026, 12, 15, 10, 0, 0, 0, time.UTC),
		Host:        "linux-box",
		Platform:    "Ubuntu 24.04",
		CPU: CPUStatus{
			Usage:      24.5,
			LogicalCPU: 8,
			PerCore:    []float64{18, 22, 26, 30, 12, 15, 28, 35},
		},
		Memory: MemoryStatus{
			Used:        8 << 30,
			Total:       16 << 30,
			UsedPercent: 50,
		},
		Disks: []DiskStatus{
			{Mount: "/", Used: 120 << 30, Total: 512 << 30, UsedPercent: 23.4},
		},
		Uptime: "2h 15m",
	}
}

func TestStatusBodyCacheMatchesUncachedViews(t *testing.T) {
	cases := []struct {
		name   string
		width  int
		height int
	}{
		{name: "wide_two_col", width: 120, height: 45},
		{name: "narrow_stacked", width: 70, height: 45},
		{name: "short_too_small", width: 80, height: 10},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			metrics := sampleLinuxCachedViewMetrics()
			cached := model{
				width:         tc.width,
				height:        tc.height,
				cpuCores:      0,
				fullCollected: true,
				schedule:      collectionSchedule{hasSnapshot: true},
				metrics:       metrics,
				metricsRev:    1,
				bodyCache:     &statusBodyCache{},
			}

			_ = cached.renderView()
			if !cached.bodyCache.valid {
				t.Fatal("expected bodyCache to populate on first render")
			}

			cached.animFrame++
			second := cached.renderView()

			uncached := cached
			uncached.bodyCache = nil
			want := uncached.renderView()
			if second != want {
				t.Fatalf("cached animation frame drifted from uncached render:\nwant:\n%s\ngot:\n%s", want, second)
			}

			// Key 'c' must invalidate bodyCache via cpuCores change.
			updated, _ := cached.Update(tea.KeyPressMsg{Code: 'c', Text: "c"})
			m2 := updated.(model)
			gotAfterC := m2.renderView()
			uncached2 := m2
			uncached2.bodyCache = nil
			if gotAfterC != uncached2.renderView() {
				t.Fatal("cached view after cpuCores cycle differed from uncached view")
			}

			// New snapshot must invalidate bodyCache via metricsRev.
			metrics2 := metrics
			metrics2.CollectedAt = metrics.CollectedAt.Add(time.Second)
			metrics2.CPU.Usage = 67.5
			updated2, _ := m2.Update(collectionResult{mode: collectionFast, data: metrics2})
			m3 := updated2.(model)
			gotAfterCollect := m3.renderView()
			uncached3 := m3
			uncached3.bodyCache = nil
			if gotAfterCollect != uncached3.renderView() {
				t.Fatal("cached view after collectionResult differed from uncached view")
			}
		})
	}
}

func TestStatusHiddenCatPausesAnimationAndDropsStaleGen(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())

	m := model{
		catHidden: true,
		animGen:   0,
		bodyCache: &statusBodyCache{},
	}
	if cmd := m.Init(); cmd == nil {
		t.Fatal("expected Init to return tickAfter(0)")
	}
	nextModel, cmd := m.Update(animTickMsg{gen: 0})
	if cmd != nil {
		t.Fatal("expected nil cmd when animTickMsg arrives while catHidden is true")
	}
	if nextModel.(model).animFrame != 0 {
		t.Fatalf("expected animFrame to stay 0, got %d", nextModel.(model).animFrame)
	}

	shownModel, showCmd := nextModel.(model).Update(tea.KeyPressMsg{Code: 'k', Text: "k"})
	shown := shownModel.(model)
	if shown.catHidden {
		t.Fatal("expected catHidden to become false")
	}
	if shown.animGen != 1 || showCmd == nil {
		t.Fatalf("expected animGen=1 and non-nil animTick cmd, got gen=%d cmd=%v", shown.animGen, showCmd)
	}

	afterStale, staleCmd := shown.Update(animTickMsg{gen: 0})
	if staleCmd != nil || afterStale.(model).animFrame != 0 {
		t.Fatalf("expected stale animTickMsg{gen:0} to be ignored, got frame=%d cmd=%v", afterStale.(model).animFrame, staleCmd)
	}

	afterValid, validCmd := afterStale.(model).Update(animTickMsg{gen: 1})
	if validCmd == nil || afterValid.(model).animFrame != 1 {
		t.Fatalf("expected valid animTickMsg{gen:1} to advance frame to 1, got frame=%d cmd=%v", afterValid.(model).animFrame, validCmd)
	}
}

func BenchmarkStatusViewAnimTick(b *testing.B) {
	metrics := sampleLinuxCachedViewMetrics()
	b.Run("cached", func(b *testing.B) {
		m := model{
			width:         120,
			height:        45,
			fullCollected: true,
			schedule:      collectionSchedule{hasSnapshot: true},
			metrics:       metrics,
			metricsRev:    1,
			bodyCache:     &statusBodyCache{},
		}
		_ = m.renderView()
		b.ReportAllocs()
		b.ResetTimer()
		for i := 0; i < b.N; i++ {
			m.animFrame = i
			_ = m.renderView()
		}
	})
	b.Run("uncached", func(b *testing.B) {
		m := model{
			width:         120,
			height:        45,
			fullCollected: true,
			schedule:      collectionSchedule{hasSnapshot: true},
			metrics:       metrics,
			metricsRev:    1,
			bodyCache:     nil,
		}
		b.ReportAllocs()
		b.ResetTimer()
		for i := 0; i < b.N; i++ {
			m.animFrame = i
			_ = m.renderView()
		}
	})
}
