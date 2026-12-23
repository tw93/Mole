package main

import (
	"context"
	"encoding/json"
	"errors"
	"runtime"
	"slices"
	"strings"
	"time"
)

const (
	bluetoothCacheTTL   = 30 * time.Second
	bluetoothctlTimeout = 1500 * time.Millisecond
)

func (c *Collector) collectBluetoothWith(now time.Time, dp *displaysProfilerReader) []BluetoothDevice {
	if len(c.lastBT) > 0 && !c.lastBTAt.IsZero() && now.Sub(c.lastBTAt) < bluetoothCacheTTL {
		return c.lastBT
	}

	if dp != nil {
		if raw, ok := dp.sectionRaw("SPBluetoothDataType"); ok {
			if devs, parsed := parseSPBluetoothJSON(raw); parsed && len(devs) > 0 {
				c.lastBTAt = now
				c.lastBT = devs
				return devs
			}
		}
	}

	if devs, err := readSystemProfilerBluetooth(); err == nil && len(devs) > 0 {
		c.lastBTAt = now
		c.lastBT = devs
		return devs
	}

	if devs, err := readBluetoothCTLDevices(); err == nil && len(devs) > 0 {
		c.lastBTAt = now
		c.lastBT = devs
		return devs
	}

	c.lastBTAt = now
	if len(c.lastBT) == 0 {
		c.lastBT = []BluetoothDevice{{Name: "No Bluetooth info", Connected: false}}
	}
	return c.lastBT
}

func parseSPBluetoothJSON(raw json.RawMessage) ([]BluetoothDevice, bool) {
	var sections []struct {
		Connected    []map[string]map[string]any `json:"device_connected"`
		NotConnected []map[string]map[string]any `json:"device_not_connected"`
	}
	if json.Unmarshal(raw, &sections) != nil || len(sections) == 0 {
		return nil, false
	}

	var devices []BluetoothDevice
	appendGroup := func(group []map[string]map[string]any, connected bool) {
		for _, item := range group {
			for name, props := range item {
				var batteryParts map[string]string
				for k, v := range props {
					rawVal, isString := v.(string)
					if !isString {
						continue
					}
					val := strings.TrimSpace(rawVal)
					if val == "" {
						continue
					}
					if suffix, ok := strings.CutPrefix(k, "device_batteryLevel"); ok {
						if batteryParts == nil {
							batteryParts = make(map[string]string)
						}
						// The text report prints Main as a bare "Battery Level".
						if suffix == "Main" {
							suffix = ""
						}
						batteryParts[suffix] = val
					}
				}
				devices = append(devices, BluetoothDevice{
					Name:      name,
					Connected: connected,
					Battery:   formatSPBluetoothBattery(batteryParts),
				})
			}
		}
	}

	for _, sec := range sections {
		appendGroup(sec.Connected, true)
		appendGroup(sec.NotConnected, false)
	}
	if len(devices) == 0 {
		return []BluetoothDevice{{Name: "No devices", Connected: false}}, true
	}
	return devices, true
}

func readSystemProfilerBluetooth() ([]BluetoothDevice, error) {
	if runtime.GOOS != "darwin" || !commandExists("system_profiler") {
		return nil, errors.New("system_profiler unavailable")
	}

	ctx, cancel := context.WithTimeout(context.Background(), systemProfilerTimeout)
	defer cancel()

	out, err := runCmd(ctx, "system_profiler", "SPBluetoothDataType")
	if err != nil {
		return nil, err
	}
	return parseSPBluetooth(out), nil
}

func readBluetoothCTLDevices() ([]BluetoothDevice, error) {
	if !commandExists("bluetoothctl") {
		return nil, errors.New("bluetoothctl unavailable")
	}

	ctx, cancel := context.WithTimeout(context.Background(), bluetoothctlTimeout)
	defer cancel()

	out, err := runCmd(ctx, "bluetoothctl", "info")
	if err != nil {
		return nil, err
	}
	return parseBluetoothctl(out), nil
}

func parseSPBluetooth(raw string) []BluetoothDevice {
	var devices []BluetoothDevice
	var currentName string
	var deviceIndent int
	var connected bool
	var batteryParts map[string]string
	// macOS lists devices under "Connected:" and "Not Connected:" group headers
	// and prints no "Connected: Yes" line for each one, so the group a device
	// sits in is its connection state (#1967).
	var groupConnected bool

	flush := func() {
		if currentName == "" {
			return
		}
		devices = append(devices, BluetoothDevice{
			Name:      currentName,
			Connected: connected,
			Battery:   formatSPBluetoothBattery(batteryParts),
		})
		currentName = ""
		connected = false
		batteryParts = nil
	}

	for line := range strings.Lines(raw) {
		trim := strings.TrimSpace(line)
		if len(trim) == 0 {
			continue
		}
		if !strings.HasPrefix(line, "    ") && strings.HasSuffix(trim, ":") {
			// Reset at top-level sections.
			currentName = ""
			connected = false
			batteryParts = nil
			groupConnected = false
			continue
		}
		if strings.HasPrefix(line, "        ") && strings.HasSuffix(trim, ":") {
			// A peer device name can itself end in "Battery Level".
			indent := len(line) - len(strings.TrimLeft(line, " "))
			if currentName != "" && indent > deviceIndent && isSPBluetoothEmptyBatteryLine(trim) {
				continue
			}
			flush()
			deviceIndent = indent
			currentName = strings.TrimSuffix(trim, ":")
			connected = groupConnected
			continue
		}
		if strings.HasSuffix(trim, ":") {
			// A group header ends the device before it and decides the state
			// of the devices after it. It is not an attribute of that device.
			flush()
			groupConnected = trim == "Connected:"
			continue
		}
		if currentName == "" {
			continue
		}
		if val, ok := strings.CutPrefix(trim, "Connected:"); ok {
			connected = strings.EqualFold(strings.TrimSpace(val), "Yes")
			continue
		}
		if label, val, ok := parseSPBluetoothBattery(trim); ok {
			if batteryParts == nil {
				batteryParts = make(map[string]string)
			}
			batteryParts[label] = val
		}
	}
	flush()
	if len(devices) == 0 {
		return []BluetoothDevice{{Name: "No devices", Connected: false}}
	}
	return devices
}

func parseSPBluetoothBatteryKey(key string) (label string, ok bool) {
	key = strings.TrimSpace(key)
	if key == "Battery Level" {
		return "", true
	}
	if prefix, matched := strings.CutSuffix(key, " Battery Level"); matched {
		label = strings.TrimSpace(prefix)
		return label, label != ""
	}
	return "", false
}

func isSPBluetoothEmptyBatteryLine(trim string) bool {
	key, val, ok := strings.Cut(trim, ":")
	if !ok || strings.TrimSpace(val) != "" {
		return false
	}
	_, matched := parseSPBluetoothBatteryKey(key)
	return matched
}

func parseSPBluetoothBattery(trim string) (label, value string, ok bool) {
	key, val, found := strings.Cut(trim, ":")
	if !found {
		return "", "", false
	}
	val = strings.TrimSpace(val)
	if val == "" {
		return "", "", false
	}
	label, ok = parseSPBluetoothBatteryKey(key)
	if !ok {
		return "", "", false
	}
	return label, val, true
}

func formatSPBluetoothBattery(parts map[string]string) string {
	if len(parts) == 0 {
		return ""
	}
	// Present components in a deterministic order regardless of
	// system_profiler's line order: unlabeled main level first, then standard
	// Bluetooth labels, then any other labels alphabetically.
	knownOrder := []string{"", "Main", "Left", "Right", "Case"}
	formatted := make([]string, 0, len(parts))
	seen := make(map[string]bool, len(parts))

	appendPart := func(label, val string) {
		if label == "" {
			formatted = append(formatted, val)
			return
		}
		formatted = append(formatted, label+" "+val)
	}

	for _, label := range knownOrder {
		if val, ok := parts[label]; ok {
			appendPart(label, val)
			seen[label] = true
		}
	}

	if len(seen) < len(parts) {
		extra := make([]string, 0, len(parts)-len(seen))
		for label := range parts {
			if !seen[label] {
				extra = append(extra, label)
			}
		}
		slices.Sort(extra)
		for _, label := range extra {
			appendPart(label, parts[label])
		}
	}

	return strings.Join(formatted, ", ")
}

func parseBluetoothctl(raw string) []BluetoothDevice {
	var devices []BluetoothDevice
	current := BluetoothDevice{}
	for line := range strings.Lines(raw) {
		trim := strings.TrimSpace(line)
		if strings.HasPrefix(trim, "Device ") {
			if current.Name != "" {
				devices = append(devices, current)
			}
			current = BluetoothDevice{Name: strings.TrimPrefix(trim, "Device "), Connected: false}
		}
		if after, ok := strings.CutPrefix(trim, "Name:"); ok {
			current.Name = strings.TrimSpace(after)
		}
		if strings.HasPrefix(trim, "Connected:") {
			current.Connected = strings.Contains(trim, "yes")
		}
	}
	if current.Name != "" {
		devices = append(devices, current)
	}
	if len(devices) == 0 {
		return []BluetoothDevice{{Name: "No devices", Connected: false}}
	}
	return devices
}
