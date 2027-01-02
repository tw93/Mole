package main

import (
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/lipgloss"
)

func TestFormatRate(t *testing.T) {
	tests := []struct {
		name  string
		input float64
		want  string
	}{
		// Below threshold (< 0.01).
		{"zero", 0, "0 MB/s"},
		{"tiny", 0.001, "0 MB/s"},
		{"just under threshold", 0.009, "0 MB/s"},

		// Small rates (0.01 to < 1): 2 decimal places.
		{"at threshold", 0.01, "0.01 MB/s"},
		{"small rate", 0.5, "0.50 MB/s"},
		{"just under 1", 0.99, "0.99 MB/s"},
		{"rounds up to 1", 0.996, "1.0 MB/s"},

		// Medium rates (1 to < 10): 1 decimal place.
		{"exactly 1", 1.0, "1.0 MB/s"},
		{"medium rate", 5.5, "5.5 MB/s"},
		{"just under 10", 9.9, "9.9 MB/s"},
		{"rounds up to 10", 9.97, "10 MB/s"},

		// Large rates (>= 10): no decimal places.
		{"exactly 10", 10.0, "10 MB/s"},
		{"large rate", 100.5, "100 MB/s"},
		{"very large", 1000.0, "1000 MB/s"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := formatRate(tt.input)
			if got != tt.want {
				t.Errorf("formatRate(%v) = %q, want %q", tt.input, got, tt.want)
			}
		})
	}
}

func TestFormatRateCompact(t *testing.T) {
	tests := []struct {
		input float64
		want  string
	}{
		{0, "0"},
		{0.5, "0.5"},
		{9.9, "9.9"},
		{9.97, "10"},
		{10, "10"},
		{123.4, "123"},
	}

	for _, tt := range tests {
		if got := formatRateCompact(tt.input); got != tt.want {
			t.Errorf("formatRateCompact(%v) = %q, want %q", tt.input, got, tt.want)
		}
	}
}

func TestColorizePercent(t *testing.T) {
	tests := []struct {
		name         string
		percent      float64
		input        string
		expectDanger bool
		expectWarn   bool
		expectOk     bool
	}{
		{"low usage", 30.0, "30%", false, false, true},
		{"just below warn", 59.9, "59.9%", false, false, true},
		{"at warn threshold", 60.0, "60%", false, true, false},
		{"mid range", 70.0, "70%", false, true, false},
		{"just below danger", 84.9, "84.9%", false, true, false},
		{"at danger threshold", 85.0, "85%", true, false, false},
		{"high usage", 95.0, "95%", true, false, false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := colorizePercent(tt.percent, tt.input)

			if got == "" {
				t.Errorf("colorizePercent(%v, %q) returned empty string", tt.percent, tt.input)
				return
			}

			expected := ""
			if tt.expectDanger {
				expected = dangerStyle.Render(tt.input)
			} else if tt.expectWarn {
				expected = warnStyle.Render(tt.input)
			} else if tt.expectOk {
				expected = okStyle.Render(tt.input)
			}

			if got != expected {
				t.Errorf("colorizePercent(%v, %q) = %q, want %q (danger=%v warn=%v ok=%v)",
					tt.percent, tt.input, got, expected, tt.expectDanger, tt.expectWarn, tt.expectOk)
			}
		})
	}
}

func TestColorizeBattery(t *testing.T) {
	tests := []struct {
		name         string
		percent      float64
		input        string
		expectDanger bool
		expectWarn   bool
		expectOk     bool
	}{
		{"critical low", 10.0, "10%", true, false, false},
		{"just below low", 19.9, "19.9%", true, false, false},
		{"at low threshold", 20.0, "20%", false, true, false},
		{"mid range", 35.0, "35%", false, true, false},
		{"just below ok", 49.9, "49.9%", false, true, false},
		{"at ok threshold", 50.0, "50%", false, false, true},
		{"healthy", 80.0, "80%", false, false, true},
		{"full", 100.0, "100%", false, false, true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := colorizeBattery(tt.percent, tt.input)

			if got == "" {
				t.Errorf("colorizeBattery(%v, %q) returned empty string", tt.percent, tt.input)
				return
			}

			expected := ""
			if tt.expectDanger {
				expected = dangerStyle.Render(tt.input)
			} else if tt.expectWarn {
				expected = warnStyle.Render(tt.input)
			} else if tt.expectOk {
				expected = okStyle.Render(tt.input)
			}

			if got != expected {
				t.Errorf("colorizeBattery(%v, %q) = %q, want %q (danger=%v warn=%v ok=%v)",
					tt.percent, tt.input, got, expected, tt.expectDanger, tt.expectWarn, tt.expectOk)
			}
		})
	}
}

func TestShorten(t *testing.T) {
	tests := []struct {
		name   string
		input  string
		maxLen int
		want   string
	}{
		// No truncation needed.
		{"empty string", "", 10, ""},
		{"shorter than max", "hello", 10, "hello"},
		{"exactly at max", "hello", 5, "hello"},

		// Truncation needed.
		{"one over max", "hello!", 5, "hell…"},
		{"much longer", "hello world", 5, "hell…"},

		// Edge cases.
		{"maxLen 1", "hello", 1, "…"},
		{"maxLen 2", "hello", 2, "h…"},

		// Width is counted in terminal cells, not bytes, and a cut never
		// splits a multi-byte character.
		{"curly apostrophe fits", "Kevin’s Mac", 11, "Kevin’s Mac"},
		{"cut after curly apostrophe", "Kevin’s MacBook Pro", 9, "Kevin’s …"},
		{"cut inside multi-byte rune", "Kevin’s Mac", 6, "Kevin…"},
		{"accented name fits", "Café Helper", 11, "Café Helper"},
		{"wide characters fit", "카카오톡", 8, "카카오톡"},
		{"wide characters cut", "카카오톡 Helper", 7, "카카오…"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := shorten(tt.input, tt.maxLen)
			if got != tt.want {
				t.Errorf("shorten(%q, %d) = %q, want %q", tt.input, tt.maxLen, got, tt.want)
			}
		})
	}
}

// Core byte-format coverage lives in internal/units; these are wiring sanity
// checks to ensure the cmd/status helpers still delegate to that package.
func TestHumanBytesShort(t *testing.T) {
	if got := humanBytesShort(100 << 30); got != "100G" {
		t.Errorf("humanBytesShort(100<<30) = %q, want %q", got, "100G")
	}
}

func TestHumanBytes(t *testing.T) {
	if got := humanBytes((1 << 20) + 1); got != "1.0 MB" {
		t.Errorf("humanBytes(1MB+1) = %q, want %q", got, "1.0 MB")
	}
}

func TestHumanBytesCompact(t *testing.T) {
	if got := humanBytesCompact(1536); got != "1.5K" {
		t.Errorf("humanBytesCompact(1536) = %q, want %q", got, "1.5K")
	}
}

func TestSplitDisks(t *testing.T) {
	tests := []struct {
		name         string
		disks        []DiskStatus
		wantInternal int
		wantExternal int
	}{
		{
			name:         "empty slice",
			disks:        []DiskStatus{},
			wantInternal: 0,
			wantExternal: 0,
		},
		{
			name: "all internal",
			disks: []DiskStatus{
				{Mount: "/", External: false},
				{Mount: "/System", External: false},
			},
			wantInternal: 2,
			wantExternal: 0,
		},
		{
			name: "all external",
			disks: []DiskStatus{
				{Mount: "/Volumes/USB", External: true},
				{Mount: "/Volumes/Backup", External: true},
			},
			wantInternal: 0,
			wantExternal: 2,
		},
		{
			name: "mixed",
			disks: []DiskStatus{
				{Mount: "/", External: false},
				{Mount: "/Volumes/USB", External: true},
				{Mount: "/System", External: false},
			},
			wantInternal: 2,
			wantExternal: 1,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			internal, external := splitDisks(tt.disks)
			if len(internal) != tt.wantInternal {
				t.Errorf("splitDisks() internal count = %d, want %d", len(internal), tt.wantInternal)
			}
			if len(external) != tt.wantExternal {
				t.Errorf("splitDisks() external count = %d, want %d", len(external), tt.wantExternal)
			}
		})
	}
}

func TestDiskLabel(t *testing.T) {
	tests := []struct {
		name   string
		prefix string
		index  int
		total  int
		want   string
	}{
		// Single disk: no numbering.
		{"single disk", "INTR", 0, 1, "INTR"},
		{"single external", "EXTR", 0, 1, "EXTR"},

		// Multiple disks: numbered (1-indexed).
		{"first of two", "INTR", 0, 2, "INTR1"},
		{"second of two", "INTR", 1, 2, "INTR2"},
		{"third of three", "EXTR", 2, 3, "EXTR3"},

		// Edge case: total 0 treated as single.
		{"total zero", "DISK", 0, 0, "DISK"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := diskLabel(tt.prefix, tt.index, tt.total)
			if got != tt.want {
				t.Errorf("diskLabel(%q, %d, %d) = %q, want %q", tt.prefix, tt.index, tt.total, got, tt.want)
			}
		})
	}
}

func TestParseInt(t *testing.T) {
	tests := []struct {
		name  string
		input string
		want  int
	}{
		// Basic integers.
		{"simple number", "123", 123},
		{"zero", "0", 0},
		{"single digit", "5", 5},

		// With whitespace.
		{"leading space", "  42", 42},
		{"trailing space", "42  ", 42},
		{"both spaces", "  42  ", 42},

		// With non-numeric padding.
		{"leading @", "@60", 60},
		{"trailing Hz", "120Hz", 120},
		{"both padding", "@60Hz", 60},

		// Decimals (truncated to int).
		{"decimal", "60.00", 60},
		{"decimal with suffix", "119.88hz", 119},

		// Edge cases.
		{"empty string", "", 0},
		{"only spaces", "   ", 0},
		{"no digits", "abc", 0},
		{"negative strips sign", "-5", 5}, // Strips non-numeric prefix.
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := parseInt(tt.input)
			if got != tt.want {
				t.Errorf("parseInt(%q) = %d, want %d", tt.input, got, tt.want)
			}
		})
	}
}

func TestParseRefreshRate(t *testing.T) {
	tests := []struct {
		name  string
		input string
		want  string
	}{
		// Standard formats.
		{"60Hz format", "Resolution: 1920x1080 @ 60Hz", "60Hz"},
		{"120Hz format", "Resolution: 2560x1600 @ 120Hz", "120Hz"},
		{"separated Hz", "Refresh Rate: 60 Hz", "60Hz"},

		// Decimal refresh rates.
		{"decimal Hz", "Resolution: 3840x2160 @ 59.94Hz", "59Hz"},
		{"ProMotion", "Resolution: 3456x2234 @ 120.00Hz", "120Hz"},

		// Multiple lines: picks highest valid.
		{"multiple rates", "Display 1: 60Hz\nDisplay 2: 120Hz", "120Hz"},

		// Edge cases.
		{"empty string", "", ""},
		{"no Hz found", "Resolution: 1920x1080", ""},
		{"invalid Hz value", "Rate: abcHz", ""},
		{"Hz too high filtered", "Rate: 600Hz", ""},

		// Case insensitivity.
		{"lowercase hz", "60hz", "60Hz"},
		{"uppercase HZ", "60HZ", "60Hz"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := parseRefreshRate(tt.input)
			if got != tt.want {
				t.Errorf("parseRefreshRate(%q) = %q, want %q", tt.input, got, tt.want)
			}
		})
	}
}

func TestIsNoiseInterface(t *testing.T) {
	tests := []struct {
		name  string
		input string
		want  bool
	}{
		// Noise interfaces (should return true).
		{"loopback", "lo0", true},
		{"awdl", "awdl0", true},
		{"utun", "utun0", true},
		{"llw", "llw0", true},
		{"bridge", "bridge0", true},
		{"gif", "gif0", true},
		{"stf", "stf0", true},
		{"xhc", "xhc0", true},
		{"anpi", "anpi0", true},
		{"ap", "ap1", true},

		// Real interfaces (should return false).
		{"ethernet", "en0", false},
		{"wifi", "en1", false},
		{"thunderbolt", "en5", false},

		// Case insensitivity.
		{"uppercase LO", "LO0", true},
		{"mixed case Awdl", "Awdl0", true},

		// Edge cases.
		{"empty string", "", false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := isNoiseInterface(tt.input)
			if got != tt.want {
				t.Errorf("isNoiseInterface(%q) = %v, want %v", tt.input, got, tt.want)
			}
		})
	}
}

func TestParsePMSet(t *testing.T) {
	tests := []struct {
		name     string
		raw      string
		health   string
		cycles   int
		capacity int
		wantLen  int
		wantPct  float64
		wantStat string
		wantTime string
	}{
		{
			name: "charging with time",
			raw: `Now drawing from 'AC Power'
 -InternalBattery-0 (id=1234)	85%; charging; 0:45 remaining present: true`,
			health:   "Good",
			cycles:   150,
			capacity: 92,
			wantLen:  1,
			wantPct:  85,
			wantStat: "charging",
			wantTime: "0:45",
		},
		{
			name: "discharging",
			raw: `Now drawing from 'Battery Power'
 -InternalBattery-0 (id=1234)	45%; discharging; 2:30 remaining present: true`,
			health:   "Normal",
			cycles:   200,
			capacity: 88,
			wantLen:  1,
			wantPct:  45,
			wantStat: "discharging",
			wantTime: "2:30",
		},
		{
			name: "fully charged",
			raw: `Now drawing from 'AC Power'
 -InternalBattery-0 (id=1234)	100%; charged; present: true`,
			health:   "Good",
			cycles:   50,
			capacity: 100,
			wantLen:  1,
			wantPct:  100,
			wantStat: "charged",
			wantTime: "",
		},
		{
			name:     "empty output",
			raw:      "",
			health:   "",
			cycles:   0,
			capacity: 0,
			wantLen:  0,
		},
		{
			name:     "no battery line",
			raw:      "Now drawing from 'AC Power'\nNo batteries found.",
			health:   "",
			cycles:   0,
			capacity: 0,
			wantLen:  0,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := parsePMSet(tt.raw, tt.health, tt.cycles, tt.capacity)
			if len(got) != tt.wantLen {
				t.Errorf("parsePMSet() returned %d batteries, want %d", len(got), tt.wantLen)
				return
			}
			if tt.wantLen == 0 {
				return
			}
			b := got[0]
			if b.Percent != tt.wantPct {
				t.Errorf("Percent = %v, want %v", b.Percent, tt.wantPct)
			}
			if b.Status != tt.wantStat {
				t.Errorf("Status = %q, want %q", b.Status, tt.wantStat)
			}
			if b.TimeLeft != tt.wantTime {
				t.Errorf("TimeLeft = %q, want %q", b.TimeLeft, tt.wantTime)
			}
			if b.Health != tt.health {
				t.Errorf("Health = %q, want %q", b.Health, tt.health)
			}
			if b.CycleCount != tt.cycles {
				t.Errorf("CycleCount = %d, want %d", b.CycleCount, tt.cycles)
			}
			if b.Capacity != tt.capacity {
				t.Errorf("Capacity = %d, want %d", b.Capacity, tt.capacity)
			}
		})
	}
}

func TestProgressBar(t *testing.T) {
	tests := []struct {
		name     string
		percent  float64
		wantRune int
	}{
		{"zero percent", 0, 16},
		{"negative clamped", -10, 16},
		{"low percent", 25, 16},
		{"half", 50, 16},
		{"high percent", 75, 16},
		{"full", 100, 16},
		{"over 100 clamped", 150, 16},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := progressBar(tt.percent)
			if len(got) == 0 {
				t.Errorf("progressBar(%v) returned empty string", tt.percent)
				return
			}
			gotClean := stripANSI(got)
			gotRuneCount := len([]rune(gotClean))
			if gotRuneCount != tt.wantRune {
				t.Errorf("progressBar(%v) rune count = %d, want %d", tt.percent, gotRuneCount, tt.wantRune)
			}
		})
	}
}

func TestBatteryProgressBar(t *testing.T) {
	tests := []struct {
		name     string
		percent  float64
		wantRune int
	}{
		{"zero percent", 0, 16},
		{"negative clamped", -10, 16},
		{"critical low", 15, 16},
		{"low", 25, 16},
		{"medium", 50, 16},
		{"high", 75, 16},
		{"full", 100, 16},
		{"over 100 clamped", 120, 16},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := batteryProgressBar(tt.percent)
			if len(got) == 0 {
				t.Errorf("batteryProgressBar(%v) returned empty string", tt.percent)
				return
			}
			gotClean := stripANSI(got)
			gotRuneCount := len([]rune(gotClean))
			if gotRuneCount != tt.wantRune {
				t.Errorf("batteryProgressBar(%v) rune count = %d, want %d", tt.percent, gotRuneCount, tt.wantRune)
			}
		})
	}
}

func TestDesktopPowerCardShowsSystemWatts(t *testing.T) {
	for _, tc := range []struct {
		watts float64
		want  string
	}{
		{9.84, "9.8W"},
		{44.819445, "44.8W"},
		{101.87, "101.9W"},
	} {
		card := renderBatteryCard(nil, ThermalStatus{SystemPower: tc.watts}, true)
		got := stripANSI(strings.Join(card.lines, "\n"))
		if !strings.Contains(got, tc.want) || !strings.Contains(got, "No battery") {
			t.Errorf("desktop power at %v W: got %q, want %s and battery status", tc.watts, got, tc.want)
		}
	}
	card := renderBatteryCard(nil, ThermalStatus{}, true)
	if got := stripANSI(strings.Join(card.lines, "\n")); got != "No battery" {
		t.Errorf("unavailable desktop power: got %q", got)
	}
}

func TestRenderBatteryCardPrefersInternalBattery(t *testing.T) {
	const ups = "-UPS-0 (id=1) 100%; charged; present: true"
	const mac = "-InternalBattery-0 (id=2) 9%; discharging; 0:15 remaining present: true"

	for _, tc := range []struct {
		name, raw, health string
		want              []string
	}{
		{"UPS first", ups + "\n" + mac, "Service Recommended", []string{"9.0%", "Discharging", "0:15", "Service Recommended"}},
		{"no health data", ups + "\n" + mac, "", []string{"9.0%", "Discharging", "0:15"}},
		{"Mac first", mac + "\n" + ups, "", []string{"9.0%", "Discharging", "0:15"}},
		{"UPS only", ups, "", []string{"100.0%", "Charged"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			batts := parsePMSet(tc.raw, tc.health, 0, 0)
			card := renderBatteryCard(batts, ThermalStatus{}, true)
			got := stripANSI(strings.Join(card.lines, "\n"))
			for _, want := range tc.want {
				if !strings.Contains(got, want) {
					t.Fatalf("missing %q in Power card:\n%s", want, got)
				}
			}
		})
	}
}

func TestRenderBatteryCardNamesHeldAndFinishingCharge(t *testing.T) {
	for _, tc := range []struct{ pmset, want string }{
		{"80%; AC attached; not charging present: true", "AC attached 90W · Healthy"},
		{"98%; finishing charge; 0:12 remaining present: true", "Finishing charge 90W · 0:12 · Healthy"},
	} {
		batts := parsePMSet(" -InternalBattery-0 (id=1)\t"+tc.pmset, "", 4, 100)
		lines := renderBatteryCard(batts, ThermalStatus{AdapterPower: 90}, true).lines
		if got := stripANSI(lines[len(lines)-1]); !strings.HasPrefix(got, tc.want) {
			t.Errorf("summary for %q = %q, want prefix %q", tc.pmset, got, tc.want)
		}
	}
}

func TestRenderBatteryCardFoldsAdapterWattsIntoStatus(t *testing.T) {
	card := renderBatteryCard([]BatteryStatus{{
		Percent:    80,
		Status:     "AC",
		Capacity:   100,
		CycleCount: 4,
	}}, ThermalStatus{
		BatteryTemp:  30.7,
		AdapterPower: 94,
	}, true)

	var joined []string
	for _, line := range card.lines {
		joined = append(joined, stripANSI(line))
	}
	got := strings.Join(joined, "\n")

	// On AC the card keeps the three rows it has on battery, so it lines up
	// with the Disk card beside it; the always-full Input bar carried only
	// the adapter's wattage, which now sits after the power source.
	if len(card.lines) != 3 {
		t.Fatalf("expected 3-line power card on AC, got %d lines:\n%s", len(card.lines), got)
	}
	if strings.Contains(got, "Input") || strings.Contains(got, "W max") {
		t.Fatalf("expected no Input row, got:\n%s", got)
	}
	if strings.Contains(got, "Draw") || strings.Contains(got, "Charge") {
		t.Fatalf("expected no live draw or charge watt row, got:\n%s", got)
	}
	if !strings.Contains(got, "AC 94W · Healthy · 4 cycles · 30.7°C") {
		t.Fatalf("expected adapter watts after AC in the summary, got:\n%s", got)
	}
	if strings.Contains(got, "Battery 30.7°C") {
		t.Fatalf("expected compact temperature without Battery prefix, got:\n%s", got)
	}
	if strings.Contains(got, "Ac") {
		t.Fatalf("expected AC to stay uppercase, got:\n%s", got)
	}
	if strings.Contains(got, "⚡") {
		t.Fatalf("expected no charging glyph, got:\n%s", got)
	}

	onBattery := renderBatteryCard([]BatteryStatus{{
		Percent: 80, Status: "Discharging", Capacity: 100, CycleCount: 4,
	}}, ThermalStatus{AdapterPower: 94}, true)
	if summary := stripANSI(onBattery.lines[len(onBattery.lines)-1]); strings.Contains(summary, "94W") {
		t.Fatalf("expected no adapter watts on battery, got %q", summary)
	}
}

// The Disk row is label, bar and "used, free" text. A card narrower than the
// full row (two columns on an 81 to 93 column terminal) shortens the bar, never
// the text, so the free figure stays readable; a wide card keeps the 16-cell bar.
func TestDiskCardShortensBarBeforeText(t *testing.T) {
	disk := DiskStatus{Mount: "/", Total: 926 << 30, Used: 627 << 30, Purgeable: 96 << 30, UsedPercent: 67.7, Fstype: "apfs"}
	wide := stripANSI(renderDiskCard([]DiskStatus{disk}, DiskIOStatus{}, 0, false, 80).lines[0])
	if !strings.Contains(wide, strings.Repeat("█", 10)+strings.Repeat("░", 6)) {
		t.Fatalf("wide card should keep the 16-cell bar, got %q", wide)
	}
	for _, width := range []int{38, 40, 43} {
		card := renderDiskCard([]DiskStatus{disk}, DiskIOStatus{}, 0, false, width)
		for row := range strings.SplitSeq(stripANSI(renderCard(card, width)), "\n") {
			if strings.HasPrefix(strings.TrimSpace(row), "INTR") && !strings.HasSuffix(strings.TrimRight(row, " "), "203G free") {
				t.Fatalf("width %d: disk row lost its free text: %q", width, row)
			}
		}
	}

	external := DiskStatus{Mount: "/Volumes/Backup", Total: 2000 << 30, Used: 1500 << 30, UsedPercent: 75, External: true}
	card := renderDiskCard([]DiskStatus{disk, external}, DiskIOStatus{}, 0, false, 40)
	barCells := func(line string) int { return strings.Count(line, "█") + strings.Count(line, "░") }
	if a, b := barCells(stripANSI(card.lines[0])), barCells(stripANSI(card.lines[1])); a != b {
		t.Fatalf("disk rows should share one bar width so their text lines up, got %d and %d", a, b)
	}
}

func TestColorizeTemp(t *testing.T) {
	tests := []struct {
		name string
		temp float64
	}{
		{"very low", 20.0},
		{"low", 40.0},
		{"normal range", 55.0},
		{"at warn threshold", 65.0},
		{"warn range", 75.0},
		{"just below danger", 84.9},
		{"at danger threshold", 85.0},
		{"high", 92.0},
		{"very high", 95.0},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := colorizeTemp(tt.temp)
			if got == "" {
				t.Errorf("colorizeTemp(%v) returned empty string", tt.temp)
			}
		})
	}
}

func TestMiniBar(t *testing.T) {
	tests := []struct {
		name    string
		percent float64
	}{
		{"zero", 0},
		{"negative", -5},
		{"low", 15},
		{"at first step", 20},
		{"mid", 50},
		{"high", 75},
		{"full", 100},
		{"over 100", 120},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := miniBar(tt.percent)
			if got == "" {
				t.Errorf("miniBar(%v) returned empty string", tt.percent)
				return
			}
			gotClean := stripANSI(got)
			gotRuneCount := len([]rune(gotClean))
			if gotRuneCount != 5 {
				t.Errorf("miniBar(%v) rune count = %d, want 5", tt.percent, gotRuneCount)
			}
		})
	}
}

func TestIoBar(t *testing.T) {
	tests := []struct {
		name string
		rate float64
	}{
		{"zero", 0},
		{"very low", 5},
		{"low normal", 20},
		{"at warn threshold", 30},
		{"warn range", 50},
		{"just below danger", 79},
		{"at danger threshold", 80},
		{"high", 100},
		{"very high", 200},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := ioBar(tt.rate)
			if got == "" {
				t.Errorf("ioBar(%v) returned empty string", tt.rate)
				return
			}
			gotClean := stripANSI(got)
			gotRuneCount := len([]rune(gotClean))
			if gotRuneCount != 5 {
				t.Errorf("ioBar(%v) rune count = %d, want 5", tt.rate, gotRuneCount)
			}
		})
	}
}

func TestFormatDiskLine(t *testing.T) {
	tests := []struct {
		name         string
		label        string
		disk         DiskStatus
		wantUsed     string
		wantFree     string
		wantNoSubstr string
	}{
		{
			name:         "empty label defaults to DISK",
			label:        "",
			disk:         DiskStatus{UsedPercent: 50.5, Used: 100 << 30, Total: 200 << 30},
			wantUsed:     "100G used",
			wantFree:     "100G free",
			wantNoSubstr: "%",
		},
		{
			name:         "internal disk",
			label:        "INTR",
			disk:         DiskStatus{UsedPercent: 67.2, Used: 336 << 30, Total: 500 << 30},
			wantUsed:     "336G used",
			wantFree:     "164G free",
			wantNoSubstr: "%",
		},
		{
			name:         "external disk",
			label:        "EXTR1",
			disk:         DiskStatus{UsedPercent: 85.0, Used: 850 << 30, Total: 1000 << 30},
			wantUsed:     "850G used",
			wantFree:     "150G free",
			wantNoSubstr: "%",
		},
		{
			name:         "low usage",
			label:        "INTR",
			disk:         DiskStatus{UsedPercent: 15.3, Used: 15 << 30, Total: 100 << 30},
			wantUsed:     "15G used",
			wantFree:     "85G free",
			wantNoSubstr: "%",
		},
		{
			name:         "used exceeds total clamps free to zero",
			label:        "INTR",
			disk:         DiskStatus{UsedPercent: 110.0, Used: 110 << 30, Total: 100 << 30},
			wantUsed:     "110G used",
			wantFree:     "0 free",
			wantNoSubstr: "%",
		},
		{
			name:         "purgeable space is excluded from immediate free space",
			label:        "INTR",
			disk:         DiskStatus{UsedPercent: 64.9, Used: 1226 << 30, Total: 1860 << 30, Purgeable: 141 << 30},
			wantUsed:     "1T used",
			wantFree:     "493G free",
			wantNoSubstr: "%",
		},
		{
			name:         "purgeable exceeds available space clamps free to zero",
			label:        "INTR",
			disk:         DiskStatus{UsedPercent: 90, Used: 90 << 30, Total: 100 << 30, Purgeable: 20 << 30},
			wantUsed:     "90G used",
			wantFree:     "0 free",
			wantNoSubstr: "%",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := formatDiskLine(tt.label, tt.disk)
			if got == "" {
				t.Errorf("formatDiskLine(%q, ...) returned empty string", tt.label)
				return
			}
			expectedLabel := tt.label
			if expectedLabel == "" {
				expectedLabel = "DISK"
			}
			if !strings.Contains(got, expectedLabel) {
				t.Errorf("formatDiskLine(%q, ...) = %q, should contain label %q", tt.label, got, expectedLabel)
			}
			if !strings.Contains(got, tt.wantUsed) {
				t.Errorf("formatDiskLine(%q, ...) = %q, should contain used value %q", tt.label, got, tt.wantUsed)
			}
			if !strings.Contains(got, tt.wantFree) {
				t.Errorf("formatDiskLine(%q, ...) = %q, should contain free value %q", tt.label, got, tt.wantFree)
			}
			if tt.wantNoSubstr != "" && strings.Contains(got, tt.wantNoSubstr) {
				t.Errorf("formatDiskLine(%q, ...) = %q, should not contain %q", tt.label, got, tt.wantNoSubstr)
			}
		})
	}
}

func TestRenderDiskCardAddsMetaLineForSingleDisk(t *testing.T) {
	card := renderDiskCard([]DiskStatus{{
		UsedPercent: 28.4,
		Used:        263 << 30,
		Total:       926 << 30,
		Fstype:      "apfs",
	}}, DiskIOStatus{ReadRate: 0, WriteRate: 0.1}, 0, false, 0)

	if len(card.lines) != 3 {
		t.Fatalf("renderDiskCard() single disk expected 3 lines, got %d", len(card.lines))
	}

	meta := stripANSI(card.lines[1])
	if meta != "Total  926G · APFS" {
		t.Fatalf("renderDiskCard() single disk meta line = %q, want %q", meta, "Total  926G · APFS")
	}
}

func TestRenderDiskCardMetaLineShowsPurgeable(t *testing.T) {
	card := renderDiskCard([]DiskStatus{{
		UsedPercent: 64.9,
		Used:        1226 << 30,
		Total:       926 << 30,
		Fstype:      "apfs",
		Purgeable:   141 << 30,
	}}, DiskIOStatus{}, 0, false, 0)

	meta := stripANSI(card.lines[1])
	if meta != "Total  926G · APFS · 141G purgeable" {
		t.Fatalf("renderDiskCard() meta line = %q, want %q", meta, "Total  926G · APFS · 141G purgeable")
	}
}

func TestRenderDiskCardDoesNotAddMetaLineForMultipleDisks(t *testing.T) {
	card := renderDiskCard([]DiskStatus{
		{UsedPercent: 28.4, Used: 263 << 30, Total: 926 << 30, Fstype: "apfs"},
		{UsedPercent: 50.0, Used: 500 << 30, Total: 1000 << 30, Fstype: "apfs"},
	}, DiskIOStatus{}, 0, false, 0)

	if len(card.lines) != 3 {
		t.Fatalf("renderDiskCard() multiple disks expected 3 lines, got %d", len(card.lines))
	}

	for _, line := range card.lines {
		if stripANSI(line) == "Total  926G · APFS" || stripANSI(line) == "Total  1000G · APFS" {
			t.Fatalf("renderDiskCard() multiple disks should not add meta line, got %q", line)
		}
	}
}

func TestRenderDiskCardOmitsTrashFromMainView(t *testing.T) {
	disk := DiskStatus{UsedPercent: 50, Used: 500 << 30, Total: 1000 << 30, Fstype: "apfs"}
	tests := []struct {
		name      string
		trashSize uint64
		approx    bool
	}{
		{"no trash", 0, false},
		{"1.5 GB exact", 1536 << 20, false},
		{"approx 12 GB", 12 << 30, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			card := renderDiskCard([]DiskStatus{disk}, DiskIOStatus{}, tt.trashSize, tt.approx, 0)
			ioLine := ""
			trashLine := ""
			for _, line := range card.lines {
				s := stripANSI(line)
				if strings.HasPrefix(s, "I/O") {
					ioLine = s
				}
				if strings.HasPrefix(s, "Trash") {
					trashLine = s
				}
			}
			if ioLine == "" {
				t.Fatal("expected I/O line")
			}
			if trashLine != "" {
				t.Fatalf("expected no trash line in main view, got %q", trashLine)
			}
		})
	}
}

func TestRenderDiskCardUsesGraphicIOLine(t *testing.T) {
	card := renderDiskCard([]DiskStatus{
		{UsedPercent: 50.0, Used: 500 << 30, Total: 1000 << 30},
		{UsedPercent: 95.0, Used: 18 << 30, Total: 18<<30 + 472<<20, External: true},
		{UsedPercent: 95.0, Used: 16 << 30, Total: 16<<30 + 444<<20, External: true},
	}, DiskIOStatus{ReadRate: 0, WriteRate: 24.6}, 101<<20, false, 0)

	if len(card.lines) != 4 {
		t.Fatalf("renderDiskCard() expected 4 lines without trash, got %d", len(card.lines))
	}
	if got := stripANSI(card.lines[3]); got != "I/O    ▯▯▯▯▯ R 0 · ▮▮▯▯▯ W 25 MB/s" {
		t.Fatalf("I/O line = %q", got)
	}
}

// SMART earns a row only when a disk is failing. "Verified" needs no action,
// and USB enclosures rarely pass SMART through, so healthy machines used to
// carry a row that said nothing and grew with every disk attached.
func TestRenderDiskCardShowsSMARTOnlyWhenFailing(t *testing.T) {
	healthy := renderDiskCard([]DiskStatus{
		{UsedPercent: 30, Used: 30 << 30, Total: 100 << 30, SmartStatus: smartStatusVerified},
		{UsedPercent: 20, Used: 20 << 30, Total: 100 << 30, External: true, SmartStatus: smartStatusUnsupported},
	}, DiskIOStatus{}, 0, false, 0)
	for _, line := range healthy.lines {
		if strings.Contains(stripANSI(line), "SMART") {
			t.Fatalf("healthy disks should not render a SMART row, got %q", stripANSI(line))
		}
	}

	failing := renderDiskCard([]DiskStatus{{
		UsedPercent: 30,
		Used:        30 << 30,
		Total:       100 << 30,
		SmartStatus: smartStatusFailing,
	}}, DiskIOStatus{}, 0, false, 0)
	var smartLine string
	for _, line := range failing.lines {
		if strings.Contains(stripANSI(line), "SMART") {
			smartLine = stripANSI(line)
		}
	}
	if smartLine == "" {
		t.Fatal("a failing disk must still render a SMART row")
	}
	if !strings.Contains(smartLine, "Failing") || !strings.Contains(smartLine, "Back up now") {
		t.Fatalf("failing SMART row must name the state and the action, got %q", smartLine)
	}
}

func TestRenderDiskCardHighlightsFailingSMARTAndFitsNarrowWidth(t *testing.T) {
	card := renderDiskCard([]DiskStatus{
		{UsedPercent: 30, Used: 30 << 30, Total: 100 << 30, SmartStatus: smartStatusFailing},
		{UsedPercent: 20, Used: 20 << 30, Total: 100 << 30, External: true, SmartStatus: smartStatusUnknown},
	}, DiskIOStatus{}, 0, false, 0)

	smartLine := card.lines[2]
	if !strings.Contains(smartLine, dangerStyle.Render("FAIL")) ||
		!strings.Contains(smartLine, dangerStyle.Render("Back up now")) {
		t.Fatalf("failing SMART line lacks danger styling or backup hint: %q", smartLine)
	}

	const narrowWidth = 38
	rendered := renderCard(card, narrowWidth)
	for line := range strings.Lines(rendered) {
		if lipgloss.Width(stripANSI(line)) > narrowWidth {
			t.Fatalf("narrow disk card line exceeds %d columns: %q", narrowWidth, line)
		}
	}
	if plain := stripANSI(rendered); !strings.Contains(plain, "Back up now") {
		t.Fatalf("narrow disk card lost backup hint: %q", plain)
	} else if !strings.Contains(plain, "FAIL") {
		t.Fatalf("narrow disk card lost failing status: %q", plain)
	}
}

func TestGetScoreStyle(t *testing.T) {
	tests := []struct {
		name  string
		score int
	}{
		{"critical low", 10},
		{"poor low", 25},
		{"just below fair", 39},
		{"at fair threshold", 40},
		{"fair range", 50},
		{"just below good", 59},
		{"at good threshold", 60},
		{"good range", 70},
		{"just below excellent", 74},
		{"at excellent threshold", 75},
		{"excellent range", 85},
		{"just below perfect", 89},
		{"perfect", 90},
		{"max", 100},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			style := getScoreStyle(tt.score)
			if style.GetForeground() == nil {
				t.Errorf("getScoreStyle(%d) returned style with no foreground color", tt.score)
			}
		})
	}
}

func TestSparkline(t *testing.T) {
	tests := []struct {
		name    string
		history []float64
		current float64
		width   int
		wantLen int
	}{
		{
			name:    "empty history",
			history: []float64{},
			current: 1.5,
			width:   10,
			wantLen: 10,
		},
		{
			name:    "short history padded",
			history: []float64{1.0, 2.0, 3.0},
			current: 3.0,
			width:   10,
			wantLen: 10,
		},
		{
			name:    "exact width",
			history: []float64{1.0, 2.0, 3.0, 4.0, 5.0},
			current: 5.0,
			width:   5,
			wantLen: 5,
		},
		{
			name:    "history longer than width",
			history: []float64{1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0},
			current: 10.0,
			width:   5,
			wantLen: 5,
		},
		{
			name:    "low current value ok style",
			history: []float64{1.0, 1.5, 2.0},
			current: 2.0,
			width:   5,
			wantLen: 5,
		},
		{
			name:    "medium current value warn style",
			history: []float64{3.0, 4.0, 5.0},
			current: 5.0,
			width:   5,
			wantLen: 5,
		},
		{
			name:    "high current value danger style",
			history: []float64{8.0, 9.0, 10.0},
			current: 10.0,
			width:   5,
			wantLen: 5,
		},
		{
			name:    "all identical values flatline",
			history: []float64{5.0, 5.0, 5.0, 5.0, 5.0},
			current: 5.0,
			width:   5,
			wantLen: 5,
		},
		{
			name:    "zero width edge case",
			history: []float64{1.0, 2.0, 3.0},
			current: 2.0,
			width:   0,
			wantLen: 0,
		},
		{
			name:    "width of 1",
			history: []float64{1.0, 2.0, 3.0},
			current: 2.0,
			width:   1,
			wantLen: 1,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := sparkline(tt.history, tt.current, tt.width)
			if tt.width == 0 {
				return
			}
			if got == "" {
				t.Errorf("sparkline() returned empty string")
				return
			}
			gotClean := stripANSI(got)
			if len([]rune(gotClean)) != tt.wantLen {
				t.Errorf("sparkline() rune length = %d, want %d", len([]rune(gotClean)), tt.wantLen)
			}
		})
	}
}

func TestRenderHeaderErrorReturnsMoleOnce(t *testing.T) {
	header, mole := renderHeader(MetricsSnapshot{}, "boom", 0, 120, false)

	if mole != "" {
		t.Fatalf("renderHeader() mole return should be empty on error to avoid duplicate render, got %q", mole)
	}
	if !strings.Contains(header, "ERROR: boom") {
		t.Fatalf("renderHeader() missing error text, got %q", header)
	}
	if strings.Count(header, "/\\_/\\") != 1 {
		t.Fatalf("renderHeader() should contain one mole frame in error state, got %d", strings.Count(header, "/\\_/\\"))
	}
}

func TestStatusDiagnosisLinePrioritizesFailingSMART(t *testing.T) {
	m := MetricsSnapshot{
		CPU:   CPUStatus{Usage: 95},
		Disks: []DiskStatus{{SmartStatus: smartStatusFailing}},
	}

	if got := statusDiagnosisLine(m); got != "SMART failing, back up now" {
		t.Fatalf("statusDiagnosisLine() = %q", got)
	}
}

func TestStatusDiagnosisLineUsesTopCPUProcess(t *testing.T) {
	stale := false
	m := MetricsSnapshot{
		CPU:          CPUStatus{Usage: 95},
		ProcessStale: &stale,
		TopProcesses: []ProcessInfo{
			{Name: "Safari", CPU: 12},
			{Name: "Xcode", CPU: 82},
		},
	}

	got := statusDiagnosisLine(m)
	if got != "Xcode high CPU" {
		t.Fatalf("statusDiagnosisLine() = %q, want top CPU process", got)
	}
}

func TestStatusDiagnosisLineDoesNotNameStaleCPUProcess(t *testing.T) {
	stale := true
	m := MetricsSnapshot{
		CPU:          CPUStatus{Usage: 95},
		ProcessStale: &stale,
		TopProcesses: []ProcessInfo{{Name: "Xcode", CPU: 82}},
	}

	if got := statusDiagnosisLine(m); got != "CPU load high" {
		t.Fatalf("statusDiagnosisLine() = %q, want generic live-system diagnosis", got)
	}
}

func TestStatusDiagnosisLineUsesMemoryContributorWhenCPUIsCalm(t *testing.T) {
	stale := false
	m := MetricsSnapshot{
		CPU:          CPUStatus{Usage: 20},
		ProcessStale: &stale,
		Memory: MemoryStatus{
			UsedPercent: 86,
			Pressure:    "warn",
		},
		TopProcesses:     []ProcessInfo{{Name: "Finder", CPU: 9, Memory: 2}},
		topMemoryProcess: ProcessInfo{Name: "Chrome", Memory: 31},
	}

	got := statusDiagnosisLine(m)
	if got != "Chrome memory pressure" {
		t.Fatalf("statusDiagnosisLine() = %q, want memory contributor", got)
	}
}

func TestStatusDiagnosisLineDoesNotNameUnknownMemoryProcess(t *testing.T) {
	m := MetricsSnapshot{
		CPU: CPUStatus{Usage: 20},
		Memory: MemoryStatus{
			UsedPercent: 86,
			Pressure:    "warn",
		},
		topMemoryProcess: ProcessInfo{Name: "Chrome", Memory: 31},
	}

	if got := statusDiagnosisLine(m); got != "Memory pressure high" {
		t.Fatalf("statusDiagnosisLine() = %q, want generic diagnosis for unknown freshness", got)
	}
}

func TestStatusDiagnosisLineExcludesPurgeableFromFree(t *testing.T) {
	// Finder counts 25G as free here, and 20G of that is purgeable.
	disk := DiskStatus{Mount: "/", Total: 500 << 30, Used: 475 << 30, UsedPercent: 95, Purgeable: 20 << 30}

	got := statusDiagnosisLine(MetricsSnapshot{Disks: []DiskStatus{disk}})
	if got != "Disk low, 5G free" {
		t.Fatalf("statusDiagnosisLine() = %q, want the free space the Disk card shows", got)
	}
}

func TestStatusDiagnosisLineFallsBackToAllClear(t *testing.T) {
	m := MetricsSnapshot{
		CPU:            CPUStatus{Usage: 10},
		Memory:         MemoryStatus{UsedPercent: 20, Pressure: "normal"},
		HealthScoreMsg: "Excellent",
	}

	got := statusDiagnosisLine(m)
	if got != "All clear" {
		t.Fatalf("statusDiagnosisLine() = %q, want All clear", got)
	}
}

func TestBatteryServiceConditionOutranksHealthyCapacity(t *testing.T) {
	// An IOKit service condition (IOPSKeys.h) and the wording macOS shows users.
	for _, condition := range []string{"Check Battery", "Service Recommended"} {
		battery := BatteryStatus{Percent: 50, Capacity: 89, CycleCount: 175, Health: condition, Status: "Discharging"}
		card := renderBatteryCard([]BatteryStatus{battery}, ThermalStatus{}, true)
		rendered := strings.Join(card.lines, "\n")
		if !strings.Contains(rendered, condition) || strings.Contains(rendered, "Healthy") {
			t.Fatalf("battery card hid the macOS service condition %q: %q", condition, rendered)
		}

		m := MetricsSnapshot{
			CPU:            CPUStatus{Usage: 10},
			Memory:         MemoryStatus{UsedPercent: 20, Pressure: "normal"},
			Batteries:      []BatteryStatus{battery},
			HealthScoreMsg: "Excellent",
		}
		if got := statusDiagnosisLine(m); got != "Battery condition: "+condition {
			t.Fatalf("statusDiagnosisLine() = %q, want the macOS service condition %q", got, condition)
		}
	}

	battery := BatteryStatus{Percent: 50, Capacity: 89, CycleCount: 175, Status: "Discharging"}

	for _, condition := range []string{"Good", "Normal"} {
		battery.Health = condition
		card := renderBatteryCard([]BatteryStatus{battery}, ThermalStatus{}, true)
		if rendered := strings.Join(card.lines, "\n"); !strings.Contains(rendered, "Healthy") {
			t.Fatalf("%q condition lost the capacity label: %q", condition, rendered)
		}
	}
}

func TestRenderProcessCardAddsInlineMemoryWithoutExtraRows(t *testing.T) {
	card := renderProcessCard([]ProcessInfo{
		{Name: "Chrome", CPU: 12, Memory: 22, MemoryBytes: 2 * 1024 * 1024 * 1024},
		{Name: "Xcode", CPU: 95, Memory: 8, MemoryBytes: 512 * 1024 * 1024},
	}, colWidth)

	if len(card.lines) != 2 {
		t.Fatalf("renderProcessCard() lines = %d, want 2", len(card.lines))
	}
	plain := stripANSI(strings.Join(card.lines, "\n"))
	if !strings.Contains(plain, "2.0G") {
		t.Fatalf("renderProcessCard() missing resident memory hint, got %q", plain)
	}
	if !strings.Contains(plain, "95.0%") {
		t.Fatalf("renderProcessCard() missing cpu value, got %q", plain)
	}
}

func TestRenderProcessCardShowsCollectingWhenEmpty(t *testing.T) {
	card := renderProcessCard(nil, colWidth)

	if len(card.lines) != 1 {
		t.Fatalf("renderProcessCard() empty lines = %d, want 1", len(card.lines))
	}
	if got := stripANSI(card.lines[0]); got != "Collecting..." {
		t.Fatalf("renderProcessCard() empty line = %q", got)
	}
}

func TestBuildCardsMarksStaleProcessSampleAtNarrowAndWideWidths(t *testing.T) {
	stale := true
	collectedAt := time.Date(2026, time.August, 30, 9, 7, 0, 0, time.Local)
	snapshot := MetricsSnapshot{
		TopProcesses:       []ProcessInfo{{Name: "Xcode", CPU: 82}},
		ProcessStale:       &stale,
		ProcessCollectedAt: &collectedAt,
	}

	for _, width := range []int{5, 19, 20, 56} {
		cards := buildCards(snapshot, width, 0, true)
		processCard := cards[4]
		rendered := stripANSI(renderCard(processCard, width))
		if !strings.Contains(rendered, "STALE") {
			t.Fatalf("process card width %d missing stale marker: %q", width, rendered)
		}
		if width >= 19 && !strings.Contains(rendered, "82.0%") {
			t.Fatalf("process card width %d should retain cached process metrics: %q", width, rendered)
		}
		if width >= 56 && !strings.Contains(rendered, "Xcode") {
			t.Fatalf("wide process card should retain the cached process name: %q", rendered)
		}
	}
}

func TestBuildCardsMarksUnknownProcessFreshness(t *testing.T) {
	snapshot := MetricsSnapshot{
		TopProcesses: []ProcessInfo{{Name: "Xcode", CPU: 82}},
	}

	cards := buildCards(snapshot, 56, 0, true)
	rendered := stripANSI(renderCard(cards[4], 56))
	if !strings.Contains(rendered, "UNKNOWN") || !strings.Contains(rendered, "Xcode") {
		t.Fatalf("unknown-freshness process card should label retained evidence: %q", rendered)
	}
}

func TestBuildCardsDistinguishesEmptyProcessSampleStates(t *testing.T) {
	fresh := false
	stale := true
	zero := 0
	tests := []struct {
		name     string
		snapshot MetricsSnapshot
		want     string
	}{
		{name: "fresh empty", snapshot: MetricsSnapshot{ProcessStale: &fresh}, want: "No process activity"},
		{name: "fresh alert only", snapshot: MetricsSnapshot{ProcessStale: &fresh, ProcessAlerts: []ProcessAlert{{Status: "active"}}}, want: "No process rows · active alert above"},
		{name: "stale empty", snapshot: MetricsSnapshot{ProcessStale: &stale}, want: "STALE · no retained process activity"},
		{name: "stale measured zero", snapshot: MetricsSnapshot{ProcessStale: &stale, ZombieCount: &zero}, want: "STALE · no retained process activity"},
		{name: "unknown retained alert", snapshot: MetricsSnapshot{ProcessAlerts: []ProcessAlert{{Status: "active"}}}, want: "UNKNOWN · process sample unavailable"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			cards := buildCards(tt.snapshot, 38, 0, true)
			rendered := stripANSI(renderCard(cards[4], 38))
			if !strings.Contains(rendered, tt.want) {
				t.Fatalf("process state should render %q, got %q", tt.want, rendered)
			}
			if strings.Contains(rendered, "Collecting") {
				t.Fatalf("known or retained process state should not look like initial collection, got %q", rendered)
			}
		})
	}
}

func TestRenderProcessCardKeepsThreeProcessRowsWithZombiesPresent(t *testing.T) {
	// The zombie row used to take one of the three slots and spend it on
	// kernel vocabulary. The count stays in `status --json`; the card shows
	// processes.
	card := renderProcessCard(
		[]ProcessInfo{
			{Name: "Chrome", CPU: 12, MemoryBytes: 512 << 20},
			{Name: "WindowServer", CPU: 8, MemoryBytes: 256 << 20},
			{Name: "Xcode", CPU: 4, MemoryBytes: 128 << 20},
		},
		colWidth,
	)

	if len(card.lines) != 3 {
		t.Fatalf("renderProcessCard() lines = %d, want 3", len(card.lines))
	}
	joined := stripANSI(strings.Join(card.lines, "\n"))
	if !strings.Contains(joined, "Xcode") {
		t.Fatalf("third process row should be rendered, got %q", joined)
	}
	if strings.Contains(strings.ToLower(joined), "zombie") {
		t.Fatalf("the card must not carry zombie vocabulary: %q", joined)
	}
}

func TestRenderProcessCardAlignsMetricColumns(t *testing.T) {
	const wideCardWidth = 56
	card := renderProcessCard([]ProcessInfo{
		{Name: "duetexpertd", CPU: 97.3, MemoryBytes: 75 << 20},
		{Name: "WindowServer", CPU: 46.8, MemoryBytes: 352 << 20},
		{Name: "Xcode", CPU: 24.3, MemoryBytes: 1018 << 20},
	}, wideCardWidth)

	if len(card.lines) != 3 {
		t.Fatalf("renderProcessCard() lines = %d, want 3", len(card.lines))
	}
	lines := make([]string, 0, len(card.lines))
	for _, line := range card.lines {
		lines = append(lines, stripANSI(line))
	}

	barText := []string{
		"███████████████░",
		"███████░░░░░░░░░",
		"███░░░░░░░░░░░░░",
	}
	memoryText := []string{"75.0M", "352.0M", "1018.0M"}
	barCol := strings.Index(lines[0], barText[0])
	if barCol != metricLabelWidth+1 {
		t.Fatalf("process bar column = %d, want %d in %q", barCol, metricLabelWidth+1, lines[0])
	}
	afterBar := lines[0][barCol+len(barText[0]):]
	if !strings.HasPrefix(afterBar, "  97.3%") {
		t.Fatalf("process percent should sit one column closer to the bar, got %q", lines[0])
	}
	percentCol := strings.Index(lines[0], "%")
	memoryEndCol := strings.Index(lines[0], memoryText[0]) + len(memoryText[0])
	for i, line := range lines {
		if got := strings.Index(line, barText[i]); got != barCol {
			t.Fatalf("process bar column line %d = %d, want %d in %q", i, got, barCol, line)
		}
		if got := strings.Index(line, "%"); got != percentCol {
			t.Fatalf("process percent column line %d = %d, want %d in %q", i, got, percentCol, line)
		}
		gotMemoryEnd := strings.Index(line, memoryText[i]) + len(memoryText[i])
		if gotMemoryEnd != memoryEndCol {
			t.Fatalf("process memory column line %d ends at %d, want %d in %q", i, gotMemoryEnd, memoryEndCol, line)
		}
	}
	if lipgloss.Width(lines[0]) > wideCardWidth {
		t.Fatalf("renderProcessCard() line exceeds card width: %q", lines[0])
	}
	if !strings.Contains(lines[0], "duet") {
		t.Fatalf("renderProcessCard() should keep process name after metrics, got %q", lines[0])
	}
}

func TestRenderProcessCardFallsBackToMemoryPercent(t *testing.T) {
	card := renderProcessCard([]ProcessInfo{
		{Name: "Chrome", CPU: 12, Memory: 22},
	}, colWidth)

	plain := stripANSI(strings.Join(card.lines, "\n"))
	if !strings.Contains(plain, "M22%") {
		t.Fatalf("renderProcessCard() missing memory percent fallback, got %q", plain)
	}
}

func TestRenderHeaderUsesFastMetricSpecFallbacks(t *testing.T) {
	const ram = uint64(16 * 1024 * 1024 * 1024)
	const diskSize = uint64(512 * 1024 * 1024 * 1024)
	m := MetricsSnapshot{
		HealthScore: 90,
		Memory:      MemoryStatus{Total: ram},
		Disks:       []DiskStatus{{Mount: "/", Total: diskSize}},
	}

	header, _ := renderHeader(m, "", 0, 120, true)
	plain := stripANSI(header)
	wantRAM := "RAM " + humanBytes(ram)
	wantDisk := "Disk " + humanBytes(diskSize)
	if !strings.Contains(plain, wantRAM) || !strings.Contains(plain, wantDisk) {
		t.Fatalf("renderHeader() should label fast metric specs %q and %q, got %q", wantRAM, wantDisk, plain)
	}
	if strings.Contains(plain, humanBytes(ram)+"/"+humanBytes(diskSize)) {
		t.Fatalf("renderHeader() should not render RAM and disk as a slash pair, got %q", plain)
	}
}

func TestRenderHeaderWrapsOnNarrowWidth(t *testing.T) {
	m := MetricsSnapshot{
		HealthScore: 91,
		Hardware: HardwareInfo{
			Model:       "MacBook Pro",
			CPUModel:    "Apple M3 Max",
			TotalRAM:    "128GB",
			DiskSize:    "4TB",
			RefreshRate: "120Hz",
			OSVersion:   "macOS 15.0",
		},
		Uptime: "10d 3h",
	}

	header, _ := renderHeader(m, "", 0, 38, true)
	for line := range strings.Lines(header) {
		if lipgloss.Width(stripANSI(line)) > 38 {
			t.Fatalf("renderHeader() line exceeds width: %q", line)
		}
	}
}

func TestRenderHeaderHidesOSAndUptimeOnNarrowWidth(t *testing.T) {
	m := MetricsSnapshot{
		HealthScore: 91,
		Hardware: HardwareInfo{
			Model:       "MacBook Pro",
			CPUModel:    "Apple M3 Max",
			TotalRAM:    "128GB",
			DiskSize:    "4TB",
			RefreshRate: "120Hz",
			OSVersion:   "macOS 15.0",
		},
		Uptime: "10d 3h",
	}

	header, _ := renderHeader(m, "", 0, 80, true)
	plain := stripANSI(header)
	if strings.Contains(plain, "macOS 15.0") {
		t.Fatalf("renderHeader() narrow width should hide os version, got %q", plain)
	}
	if strings.Contains(plain, "up 10d 3h") {
		t.Fatalf("renderHeader() narrow width should hide uptime, got %q", plain)
	}
}

func TestRenderHeaderKeepsLabeledSpecsOnCompactWidth(t *testing.T) {
	m := MetricsSnapshot{
		HealthScore: 91,
		Hardware: HardwareInfo{
			Model:       "MacBook Pro",
			CPUModel:    "Apple M4 Pro",
			TotalRAM:    "48G",
			DiskSize:    "926GB",
			RefreshRate: "120Hz",
		},
		GPU: []GPUStatus{{CoreCount: 20}},
	}

	header, _ := renderHeader(m, "", 0, 80, true)
	plain := stripANSI(header)
	if !strings.Contains(plain, "RAM 48G") || !strings.Contains(plain, "Disk 926GB") {
		t.Fatalf("renderHeader() compact width should keep labeled specs, got %q", plain)
	}
	if strings.Contains(plain, "48G/926GB") {
		t.Fatalf("renderHeader() compact width should not use slash specs, got %q", plain)
	}
	for line := range strings.Lines(header) {
		if lipgloss.Width(stripANSI(line)) > 80 {
			t.Fatalf("renderHeader() compact line exceeds width: %q", line)
		}
	}
}

func TestRenderHeaderDropsLowPriorityInfoToStaySingleLine(t *testing.T) {
	m := MetricsSnapshot{
		HealthScore: 90,
		Hardware: HardwareInfo{
			Model:       "MacBook Pro",
			CPUModel:    "Apple M2 Pro",
			TotalRAM:    "32.0 GB",
			DiskSize:    "460.4 GB",
			RefreshRate: "60Hz",
			OSVersion:   "macOS 26.3",
		},
		GPU:    []GPUStatus{{CoreCount: 19}},
		Uptime: "9d 13h",
	}

	header, _ := renderHeader(m, "", 0, 100, true)
	plain := stripANSI(header)
	if strings.Contains(plain, "\n") {
		t.Fatalf("renderHeader() should stay single line when trimming low-priority fields, got %q", plain)
	}
	if strings.Contains(plain, "macOS 26.3") {
		t.Fatalf("renderHeader() should drop os version when width is tight, got %q", plain)
	}
	if strings.Contains(plain, "up 9d 13h") {
		t.Fatalf("renderHeader() should drop uptime when width is tight, got %q", plain)
	}
}

func TestRenderCardWrapsOnNarrowWidth(t *testing.T) {
	card := cardData{
		icon:  iconCPU,
		title: "CPU",
		lines: []string{
			"Total  ████████████████  100.0% @ 85.0°C",
			"Load   12.34 / 8.90 / 7.65, 4P+4E",
		},
	}

	rendered := renderCard(card, 26)
	for line := range strings.Lines(rendered) {
		if lipgloss.Width(stripANSI(line)) > 26 {
			t.Fatalf("renderCard() line exceeds width: %q", line)
		}
	}
}

func TestRenderCPUCardLabelsCoreTiers(t *testing.T) {
	status := CPUStatus{LogicalCPU: 15, PCoreCount: 5, ECoreCount: 10}
	for _, tt := range []struct {
		top, lower, want string
	}{
		{"S", "P", "5S+10P"},
		{"", "", "5P+10E"},
	} {
		status.PCoreLabel, status.ECoreLabel = tt.top, tt.lower
		plain := stripANSI(strings.Join(renderCPUCard(status, ThermalStatus{}, 2).lines, "\n"))
		if !strings.Contains(plain, tt.want) {
			t.Fatalf("renderCPUCard() = %q, want core tiers %q", plain, tt.want)
		}
	}
}

func TestRenderCPUCardKeepsOnlyTwoHotCores(t *testing.T) {
	card := renderCPUCard(CPUStatus{
		Usage:      6.1,
		PerCore:    []float64{8.0, 27.9, 18.9, 16.8},
		Load1:      2.30,
		Load5:      2.27,
		Load15:     2.16,
		LogicalCPU: 4,
	}, ThermalStatus{}, 2)

	plain := stripANSI(strings.Join(card.lines, "\n"))
	if len(card.lines) != 4 {
		t.Fatalf("renderCPUCard() lines = %d, want 4", len(card.lines))
	}
	if strings.Count(plain, "Core") != 2 {
		t.Fatalf("renderCPUCard() should render two core rows, got %q", plain)
	}
	if !strings.Contains(plain, "Core2") || !strings.Contains(plain, "Core3") {
		t.Fatalf("renderCPUCard() should keep the two hottest cores, got %q", plain)
	}
}

func TestRenderCPUCardHonoursCoreCount(t *testing.T) {
	cpu := CPUStatus{
		Usage:      6.1,
		PerCore:    []float64{8.0, 27.9, 18.9, 16.8},
		LogicalCPU: 4,
	}

	// cpuCores = 0 means "all": every core gets a row.
	all := stripANSI(strings.Join(renderCPUCard(cpu, ThermalStatus{}, 0).lines, "\n"))
	if got := strings.Count(all, "Core"); got != 4 {
		t.Fatalf("cpuCores=0 should render all 4 cores, got %d rows: %q", got, all)
	}

	// A custom count lists exactly that many of the hottest cores.
	three := stripANSI(strings.Join(renderCPUCard(cpu, ThermalStatus{}, 3).lines, "\n"))
	if got := strings.Count(three, "Core"); got != 3 {
		t.Fatalf("cpuCores=3 should render 3 cores, got %d rows: %q", got, three)
	}

	// A count larger than the core total is clamped, not padded.
	many := stripANSI(strings.Join(renderCPUCard(cpu, ThermalStatus{}, 99).lines, "\n"))
	if got := strings.Count(many, "Core"); got != 4 {
		t.Fatalf("cpuCores=99 should clamp to 4 cores, got %d rows: %q", got, many)
	}
}

func TestNextCPUCoresCyclesAndWraps(t *testing.T) {
	want := []int{4, 8, 0, 2} // starting from 2, one full loop back to 2
	got := 2
	for i, exp := range want {
		got = nextCPUCores(got)
		if got != exp {
			t.Fatalf("step %d: nextCPUCores gave %d, want %d", i, got, exp)
		}
	}
	// An unknown value restarts the cycle at the default.
	if n := nextCPUCores(7); n != 2 {
		t.Fatalf("nextCPUCores(7) = %d, want default 2", n)
	}
}

func TestSmallerCPUCoresStepsDownAndFloors(t *testing.T) {
	for _, tc := range []struct{ from, want int }{
		{0, 8}, {8, 4}, {4, 2}, {2, 2}, {7, 2},
	} {
		if got := smallerCPUCores(tc.from); got != tc.want {
			t.Errorf("smallerCPUCores(%d) = %d, want %d", tc.from, got, tc.want)
		}
	}
}

// A tall CPU card must never push the frame past the window: the view steps the
// core count back down until it fits, so the lower cards stay on screen.
func TestViewShrinksCPUCardToFitHeight(t *testing.T) {
	cpu := CPUStatus{Usage: 6.1, LogicalCPU: 20}
	for i := range 20 {
		cpu.PerCore = append(cpu.PerCore, float64(i))
	}
	m := model{
		schedule: collectionSchedule{hasSnapshot: true},
		width:    120,
		metrics:  MetricsSnapshot{CPU: cpu},
		cpuCores: 0, // "all"
	}

	tall := m
	tall.height = 200
	if got := lipgloss.Height(tall.View().Content); got != 200 {
		t.Fatalf("tall window should render all cores and pad to 200, got %d", got)
	}

	short := m
	short.height = 20
	view := short.View().Content
	if got := lipgloss.Height(view); got > 20 {
		t.Fatalf("frame overflows a 20-line window: %d lines", got)
	}
	if strings.Count(stripANSI(view), "Core") > 8 {
		t.Error("short window should have stepped the core count down")
	}
}

func TestLayoutColumnRowsStacksBesideTallCard(t *testing.T) {
	tall := cardData{icon: iconCPU, title: "CPU", lines: make([]string, 12)}
	short := func(title string) cardData {
		return cardData{title: title, lines: []string{"x"}}
	}
	cards := []cardData{tall, short("GPU"), short("Memory"), short("Disk")}

	rows := layoutColumnRows(cards, colWidth)

	if len(rows) == 0 || len(rows[0].left) != 1 || rows[0].left[0].title != "CPU" {
		t.Fatalf("first row should seed its left cell with CPU, got %+v", rows)
	}
	// Several short cards stack beside the tall CPU to fill its height and keep
	// the following rows' titles aligned.
	if len(rows[0].right) < 2 {
		t.Errorf("tall CPU should be matched by >=2 stacked cards, got %d", len(rows[0].right))
	}
	// Every card is placed exactly once.
	total := 0
	for _, r := range rows {
		total += len(r.left) + len(r.right)
	}
	if total != len(cards) {
		t.Errorf("placed %d cards, want %d", total, len(cards))
	}
}

func TestRenderTwoColumnsAlignsRowTitles(t *testing.T) {
	mk := func(icon, title string, n int) cardData {
		lines := make([]string, n)
		for i := range lines {
			lines[i] = title
		}
		return cardData{icon: icon, title: title, lines: lines}
	}
	// A tall CPU beside short cards: GPU+Memory stack in row 0, then Disk and
	// Power form row 1 and must line up on the same output line.
	cards := []cardData{
		mk(iconCPU, "CPU", 11),
		mk(iconGPU, "GPU", 6),
		mk(iconMemory, "Memory", 4),
		mk(iconDisk, "Disk", 3),
		mk(iconBattery, "Power", 3),
	}

	out := stripANSI(renderTwoColumns(cards, 120))
	aligned := false
	for line := range strings.Lines(out) {
		if strings.Contains(line, "Disk") && strings.Contains(line, "Power") {
			aligned = true
			break
		}
	}
	if !aligned {
		t.Errorf("Disk and Power titles should sit on the same row:\n%s", out)
	}
}

func TestRenderTwoColumnsNeverGrowsFixedPairLayout(t *testing.T) {
	const width = 120
	cards := buildCards(MetricsSnapshot{}, width/2-4, 2, true)
	cw := width/2 - 2

	var fixedRows []string
	for i := 0; i < len(cards); i += 2 {
		left := renderCard(cards[i], cw)
		if i+1 >= len(cards) {
			fixedRows = append(fixedRows, left)
			continue
		}
		right := renderCard(cards[i+1], cw)
		fixedRows = append(fixedRows, lipgloss.JoinHorizontal(lipgloss.Top, left, "  ", right))
	}
	var spacedFixedRows []string
	for i, row := range fixedRows {
		if i > 0 {
			spacedFixedRows = append(spacedFixedRows, "")
		}
		spacedFixedRows = append(spacedFixedRows, row)
	}
	fixed := lipgloss.JoinVertical(lipgloss.Left, spacedFixedRows...)
	balanced := renderTwoColumns(cards, width)

	if got, limit := lipgloss.Height(balanced), lipgloss.Height(fixed); got > limit {
		t.Fatalf("balanced layout grew from %d to %d lines:\n%s", limit, got, stripANSI(balanced))
	}
}

func TestRenderTwoColumnsInsertsRowGap(t *testing.T) {
	cards := []cardData{
		{icon: iconCPU, title: "CPU", lines: []string{"Total  ok"}},
		{icon: iconMemory, title: "Memory", lines: []string{"Used   ok"}},
		{icon: iconDisk, title: "Disk", lines: []string{"INTR   ok"}},
		{icon: iconNetwork, title: "Network", lines: []string{"Down   ok"}},
	}

	rendered := stripANSI(renderTwoColumns(cards, 120))
	hasBlankRow := false
	for line := range strings.Lines(rendered) {
		if strings.TrimSpace(line) == "" {
			hasBlankRow = true
			break
		}
	}
	if !hasBlankRow {
		t.Fatalf("renderTwoColumns() should insert one blank row between card rows, got %q", rendered)
	}
}

func TestRenderMemoryCardHidesSwapSizeOnNarrowWidth(t *testing.T) {
	card := renderMemoryCard(MemoryStatus{
		Used:        8 << 30,
		Total:       16 << 30,
		Available:   8 << 30,
		UsedPercent: 50.0,
		SwapUsed:    482,
		SwapTotal:   1000,
	}, 38)

	if len(card.lines) < 3 {
		t.Fatalf("renderMemoryCard() expected at least 3 lines, got %d", len(card.lines))
	}

	swapLine := stripANSI(card.lines[2])
	if strings.Contains(swapLine, "/") {
		t.Fatalf("renderMemoryCard() narrow width should hide swap size, got %q", swapLine)
	}
}

// Now that the level is real (#1963), normal is the usual answer, so only warn
// and critical earn a line.
func TestRenderMemoryCardShowsPressureOnlyWhenItNeedsAttention(t *testing.T) {
	for pressure, want := range map[string]string{"": "", "normal": "", "warn": "Status warn", "critical": "Status critical"} {
		card := renderMemoryCard(MemoryStatus{Used: 8 << 30, Total: 16 << 30, Available: 8 << 30, UsedPercent: 50, Pressure: pressure}, 60)
		got := ""
		for _, line := range card.lines {
			if text := stripANSI(line); strings.HasPrefix(text, "Status") {
				got = text
			}
		}
		if got != want {
			t.Errorf("pressure %q: status line %q, want %q", pressure, got, want)
		}
	}
}

func TestRenderMemoryCardShowsSwapSizeOnWideWidth(t *testing.T) {
	card := renderMemoryCard(MemoryStatus{
		Used:        8 << 30,
		Total:       16 << 30,
		Available:   8 << 30,
		UsedPercent: 50.0,
		SwapUsed:    482,
		SwapTotal:   1000,
	}, 60)

	if len(card.lines) < 3 {
		t.Fatalf("renderMemoryCard() expected at least 3 lines, got %d", len(card.lines))
	}

	swapLine := stripANSI(card.lines[2])
	if !strings.Contains(swapLine, "/") {
		t.Fatalf("renderMemoryCard() wide width should include swap size, got %q", swapLine)
	}
}

func TestRenderMemoryCardUsesCollectedAvailableMemory(t *testing.T) {
	card := renderMemoryCard(MemoryStatus{
		Used:        12 << 30,
		Total:       16 << 30,
		Available:   9 << 30,
		UsedPercent: 75.0,
	}, 60)

	plain := stripANSI(strings.Join(card.lines, "\n"))
	if !strings.Contains(plain, "Free") || !strings.Contains(plain, "56.2%") {
		t.Fatalf("renderMemoryCard() should derive free percent from Available, got %q", plain)
	}
	if !strings.Contains(plain, "Avail  9.0 GB") {
		t.Fatalf("renderMemoryCard() should render collected Available memory, got %q", plain)
	}
}

func TestRenderMemoryCardCombinesCacheAndAvailable(t *testing.T) {
	card := renderMemoryCard(MemoryStatus{
		Used:        12 << 30,
		Total:       16 << 30,
		Available:   9 << 30,
		Cached:      2 << 30,
		UsedPercent: 75.0,
	}, 60)

	plain := stripANSI(strings.Join(card.lines, "\n"))
	if len(card.lines) != 4 {
		t.Fatalf("renderMemoryCard() lines = %d, want 4", len(card.lines))
	}
	if !strings.Contains(plain, "Cache  2.0 GB · Avail 9.0 GB") {
		t.Fatalf("renderMemoryCard() should combine cache and available memory, got %q", plain)
	}
}

func TestModelViewPadsToTerminalHeight(t *testing.T) {
	tests := []struct {
		name   string
		width  int
		height int
	}{
		{"narrow terminal", 60, 40},
		{"wide terminal", 120, 40},
		{"tall terminal", 120, 80},
		{"short terminal", 120, 10},
		{"zero height", 120, 0},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			m := model{
				width:    tt.width,
				height:   tt.height,
				schedule: collectionSchedule{hasSnapshot: true},
				metrics:  MetricsSnapshot{},
			}

			view := m.View().Content
			got := lipgloss.Height(view)
			if tt.height > 0 && got != tt.height {
				t.Errorf("View() height = %d, want %d (terminal height)", got, tt.height)
			}
		})
	}
}

func TestModelViewErrorRendersSingleMole(t *testing.T) {
	m := model{
		width:      120,
		height:     40,
		schedule:   collectionSchedule{hasSnapshot: true},
		metrics:    MetricsSnapshot{},
		errMessage: "boom",
		animFrame:  0,
		catHidden:  false,
	}

	view := m.View().Content
	if strings.Count(view, "/\\_/\\") != 1 {
		t.Fatalf("model.View() should render one mole frame in error state, got %d", strings.Count(view, "/\\_/\\"))
	}
}

func stripANSI(s string) string {
	var result strings.Builder
	i := 0
	for i < len(s) {
		if i < len(s)-1 && s[i] == '\x1b' && s[i+1] == '[' {
			i += 2
			for i < len(s) && (s[i] < 'A' || s[i] > 'Z') && (s[i] < 'a' || s[i] > 'z') {
				i++
			}
			if i < len(s) {
				i++
			}
		} else {
			result.WriteByte(s[i])
			i++
		}
	}
	return result.String()
}

func TestBatteryCardUnknownCapacityPreservesCycles(t *testing.T) {
	for _, tc := range []struct {
		name             string
		capacity, cycles int
		want             string
	}{
		{"capacity unavailable", 0, 100, "100 cycles"},
		{"known healthy capacity", 98, 100, "Healthy"},
		{"known worn capacity", 20, 50, "Service Soon"},
		{"known cycle warning", 0, 1001, "Fair"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			card := renderBatteryCard([]BatteryStatus{{Percent: 50, Capacity: tc.capacity, CycleCount: tc.cycles, Status: "Discharging"}}, ThermalStatus{}, true)
			rendered := strings.Join(card.lines, "\n")
			if !strings.Contains(rendered, tc.want) {
				t.Fatalf("missing %q in %q", tc.want, rendered)
			}
			if tc.capacity == 0 && strings.Contains(rendered, "Healthy") {
				t.Fatalf("unknown capacity rendered healthy: %q", rendered)
			}
			if strings.Contains(rendered, "·  ·") || strings.Contains(rendered, "· ·") {
				t.Fatalf("empty health label left a separator: %q", rendered)
			}
		})
	}
}

func TestBatteryCardUnknownCapacityKeepsSystemCondition(t *testing.T) {
	card := renderBatteryCard([]BatteryStatus{{Percent: 50, CycleCount: 100, Health: "Service Recommended", Status: "Discharging"}}, ThermalStatus{}, true)
	rendered := strings.Join(card.lines, "\n")
	if !strings.Contains(rendered, "Service Recommended") || !strings.Contains(rendered, "100 cycles") || strings.Contains(rendered, "Healthy") {
		t.Fatalf("independent system condition or cycles lost: %q", rendered)
	}
}
