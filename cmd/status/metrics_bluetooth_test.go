package main

import (
	"encoding/json"
	"slices"
	"testing"
)

func TestParseSPBluetoothReadsConnectionStateFromGroupHeaders(t *testing.T) {
	// system_profiler SPBluetoothDataType lists devices under "Connected:" and
	// "Not Connected:" group headers and gives them no "Connected: Yes" line of
	// their own. Reading the headers as an attribute left every device
	// disconnected (#1967).
	raw := `Bluetooth:

      Bluetooth Controller:
          Address: 00:11:22:33:44:55
          State: On
          Discoverable: Off
          Supported services: 0x392039 < HFP AVRCP A2DP >
          Transport: PCIe
      Connected:
          Desk Mouse:
              Address: AA:BB:CC:00:00:01
              Minor Type: Mouse
              Services: 0x400000 < BLE >
          Desk Keyboard:
              Address: AA:BB:CC:00:00:02
              Minor Type: Keyboard
      Not Connected:
          Studio Buds:
              Address: AA:BB:CC:00:00:03
              Minor Type: Headphones
          Car Stereo:
              Address: AA:BB:CC:00:00:04
              Minor Type: Headset
`
	want := []BluetoothDevice{
		{Name: "Desk Mouse", Connected: true},
		{Name: "Desk Keyboard", Connected: true},
		{Name: "Studio Buds", Connected: false},
		{Name: "Car Stereo", Connected: false},
	}
	if got := parseSPBluetooth(raw); !slices.Equal(got, want) {
		t.Fatalf("expected %+v, got %+v", want, got)
	}
}

func TestParseSPBluetoothKeepsPerDeviceConnectedLine(t *testing.T) {
	// A device that carries its own Connected line keeps that answer when its
	// group header says nothing about the state.
	raw := `Bluetooth:

      Devices:
          Desk Mouse:
              Address: AA:BB:CC:00:00:01
              Connected: Yes
              Battery Level: 60%
          Studio Buds:
              Address: AA:BB:CC:00:00:03
              Connected: No
`
	want := []BluetoothDevice{
		{Name: "Desk Mouse", Connected: true, Battery: "60%"},
		{Name: "Studio Buds", Connected: false},
	}
	if got := parseSPBluetooth(raw); !slices.Equal(got, want) {
		t.Fatalf("expected %+v, got %+v", want, got)
	}
}

func TestParseSPBluetoothMultiBatteryAndStateIsolation(t *testing.T) {
	// AirPods and similar multi-battery devices emit "<Label> Battery Level:"
	// lines (Case, Left, Right, Main). Each label must be parsed cleanly without
	// leaving "Right Battery Level:" in the value, combined deterministically,
	// and cleared between devices so earlier components never leak.
	raw := `Bluetooth:

      Connected:
          AirPods Pro:
              Address: AA:BB:CC:00:00:10
              Case Battery Level: 80%
              Right Battery Level: 95%
              Left Battery Level: 90%
          Magic Mouse:
              Address: AA:BB:CC:00:00:11
              Battery Level: 60%
          Studio Buds:
              Address: AA:BB:CC:00:00:12
              Minor Type: Headphones
          Solo Bud:
              Address: AA:BB:CC:00:00:13
              Left Battery Level: 95%
          Dual Buds:
              Address: AA:BB:CC:00:00:14
              Right Battery Level: 88%
              Left Battery Level: 92%
          Pro Headset:
              Address: AA:BB:CC:00:00:15
              Main Battery Level: 70%
              Case Battery Level: 85%
          Hybrid Headset:
              Address: AA:BB:CC:00:00:16
              Case Battery Level: 80%
              Battery Level: 70%
`
	want := []BluetoothDevice{
		{Name: "AirPods Pro", Connected: true, Battery: "Left 90%, Right 95%, Case 80%"},
		{Name: "Magic Mouse", Connected: true, Battery: "60%"},
		{Name: "Studio Buds", Connected: true, Battery: ""},
		{Name: "Solo Bud", Connected: true, Battery: "Left 95%"},
		{Name: "Dual Buds", Connected: true, Battery: "Left 92%, Right 88%"},
		{Name: "Pro Headset", Connected: true, Battery: "Main 70%, Case 85%"},
		{Name: "Hybrid Headset", Connected: true, Battery: "70%, Case 80%"},
	}
	if got := parseSPBluetooth(raw); !slices.Equal(got, want) {
		t.Fatalf("expected %+v, got %+v", want, got)
	}
}

func TestParseSPBluetoothBatteryEdgeCases(t *testing.T) {
	// Empty battery values must be ignored (and never misparsed as a new device),
	// repeated labels update in place, unknown labels sort deterministically,
	// "Battery Level:" embedded inside another field's value must be ignored, and
	// a colon-containing device name ending in "Battery Level" must not be dropped.
	raw := `Bluetooth:

      Connected:
          AirPods Max:
              Address: AA:BB:CC:00:00:20
              Left Battery Level: 80%
              Right Battery Level:
` + "              Case Battery Level:   \n" + `              Left Battery Level: 90%
              Secondary Battery Level: 40%
              Aux Battery Level: 30%
          Empty Battery Mouse:
              Address: AA:BB:CC:00:00:21
              Battery Level:
              Device Name: Fake Battery Level: 99%
          Desk: Left Battery Level:
              Address: AA:BB:CC:00:00:22
              Battery Level: 55%
`
	want := []BluetoothDevice{
		{Name: "AirPods Max", Connected: true, Battery: "Left 90%, Aux 30%, Secondary 40%"},
		{Name: "Empty Battery Mouse", Connected: true, Battery: ""},
		{Name: "Desk: Left Battery Level", Connected: true, Battery: "55%"},
	}
	if got := parseSPBluetooth(raw); !slices.Equal(got, want) {
		t.Fatalf("expected %+v, got %+v", want, got)
	}
}

func TestParseSPBluetoothConnectedRequiresExactPrefix(t *testing.T) {
	// Substring matching on "Connected:" allowed device names or unrelated
	// attributes containing "Connected:" to flip connection state either way.
	raw := `Bluetooth:

      Connected:
          Desk Keyboard:
              Address: AA:BB:CC:00:00:30
              Device Name: Always Connected: Mouse
      Not Connected:
          Always Connected: Mouse:
              Address: AA:BB:CC:00:00:31
              Not Connected: Yes
              Stay Connected: Yes
          Not Connected::
              Address: AA:BB:CC:00:00:32
          Connected:
              Address: AA:BB:CC:00:00:33
`
	want := []BluetoothDevice{
		{Name: "Desk Keyboard", Connected: true},
		{Name: "Always Connected: Mouse", Connected: false},
		{Name: "Not Connected:", Connected: false},
		{Name: "Connected", Connected: false},
	}
	if got := parseSPBluetooth(raw); !slices.Equal(got, want) {
		t.Fatalf("expected %+v, got %+v", want, got)
	}
}

func TestParseSPBluetoothMixedIndentDevicesStaySeparate(t *testing.T) {
	// Mixed device header indentation (>= 8 spaces) must still produce separate
	// BluetoothDevice entries without merging battery values across devices.
	raw := `Bluetooth:

      Connected:
        Mouse:
            Battery Level: 50%
            Headset:
                Left Battery Level: 80%
      Not Connected:
        Empty Mouse:
          Extra Headset:
              Left Battery Level: 45%
`
	want := []BluetoothDevice{
		{Name: "Mouse", Connected: true, Battery: "50%"},
		{Name: "Headset", Connected: true, Battery: "Left 80%"},
		{Name: "Empty Mouse", Connected: false},
		{Name: "Extra Headset", Connected: false, Battery: "Left 45%"},
	}
	if got := parseSPBluetooth(raw); !slices.Equal(got, want) {
		t.Fatalf("expected %+v, got %+v", want, got)
	}
}

func TestParseSPBluetoothDeviceNamedLikeBatteryField(t *testing.T) {
	raw := `Bluetooth:
      Connected:
          Mouse:
              Battery Level: 75%
          Desk Battery Level:
              Address: AA:BB:CC:00:00:01
              Left Battery Level:
              Battery Level: 40%
`
	want := []BluetoothDevice{
		{Name: "Mouse", Connected: true, Battery: "75%"},
		{Name: "Desk Battery Level", Connected: true, Battery: "40%"},
	}
	if got := parseSPBluetooth(raw); !slices.Equal(got, want) {
		t.Fatalf("expected %+v, got %+v", want, got)
	}
}

func TestParseSPBluetoothDeviceOverridesStayLocal(t *testing.T) {
	raw := `Bluetooth:
      Connected:
          Mouse:
              Connected: No
          Keyboard:
              Minor Type: Keyboard
      Not Connected:
          Headset:
              Connected: Yes
          Speaker:
              Minor Type: Speaker`
	want := []BluetoothDevice{
		{Name: "Mouse", Connected: false},
		{Name: "Keyboard", Connected: true},
		{Name: "Headset", Connected: true},
		{Name: "Speaker", Connected: false},
	}
	if got := parseSPBluetooth(raw); !slices.Equal(got, want) {
		t.Fatalf("device states = %+v, want %+v", got, want)
	}
}

func TestParseSPBluetoothJSON(t *testing.T) {
	raw := json.RawMessage(`[{
		"device_connected": [
			{"AirPods Pro": {
				"device_batteryLevelCase": "80%",
				"device_batteryLevelRight": "95%",
				"device_batteryLevelLeft": "90%",
				"device_batteryLevelMain": "  ",
				"device_productID": 8228
			}},
			{"Desk Mouse": {"device_batteryLevel": "60%", "device_rssi": -47}}
		],
		"device_not_connected": [
			{"Studio Buds": {"device_minorType": "Headphones"}}
		]
	}]`)
	want := []BluetoothDevice{
		{Name: "AirPods Pro", Connected: true, Battery: "Left 90%, Right 95%, Case 80%"},
		{Name: "Desk Mouse", Connected: true, Battery: "60%"},
		{Name: "Studio Buds", Connected: false},
	}
	got, ok := parseSPBluetoothJSON(raw)
	if !ok || !slices.Equal(got, want) {
		t.Fatalf("parseSPBluetoothJSON() = (%+v, %t), want (%+v, true)", got, ok, want)
	}

	emptyGot, ok := parseSPBluetoothJSON(json.RawMessage(`[{}]`))
	emptyWant := []BluetoothDevice{{Name: "No devices", Connected: false}}
	if !ok || !slices.Equal(emptyGot, emptyWant) {
		t.Fatalf("parseSPBluetoothJSON(empty) = (%+v, %t), want (%+v, true)", emptyGot, ok, emptyWant)
	}

	if _, ok := parseSPBluetoothJSON(json.RawMessage(`[]`)); ok {
		t.Fatal("expected empty array to report unparsed so caller falls back")
	}
}

// system_profiler -json names a single battery device_batteryLevelMain; the
// text report prints it as "Battery Level", with no component label.
func TestSPBluetoothMainBatteryMatchesTextReport(t *testing.T) {
	text := parseSPBluetooth("Bluetooth:\n\n      Connected:\n          Desk Mouse:\n              Battery Level: 60%\n")
	got, ok := parseSPBluetoothJSON(json.RawMessage(`[{"device_connected":[{"Desk Mouse":{"device_batteryLevelMain":"60%"}}]}]`))
	if !ok || !slices.Equal(got, text) {
		t.Fatalf("parseSPBluetoothJSON() = (%+v, %t), want text parser result %+v", got, ok, text)
	}
}
