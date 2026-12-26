package main

import (
	"testing"
	"time"

	"github.com/shirou/gopsutil/v4/disk"
)

func dmiTree(t *testing.T, vendor, product, version string) string {
	t.Helper()
	return writeTree(t, map[string]string{
		"sys/class/dmi/id/sys_vendor":      vendor + "\n",
		"sys/class/dmi/id/product_name":    product + "\n",
		"sys/class/dmi/id/product_version": version + "\n",
	})
}

func TestReadDMIModelFiltersPlaceholders(t *testing.T) {
	tests := []struct {
		name                     string
		vendor, product, version string
		want                     string
	}{
		{"real laptop", "LENOVO", "20XW00ABCD", "ThinkPad X1 Carbon Gen 9", "LENOVO 20XW00ABCD ThinkPad X1 Carbon Gen 9"},
		{"vendor repeated in product", "Dell Inc.", "Dell Inc. XPS 13 9310", "", "Dell Inc. XPS 13 9310"},
		{"board with only placeholders", "Default string", "Default string", "Default string", ""},
		{"oem placeholders", "To be filled by O.E.M.", "To be filled by O.E.M.", "To be filled by O.E.M.", ""},
		{"asus desktop placeholder", "System manufacturer", "System Product Name", "System Version", ""},
		{"placeholder product keeps real vendor", "ASUSTeK COMPUTER INC.", "System Product Name", "", "ASUSTeK COMPUTER INC."},
		{"qemu vendor alone", "QEMU", "", "", ""},
		{"qemu vendor with unknown fields", "QEMU", "Unknown", "Not Specified", ""},
		{"qemu with real description", "QEMU", "Standard PC (Q35 + ICH9, 2009)", "pc-q35-8.1", "QEMU Standard PC (Q35 + ICH9, 2009)"},
		{"numeric version dropped", "Acme", "Widget", "1.0", "Acme Widget"},
		{"empty", "", "", "", ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			root := dmiTree(t, tt.vendor, tt.product, tt.version)
			if got := readHardwareInfo(root).Model; got != tt.want {
				t.Fatalf("Model = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestReadDMIModelMissingFiles(t *testing.T) {
	if got := readHardwareInfo(t.TempDir()); got != (HardwareInfo{}) {
		t.Fatalf("readHardwareInfo(empty root) = %#v, want zero value so the header shows nothing", got)
	}
}

func TestReadCPUModelAndOSVersion(t *testing.T) {
	root := writeTree(t, map[string]string{
		"proc/cpuinfo":              "processor\t: 0\nvendor_id\t: GenuineIntel\nmodel name\t: 11th Gen   Intel(R) Core(TM) i7-1185G7 @ 3.00GHz\n\nprocessor\t: 1\nmodel name\t: other\n",
		"etc/os-release":            "NAME=\"Arch Linux\"\nPRETTY_NAME=\"Arch Linux\"\nID=arch\n",
		"proc/sys/kernel/osrelease": "6.12.1-arch1-1\n",
	})
	hw := readHardwareInfo(root)
	if hw.CPUModel != "11th Gen Intel(R) Core(TM) i7-1185G7 @ 3.00GHz" {
		t.Fatalf("CPUModel = %q", hw.CPUModel)
	}
	if hw.OSVersion != "Arch Linux, kernel 6.12.1-arch1-1" {
		t.Fatalf("OSVersion = %q", hw.OSVersion)
	}
}

func TestReadCPUModelARMFallsBackToModelThenEmpty(t *testing.T) {
	root := writeTree(t, map[string]string{
		"proc/cpuinfo": "processor\t: 0\nBogoMIPS\t: 108.00\n\nHardware\t: BCM2835\nModel\t\t: Raspberry Pi 4 Model B Rev 1.4\n",
	})
	if got := readCPUModel(root + "/proc/cpuinfo"); got != "BCM2835" {
		t.Fatalf("readCPUModel() = %q, want first fallback key (Hardware)", got)
	}
	bare := writeTree(t, map[string]string{"proc/cpuinfo": "processor\t: 0\n"})
	if got := readCPUModel(bare + "/proc/cpuinfo"); got != "" {
		t.Fatalf("readCPUModel() = %q, want empty rather than the architecture", got)
	}
}

func TestReadOSVersionFallbacks(t *testing.T) {
	usrLib := writeTree(t, map[string]string{
		"usr/lib/os-release": "PRETTY_NAME='Debian GNU/Linux 12 (bookworm)'\n",
	})
	if got := readOSVersion(usrLib); got != "Debian GNU/Linux 12 (bookworm)" {
		t.Fatalf("readOSVersion() = %q", got)
	}
	kernelOnly := writeTree(t, map[string]string{"proc/sys/kernel/osrelease": "5.15.0\n"})
	if got := readOSVersion(kernelOnly); got != "Linux 5.15.0" {
		t.Fatalf("readOSVersion() = %q", got)
	}
}

func TestFinishHardwareUsesRootFilesystemSize(t *testing.T) {
	disks := []DiskStatus{
		{Mount: "/data", Total: 4 << 40},
		{Mount: "/", Total: 512 << 30},
	}
	hw := finishHardware(HardwareInfo{}, 8<<30, disks)
	if hw.DiskSize != humanBytes(512<<30) || hw.TotalRAM != humanBytes(8<<30) {
		t.Fatalf("finishHardware() = %+v", hw)
	}
}

// Cache the machine identity, but keep the header in sync with the cards.
func TestCollectFullFillsHardwareAndCachesIt(t *testing.T) {
	origPartitions, origUsage := diskPartitionsFunc, diskUsageFunc
	origCPU, origMemory, origProcesses := collectCPUFunc, collectMemoryFunc, collectProcessesFunc
	t.Cleanup(func() {
		diskPartitionsFunc, diskUsageFunc = origPartitions, origUsage
		collectCPUFunc, collectMemoryFunc, collectProcessesFunc = origCPU, origMemory, origProcesses
	})
	t.Setenv("HOME", t.TempDir())

	ram, root := uint64(8<<30), uint64(2<<30)
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) {
		return []disk.PartitionStat{
			{Device: "/dev/vda2", Mountpoint: "/", Fstype: "ext4"},
			{Device: "/dev/vdb1", Mountpoint: "/data", Fstype: "ext4"},
		}, nil
	}
	diskUsageFunc = func(path string) (*disk.UsageStat, error) {
		if path == "/data" {
			return &disk.UsageStat{Total: 64 << 30}, nil
		}
		return &disk.UsageStat{Total: root}, nil
	}
	collectCPUFunc = func() (CPUStatus, error) { return CPUStatus{LogicalCPU: 2}, nil }
	collectMemoryFunc = func() (MemoryStatus, error) { return MemoryStatus{Total: ram}, nil }
	collectProcessesFunc = func() (processSample, error) { return processSample{}, nil }

	collector := NewCollector(ProcessWatchOptions{})
	snapshot, _ := collector.Collect()
	hw := snapshot.Hardware
	if hw.TotalRAM != humanBytes(8<<30) || hw.DiskSize != humanBytes(2<<30) {
		t.Fatalf("hardware info = %+v", hw)
	}

	identityAt := collector.lastHWAt

	// Fast frames publish live RAM but keep the last full disk list.
	t.Setenv("HOST_PROC", writeTree(t, map[string]string{"meminfo": "MemTotal: 16777216 kB\n"}))
	root = 4 << 30
	fast, _ := collector.CollectFast()
	if fast.Memory.Total != 16<<30 || fast.Hardware.TotalRAM != humanBytes(16<<30) || fast.Hardware.DiskSize != hw.DiskSize {
		t.Errorf("fast hardware = %+v, memory = %d", fast.Hardware, fast.Memory.Total)
	}

	ram = 0
	again, _ := collector.Collect()
	if collector.lastHWAt != identityAt || again.Hardware.OSVersion != hw.OSVersion {
		t.Fatalf("hardware was re-read inside the cache window: %+v", again.Hardware)
	}
	if again.Hardware.TotalRAM != humanBytes(16<<30) || again.Hardware.DiskSize != humanBytes(4<<30) {
		t.Errorf("after disk resize and missed RAM sample: %+v", again.Hardware)
	}

	// Even when identity refreshes, /data must not replace the missing root.
	collector.lastHWAt = time.Time{}
	ram, root = 32<<30, 0
	refreshed, _ := collector.Collect()
	if refreshed.Hardware.TotalRAM != humanBytes(32<<30) || refreshed.Hardware.DiskSize != humanBytes(4<<30) {
		t.Errorf("after RAM recovery and missed root sample: %+v", refreshed.Hardware)
	}

	// A filtered root can still be measured with statfs on the slow path.
	diskPartitionsFunc = func(bool) ([]disk.PartitionStat, error) { return nil, nil }
	ram, root = 0, 100<<30
	fallback, _ := NewCollector(ProcessWatchOptions{}).Collect()
	if fallback.Hardware.DiskSize != humanBytes(100<<30) || fallback.Hardware.TotalRAM != "" {
		t.Fatalf("hardware without disks = %+v, want statfs size and no RAM filler", fallback.Hardware)
	}
}
