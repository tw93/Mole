package main

import (
	"encoding/binary"
	"math"
	"testing"
)

func TestDesktopSMCWatts(t *testing.T) {
	for _, tc := range []struct {
		name                     string
		total, volts, amps, want float64
	}{
		{"system total wins", 38.75, 12, 4, 38.75},
		{"DC input when total is zero", 0, 12.05, 1.468, 17.6894},
		{"missing current", 0, 12.05, 0, 0},
		{"invalid signs", 0, -12, -3, 0},
		{"invalid total and excessive input", math.NaN(), 12, 100, 0},
		{"invalid current", 0, 12, math.Inf(1), 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			keys := map[string]float64{"PSTR": tc.total, "VD0R": tc.volts, "ID0R": tc.amps}
			got := desktopSMCWatts(func(key string) float64 { return keys[key] })
			if math.IsNaN(got) || math.Abs(got-tc.want) > 1e-6 {
				t.Errorf("got %v W, want %v W", got, tc.want)
			}
		})
	}
}

// fakeSMC answers SMC queries from Go values: float32 is "flt ", uint8 is
// "ui8 ", and a missing key fails like the real controller.
func fakeSMC(keys map[string]any) *smcPowerAPI {
	return &smcPowerAPI{call: func(_, _ uint32, in *smcKeyData, _ uintptr, out *smcKeyData, _ *uintptr) int32 {
		switch value := keys[string(binary.BigEndian.AppendUint32(nil, in.key))].(type) {
		case float32:
			out.dataType, out.dataSize = smcFloat, 4
			binary.LittleEndian.PutUint32(out.data[:], math.Float32bits(value))
		case uint8:
			out.dataType, out.dataSize = smcUint8, 1
			out.data[0] = value
		default:
			out.result = 0x84 // key not found
		}
		return 0
	}}
}

func TestSMCFans(t *testing.T) {
	nan, inf := float32(math.NaN()), float32(math.Inf(1))
	for _, tc := range []struct {
		name       string
		keys       map[string]any
		count, rpm int
	}{
		{"fastest of two", map[string]any{"FNum": uint8(2), "F0Ac": float32(2487.46), "F1Ac": float32(2322.01)}, 2, 2487},
		{"stopped", map[string]any{"FNum": uint8(2), "F0Ac": float32(0), "F1Ac": float32(0)}, 2, 0},
		{"one unreadable, one running", map[string]any{"FNum": uint8(2), "F1Ac": float32(2322.01)}, 2, 2322},
		{"one unreadable, one stopped", map[string]any{"FNum": uint8(2), "F1Ac": float32(0)}, 0, 0},
		{"no speed keys", map[string]any{"FNum": uint8(2)}, 0, 0},
		{"unexpected speed type", map[string]any{"FNum": uint8(1), "F0Ac": uint8(20)}, 0, 0},
		{"invalid speeds", map[string]any{"FNum": uint8(3), "F0Ac": nan, "F1Ac": inf, "F2Ac": float32(-5)}, 0, 0},
		{"fanless", map[string]any{"FNum": uint8(0), "F0Ac": float32(1200)}, 0, 0},
		{"no fan count", map[string]any{"F0Ac": float32(1200)}, 0, 0},
		{"unexpected count type", map[string]any{"FNum": float32(1), "F0Ac": float32(1200)}, 0, 0},
		{"implausible count", map[string]any{"FNum": uint8(255), "F0Ac": float32(1200)}, 0, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if count, rpm := fakeSMC(tc.keys).readFans(0); count != tc.count || rpm != tc.rpm {
				t.Errorf("got %d fans at %d RPM, want %d at %d", count, rpm, tc.count, tc.rpm)
			}
		})
	}
}

func TestSMCReadFloatRejectsOtherTypes(t *testing.T) {
	api := fakeSMC(map[string]any{"PSTR": uint8(1), "VD0R": float32(12.5)})
	if value, ok := api.readFloat(0, "PSTR"); ok || value != 0 {
		t.Errorf("ui8 key read as %v, %v", value, ok)
	}
	if value, ok := api.readFloat(0, "VD0R"); !ok || value != 12.5 {
		t.Errorf("flt key read as %v, %v", value, ok)
	}
}
