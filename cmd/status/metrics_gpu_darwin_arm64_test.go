package main

import "testing"

// fakeGPU serves one PerformanceStatistics value and records which references
// usage still holds. A map is a dictionary, an int64 is a number, and any other
// value has a type usage does not expect. Wrong names, keys, references or
// number types get no answer, as from the real frameworks.
func fakeGPU(hasService bool, stats any) (api *gpuAPI, held map[string]int) {
	const matchingRef, serviceRef, statsRef, valueRef = 1, 2, 3, 4
	const dictType, numberType, otherType = 10, 11, 12
	const statsKey, utilizationKey = 20, 21
	held = map[string]int{}
	value, hasValue := any(nil), false
	if dict, ok := stats.(map[string]any); ok {
		value, hasValue = dict["Device Utilization %"]
	}
	return &gpuAPI{
		statsKey:       statsKey,
		utilizationKey: utilizationKey,
		matching: func(class string) uintptr {
			if class != "IOAccelerator" {
				return 0
			}
			return matchingRef
		},
		service: func(_ uint32, matching uintptr) uint32 {
			if !hasService || matching != matchingRef {
				return 0
			}
			held["service"]++
			return serviceRef
		},
		release: func(ref uint32) int32 {
			if ref == serviceRef {
				held["service"]--
			}
			return 0
		},
		property: func(service uint32, key, _ uintptr, _ uint32) uintptr {
			if stats == nil || service != serviceRef || key != statsKey {
				return 0
			}
			held["stats"]++
			return statsRef
		},
		cfRelease: func(ref uintptr) {
			if ref == statsRef {
				held["stats"]--
			} else {
				held["borrowed"]--
			}
		},
		dictTypeID:   func() uintptr { return dictType },
		numberTypeID: func() uintptr { return numberType },
		typeID: func(ref uintptr) uintptr {
			current := stats
			if ref == valueRef {
				current = value
			}
			switch current.(type) {
			case map[string]any:
				return dictType
			case int64, float64:
				return numberType
			}
			return otherType
		},
		dictValue: func(dict, key uintptr) uintptr {
			if !hasValue || dict != statsRef || key != utilizationKey {
				return 0
			}
			return valueRef
		},
		numberValue: func(ref uintptr, numberType int, out *int64) bool {
			number, ok := value.(int64)
			if !ok || ref != valueRef || numberType != 4 { // kCFNumberSInt64Type
				return false
			}
			*out = number
			return true
		},
	}, held
}

func TestGPUUsage(t *testing.T) {
	utilization := func(value any) any { return map[string]any{"Device Utilization %": value} }
	for _, tc := range []struct {
		name      string
		noService bool
		stats     any
		want      float64
	}{
		{name: "busy", stats: utilization(int64(59)), want: 59},
		{name: "idle", stats: utilization(int64(0)), want: 0},
		{name: "full", stats: utilization(int64(100)), want: 100},
		{name: "above range", stats: utilization(int64(101)), want: -1},
		{name: "negative", stats: utilization(int64(-1)), want: -1},
		{name: "number does not convert", stats: utilization(59.5), want: -1},
		{name: "value is not a number", stats: utilization("59"), want: -1},
		{name: "no utilization key", stats: map[string]any{"Tiler Utilization %": int64(59)}, want: -1},
		{name: "statistics are not a dictionary", stats: "59", want: -1},
		{name: "no statistics", want: -1},
		{name: "no accelerator", noService: true, want: -1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			api, held := fakeGPU(!tc.noService, tc.stats)
			if got := api.usage(); got != tc.want {
				t.Errorf("usage = %v, want %v", got, tc.want)
			}
			for ref, count := range held {
				if count != 0 {
					t.Errorf("%s reference count is %d after the read, want 0", ref, count)
				}
			}
		})
	}
}

// The driver may be absent in a VM, but the frameworks and symbols are not.
func TestLoadGPUAPI(t *testing.T) {
	if loadGPUAPI() == nil {
		t.Fatal("IOKit or CoreFoundation symbols did not resolve")
	}
	if got := readGPUUsage(); got < -1 || got > 100 {
		t.Errorf("usage = %v, want -1 to 100", got)
	}
}
