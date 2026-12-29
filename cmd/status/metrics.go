package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/shirou/gopsutil/v4/disk"
	"github.com/shirou/gopsutil/v4/host"
)

// RingBuffer is a fixed-size circular buffer for float64 values.
type RingBuffer struct {
	data  []float64
	index int // Current insert position (oldest value)
	size  int // Number of valid elements
	cap   int // Total capacity
}

func NewRingBuffer(capacity int) *RingBuffer {
	return &RingBuffer{
		data: make([]float64, capacity),
		cap:  capacity,
	}
}

func (rb *RingBuffer) Add(val float64) {
	rb.data[rb.index] = val
	rb.index = (rb.index + 1) % rb.cap
	if rb.size < rb.cap {
		rb.size++
	}
}

// Slice returns the data in chronological order (oldest to newest).
func (rb *RingBuffer) Slice() []float64 {
	if rb.size == 0 {
		return nil
	}
	res := make([]float64, rb.size)
	if rb.size < rb.cap {
		// Not full yet: data is at [0 : size]
		copy(res, rb.data[:rb.size])
	} else {
		// Full: oldest is at index, then wrapped
		// data: [4, 5, 1, 2, 3] (cap=5, index=2, oldest=1)
		// want: [1, 2, 3, 4, 5]
		// part1: [index:] -> [1, 2, 3]
		// part2: [:index] -> [4, 5]
		copy(res, rb.data[rb.index:])
		copy(res[rb.cap-rb.index:], rb.data[:rb.index])
	}
	return res
}

type MetricsSnapshot struct {
	CollectedAt    time.Time    `json:"collected_at"`
	Host           string       `json:"host"`
	Platform       string       `json:"platform"`
	Uptime         string       `json:"uptime"`
	UptimeSeconds  uint64       `json:"uptime_seconds"`
	Procs          uint64       `json:"procs"`
	Hardware       HardwareInfo `json:"hardware"`
	HealthScore    int          `json:"health_score"`     // 0-100 system health score
	HealthScoreMsg string       `json:"health_score_msg"` // Brief explanation

	CPU                   CPUStatus          `json:"cpu"`
	GPU                   []GPUStatus        `json:"gpu"`
	Memory                MemoryStatus       `json:"memory"`
	Disks                 []DiskStatus       `json:"disks"`
	TrashSize             uint64             `json:"trash_size"`
	TrashApprox           bool               `json:"trash_approx"`
	DiskIO                DiskIOStatus       `json:"disk_io"`
	Network               []NetworkStatus    `json:"network"`
	NetworkHistory        NetworkHistory     `json:"network_history"`
	Proxy                 ProxyStatus        `json:"proxy"`
	Batteries             []BatteryStatus    `json:"batteries"`
	Thermal               ThermalStatus      `json:"thermal"`
	Sensors               []SensorReading    `json:"sensors"`
	Bluetooth             []BluetoothDevice  `json:"bluetooth"`
	TopProcesses          []ProcessInfo      `json:"top_processes"`
	topMemoryProcess      ProcessInfo        // Named by the memory pressure diagnosis; not part of the JSON contract.
	ProcessCollectedAt    *time.Time         `json:"process_collected_at,omitempty"`
	ProcessStale          *bool              `json:"process_stale,omitempty"`
	ZombieCount           *int               `json:"zombie_count,omitempty"`
	ZombieParents         []ZombieParent     `json:"zombie_parents"`
	ZombieParentsComplete *bool              `json:"zombie_parents_complete,omitempty"`
	ProcessWatch          ProcessWatchConfig `json:"process_watch"`
	ProcessAlerts         []ProcessAlert     `json:"process_alerts"`
}

type HardwareInfo struct {
	Model       string `json:"model"`        // MacBook Pro 14-inch, 2021
	CPUModel    string `json:"cpu_model"`    // Apple M1 Pro / Intel Core i7
	TotalRAM    string `json:"total_ram"`    // 16GB
	DiskSize    string `json:"disk_size"`    // 512GB
	OSVersion   string `json:"os_version"`   // macOS Sonoma 14.5
	RefreshRate string `json:"refresh_rate"` // 120Hz / 60Hz

	readFailed bool // A command failed and its field kept the previous value.
}

type DiskIOStatus struct {
	ReadRate  float64 `json:"read_rate"`  // MB/s
	WriteRate float64 `json:"write_rate"` // MB/s
}

type ProcessInfo struct {
	PID         int     `json:"pid"`
	PPID        int     `json:"ppid"`
	State       string  `json:"-"`
	Name        string  `json:"name"`
	Command     string  `json:"command"`
	CPU         float64 `json:"cpu"`
	Memory      float64 `json:"memory"` // Percent of physical memory, kept for compatibility.
	MemoryBytes uint64  `json:"memory_bytes,omitempty"`
}

type ZombieParent struct {
	PID   int    `json:"pid"`
	Name  string `json:"name"`
	Count int    `json:"count"`
}

type CPUStatus struct {
	Usage            float64   `json:"usage"`
	PerCore          []float64 `json:"per_core"`
	PerCoreEstimated bool      `json:"per_core_estimated"`
	Load1            float64   `json:"load1"`
	Load5            float64   `json:"load5"`
	Load15           float64   `json:"load15"`
	CoreCount        int       `json:"core_count"`
	LogicalCPU       int       `json:"logical_cpu"`
	PCoreCount       int       `json:"p_core_count"` // Top core tier (Apple Silicon)
	ECoreCount       int       `json:"e_core_count"` // Lower core tier (Apple Silicon)
	PCoreLabel       string    `json:"-"`            // Display letter for the top tier, such as S on M5 Pro
	ECoreLabel       string    `json:"-"`            // Display letter for the lower tier
}

type GPUStatus struct {
	Name        string  `json:"name"`
	Usage       float64 `json:"usage"`
	MemoryUsed  float64 `json:"memory_used"`
	MemoryTotal float64 `json:"memory_total"`
	CoreCount   int     `json:"core_count"`
	Note        string  `json:"note"`
}

type MemoryStatus struct {
	Used        uint64  `json:"used"`
	Total       uint64  `json:"total"`
	Available   uint64  `json:"available"`
	UsedPercent float64 `json:"used_percent"`
	SwapUsed    uint64  `json:"swap_used"`
	SwapTotal   uint64  `json:"swap_total"`
	Cached      uint64  `json:"cached"`   // File cache that can be freed if needed
	Pressure    string  `json:"pressure"` // macOS memory pressure: normal/warn/critical
}

type DiskStatus struct {
	Mount       string  `json:"mount"`
	Device      string  `json:"device"`
	Used        uint64  `json:"used"`
	Total       uint64  `json:"total"`
	UsedPercent float64 `json:"used_percent"`
	Fstype      string  `json:"fstype"`
	External    bool    `json:"external"`
	SmartStatus string  `json:"smart_status"`
	// Purgeable is the reclaimable purgeable bytes Finder counts as free on
	// macOS APFS. Zero when unknown.
	Purgeable uint64 `json:"purgeable,omitempty"`
}

type NetworkStatus struct {
	defaultTunnel bool    // Sample-local routing hint; not part of the JSON contract.
	defaultRoute  bool    // Carries the default route, tunnel or not; the IP line uses it, sort and totals use defaultTunnel.
	Name          string  `json:"name"`
	RxRateMBs     float64 `json:"rx_rate_mbs"`
	TxRateMBs     float64 `json:"tx_rate_mbs"`
	IP            string  `json:"ip"`
}

// NetworkHistory holds the global network usage history.
type NetworkHistory struct {
	RxHistory []float64 `json:"rx_history"`
	TxHistory []float64 `json:"tx_history"`
}

const NetworkHistorySize = 120 // Increased history size for wider graph

type ProxyStatus struct {
	Enabled bool   `json:"enabled"`
	Type    string `json:"type"` // HTTP, HTTPS, SOCKS, PAC, WPAD, TUN
	Host    string `json:"host"`
	// True when the only evidence is an active tunnel interface rather than a
	// configured proxy. A `utun` is equally iCloud Private Relay, a corporate
	// VPN, or a TUN-mode proxy client, and nothing at this layer can tell them
	// apart, so the reading must not be presented as "you have a proxy".
	IsTunnel bool `json:"-"`
}

type BatteryStatus struct {
	Percent    float64 `json:"percent"`
	Status     string  `json:"status"`
	TimeLeft   string  `json:"time_left"`
	Health     string  `json:"health"`
	CycleCount int     `json:"cycle_count"`
	Capacity   int     `json:"capacity"` // Maximum capacity percentage (e.g., 85 means 85% of original)

	internal bool
}

type ThermalStatus struct {
	CPUTemp      float64 `json:"cpu_temp"`
	GPUTemp      float64 `json:"gpu_temp"`
	BatteryTemp  float64 `json:"battery_temp"` // Battery temperature in Celsius when exposed by AppleSmartBattery
	FanSpeed     int     `json:"fan_speed"`
	FanCount     int     `json:"fan_count"`
	SystemPower  float64 `json:"system_power"`  // System power consumption in Watts
	AdapterPower float64 `json:"adapter_power"` // AC adapter max power in Watts
	BatteryPower float64 `json:"battery_power"` // Battery charge/discharge power in Watts (positive = discharging)

	probeDesktopPower bool // Battery absent and no direct system wattage in IORegistry.
}

type SensorReading struct {
	Label string  `json:"label"`
	Value float64 `json:"value"`
	Unit  string  `json:"unit"`
	Note  string  `json:"note"`
}

type BluetoothDevice struct {
	Name      string `json:"name"`
	Connected bool   `json:"connected"`
	Battery   string `json:"battery"`
}

type Collector struct {
	// Static cache.
	cachedHW  HardwareInfo
	lastHWAt  time.Time
	hasStatic bool

	// Slow cache (30s-1m).
	lastBTAt time.Time
	lastBT   []BluetoothDevice

	// Fast metrics (1s).
	prevNet             map[string]networkSample
	lastNetAt           time.Time
	rxHistoryBuf        *RingBuffer
	txHistoryBuf        *RingBuffer
	lastNetIPAt         time.Time
	cachedNetIPs        map[string]string
	defaultNetInterface string
	lastGPUAt           time.Time
	cachedGPU           []GPUStatus
	prevDiskIO          map[string]disk.IOCountersStat
	lastDiskAt          time.Time

	watchMu           sync.Mutex
	processWatch      ProcessWatchConfig
	processWatcher    *ProcessWatcher
	enrichment        snapshotEnrichment
	hasEnrichment     bool
	processEnrichment processEnrichment
	hasProcessData    bool
	readDesktopPower  func() float64
	readFans          func() (count, rpm int)
	readGPUUsage      func() float64
	skipTUIUnused     bool
	diskTotals        diskTotalCache
}

type collectedMetrics struct {
	cpuStats                CPUStatus
	memStats                MemoryStatus
	diskStats               []DiskStatus
	trashSize               uint64
	trashApprox             bool
	diskIO                  DiskIOStatus
	netStats                []NetworkStatus
	proxyStats              ProxyStatus
	batteryStats            []BatteryStatus
	thermalStats            ThermalStatus
	sensorStats             []SensorReading
	gpuStats                []GPUStatus
	btStats                 []BluetoothDevice
	allProcs                []ProcessInfo
	hasProcesses            bool
	processParentsAvailable bool
}

type snapshotEnrichment struct {
	// When adding MetricsSnapshot fields, update
	// TestMetricsSnapshotFieldsHaveCollectionClassifications.
	hardware       HardwareInfo
	cpuPCores      int
	cpuECores      int
	cpuPCoreLabel  string
	cpuECoreLabel  string
	memoryCached   uint64
	memoryPressure string
	disks          []DiskStatus
	hasDisks       bool
	gpu            []GPUStatus
	trashSize      uint64
	trashApprox    bool
	proxy          ProxyStatus
	batteries      []BatteryStatus
	thermal        ThermalStatus
	sensors        []SensorReading
	bluetooth      []BluetoothDevice
}

type processEnrichment struct {
	topProcesses          []ProcessInfo
	collectedAt           time.Time
	zombieCount           int
	zombieParents         []ZombieParent
	zombieParentsComplete bool
	processAlerts         []ProcessAlert
}

func NewCollector(options ProcessWatchOptions) *Collector {
	c := &Collector{
		prevNet:        make(map[string]networkSample),
		rxHistoryBuf:   NewRingBuffer(NetworkHistorySize),
		txHistoryBuf:   NewRingBuffer(NetworkHistorySize),
		cachedNetIPs:   make(map[string]string),
		processWatch:   options.SnapshotConfig(),
		processWatcher: NewProcessWatcher(options),

		readDesktopPower: readSMCDesktopPower,
		readFans:         readSMCFans,
		readGPUUsage:     readGPUUsage,
	}
	c.primeNetworkCounters(time.Now())
	// A one-shot run collects once, so its disk rates need a baseline here. A
	// probe that panics loses this sample only, as in a collection.
	_ = collectConcurrently(func() error { c.collectDiskIO(); return nil })
	return c
}

var collectHostInfoFunc = collectGopsutilHostInfo

// The countProcs argument lets a platform skip its process count; gopsutil
// always counts.
func collectGopsutilHostInfo(bool) *host.InfoStat {
	hostInfo, _ := host.Info()
	if hostInfo == nil {
		hostInfo = &host.InfoStat{}
	}
	return hostInfo
}

// collectHostInfo reads host metadata. The process count is the costly part
// on darwin and only JSON and NDJSON report it, so the TUI skips it.
func (c *Collector) collectHostInfo() *host.InfoStat {
	if info := collectHostInfoFunc(!c.skipTUIUnused); info != nil {
		return info
	}
	return &host.InfoStat{}
}

func collectConcurrently(tasks ...func() error) error {
	var (
		wg     sync.WaitGroup
		errMu  sync.Mutex
		merged error
	)

	for _, task := range tasks {
		wg.Go(func() {
			defer func() {
				if r := recover(); r != nil {
					errMu.Lock()
					panicErr := fmt.Errorf("collector panic: %v", r)
					if merged == nil {
						merged = panicErr
					} else {
						merged = fmt.Errorf("%v; %w", merged, panicErr)
					}
					errMu.Unlock()
				}
			}()
			if err := task(); err != nil {
				errMu.Lock()
				if merged == nil {
					merged = err
				} else {
					merged = fmt.Errorf("%v; %w", merged, err)
				}
				errMu.Unlock()
			}
		})
	}

	wg.Wait()
	return merged
}

func (c *Collector) CollectFast() (MetricsSnapshot, error) {
	return c.collectFast(false)
}

func (c *Collector) CollectProcesses() (MetricsSnapshot, error) {
	return c.collectFast(true)
}

func (c *Collector) collectFast(includeProcesses bool) (MetricsSnapshot, error) {
	now := time.Now()
	hostInfo := c.collectHostInfo()
	var collected collectedMetrics

	tasks := []func() error{
		func() (err error) { collected.cpuStats, err = collectCPUFast(); return },
		func() (err error) { collected.memStats, err = collectMemoryFast(); return },
		func() (err error) { collected.diskStats, err = collectDisksFast(); return },
		func() (err error) { collected.diskIO = c.collectDiskIO(); return nil },
		func() (err error) { collected.netStats = c.collectNetwork(time.Now()); return nil },
	}
	if includeProcesses {
		tasks = append(tasks, func() error { return collectProcessesInto(&collected, c.processNameNeeds()) })
	}

	mergeErr := collectConcurrently(tasks...)

	snapshot := c.snapshotFromMetrics(now, hostInfo, collected)
	c.applyEnrichment(&snapshot, collected.hasProcesses)
	if collected.hasProcesses {
		c.cacheProcessEnrichment(snapshot)
	}
	return snapshot, mergeErr
}

func (c *Collector) Collect() (MetricsSnapshot, error) {
	return c.collectFull()
}

var (
	collectCPUFunc    = collectCPU
	collectMemoryFunc = collectMemory
)

func (c *Collector) collectFull() (MetricsSnapshot, error) {
	now := time.Now()
	hostInfo := c.collectHostInfo()
	var collected collectedMetrics
	// Each task owns its enrichment fields. If it returns an error or panics,
	// keep that group's previous values; publish after all tasks finish.
	next := c.enrichment

	// Sample CPU first, before the concurrent collectors below spawn their
	// subprocesses (system_profiler, df, ps, ...). The usage window is only
	// 100ms, so measuring while our own collection burst runs inflates the
	// reading with Mole's own load (#1237).
	var cpuErr error
	collected.cpuStats, cpuErr = collectCPUFunc()
	if cpuErr == nil {
		next.cpuPCores = collected.cpuStats.PCoreCount
		next.cpuECores = collected.cpuStats.ECoreCount
		next.cpuPCoreLabel = collected.cpuStats.PCoreLabel
		next.cpuECoreLabel = collected.cpuStats.ECoreLabel
	}

	// Share one AppleSmartBattery ioreg read across the concurrent battery
	// and thermal collectors in this sweep, one SPDisplaysDataType read across
	// GPU and hardware (the critical-path profiler call), and batch the faster
	// hardware/power/bluetooth types into a single parallel subprocess so they
	// finish behind SPDisplaysDataType without spawning three extra processes.
	sb := &smartBatteryReader{}
	dp := &displaysProfilerReader{}
	needHW := !c.hasStatic || now.Sub(c.lastHWAt) > 10*time.Minute
	needBT := !c.skipTUIUnused && (now.Sub(c.lastBTAt) > 30*time.Second || len(c.lastBT) == 0)
	var fastTypes []string
	if runtime.GOOS == "darwin" {
		if needHW {
			fastTypes = append(fastTypes, "SPHardwareDataType")
		}
		if powerJSONCacheExpired(now) {
			fastTypes = append(fastTypes, "SPPowerDataType")
		}
		if needBT {
			fastTypes = append(fastTypes, "SPBluetoothDataType")
		}
	}
	var fastProfiler *displaysProfilerReader
	if len(fastTypes) > 0 {
		fastProfiler = &displaysProfilerReader{dataTypes: fastTypes}
	}

	// Launch independent collection tasks.
	tasks := []func() error{
		func() error { return cpuErr },
		func() (err error) {
			collected.memStats, err = collectMemoryFunc()
			if err == nil {
				next.memoryCached = collected.memStats.Cached
				next.memoryPressure = collected.memStats.Pressure
			}
			return
		},
		func() (err error) {
			collected.diskStats, err = collectDisksWith(&c.diskTotals)
			if err == nil {
				next.disks = slices.Clone(collected.diskStats)
				next.hasDisks = true
			}
			return
		},

		func() (err error) { collected.diskIO = c.collectDiskIO(); return nil },
		func() (err error) { collected.netStats = c.collectNetworkFull(); return nil },
		func() error {
			collected.proxyStats = collectProxy()
			next.proxy = collected.proxyStats
			return nil
		},
		func() error {
			batteries, err := collectBatteriesWithProfiler(sb, fastProfiler)
			if err != nil && !errors.Is(err, errNoBattery) {
				// One slow pmset must not turn a laptop into "No battery".
				if len(next.batteries) == 0 {
					return err
				}
				collected.batteryStats = slices.Clone(next.batteries)
				return nil
			}
			collected.batteryStats = batteries
			next.batteries = slices.Clone(batteries)
			return nil
		},
		func() error {
			collected.thermalStats = collectThermalWithProfiler(sb, fastProfiler)
			c.applyFans(&collected.thermalStats)
			next.thermal = collected.thermalStats
			return nil
		},
		// Sensors disabled - CPU temp already shown in CPU card
		// collect(func() (err error) { sensorStats, _ = collectSensors(); return nil })
		func() (err error) {
			collected.gpuStats, err = c.collectGPUWith(now, dp)
			if err == nil {
				next.gpu = slices.Clone(collected.gpuStats)
			}
			return
		},
		func() error { return collectProcessesInto(&collected, c.processNameNeeds()) },
	}
	if !c.skipTUIUnused {
		tasks = append(tasks,
			func() error {
				collected.trashSize, collected.trashApprox = collectTrashSize()
				next.trashSize, next.trashApprox = collected.trashSize, collected.trashApprox
				return nil
			},
			func() (err error) {
				// Bluetooth is slow; cache for 30s.
				if needBT {
					collected.btStats = c.collectBluetoothWith(now, fastProfiler)
					c.lastBT = collected.btStats
					c.lastBTAt = now
				} else {
					collected.btStats = c.lastBT
				}
				next.bluetooth = slices.Clone(collected.btStats)
				return nil
			},
		)
	}
	// Hardware info is expensive and rarely changes, so refresh it every 10
	// minutes. Its subprocesses join the burst instead of running after it.
	var hwStatic HardwareInfo
	hwDone := false
	if needHW {
		tasks = append(tasks, func() error {
			hwStatic = collectHardwareStaticWithProfilers(dp, fastProfiler, c.cachedHW)
			hwDone = true
			return nil
		})
	}
	mergeErr := collectConcurrently(tasks...)
	if hwDone {
		freshHW := finishHardware(hwStatic, collected.memStats.Total, collected.diskStats)
		memOK := collected.memStats.Total > 0
		_, diskOK := rootDisk(collected.diskStats)
		if runtime.GOOS != "darwin" {
			diskOK = true
		}
		if !memOK && c.hasStatic && c.cachedHW.TotalRAM != "" && c.cachedHW.TotalRAM != "0 B" {
			freshHW.TotalRAM = c.cachedHW.TotalRAM
		}
		if !diskOK && c.hasStatic && c.cachedHW.DiskSize != "" && c.cachedHW.DiskSize != "Unknown" {
			freshHW.DiskSize = c.cachedHW.DiskSize
		}
		c.cachedHW = freshHW
		if memOK && diskOK && !freshHW.readFailed {
			c.lastHWAt = now
		}
		c.hasStatic = true
	}

	snapshot := c.snapshotFromMetrics(now, hostInfo, collected)
	next.hardware = snapshot.Hardware
	c.enrichment = next
	c.hasEnrichment = true
	c.applyEnrichment(&snapshot, collected.hasProcesses)
	if collected.hasProcesses {
		c.cacheProcessEnrichment(snapshot)
	}
	return snapshot, mergeErr
}

func (c *Collector) processNameNeeds() processNameNeeds {
	return processNameNeeds{
		top:            topProcessLimit,
		topMemory:      true,
		watch:          c.processWatch.Enabled,
		watchThreshold: c.processWatch.CPUThreshold,
	}
}

func collectProcessesInto(collected *collectedMetrics, needs processNameNeeds) error {
	sample, err := collectProcessesFunc(needs)
	if err != nil {
		return err
	}
	collected.allProcs = sample.processes
	collected.hasProcesses = true
	collected.processParentsAvailable = sample.parentsAvailable
	return nil
}

func (c *Collector) snapshotFromMetrics(now time.Time, hostInfo *host.InfoStat, collected collectedMetrics) MetricsSnapshot {
	hwInfo := c.hardwareForSnapshot()

	score, scoreMsg := calculateHealthScore(
		collected.cpuStats,
		collected.memStats,
		collected.diskStats,
		collected.diskIO,
		collected.thermalStats,
		collected.batteryStats,
		hostInfo.Uptime,
	)
	var topProcs []ProcessInfo
	var topMemoryProc ProcessInfo
	var processCollectedAt *time.Time
	var processStale *bool
	var zombieCount *int
	var zombieParents []ZombieParent
	var zombieParentsComplete *bool
	if collected.hasProcesses {
		topProcs = topProcesses(collected.allProcs, topProcessLimit)
		topMemoryProc = topMemoryProcess(collected.allProcs)
		processTime := now
		stale := false
		processCollectedAt = &processTime
		processStale = &stale
		count, parents, complete := summarizeZombies(
			collected.allProcs,
			zombieParentLimit,
			collected.processParentsAvailable,
		)
		zombieCount = &count
		zombieParents = parents
		zombieParentsComplete = &complete
	}

	var processAlerts []ProcessAlert
	c.watchMu.Lock()
	if c.processWatcher != nil {
		if collected.hasProcesses {
			processAlerts = c.processWatcher.Update(now, collected.allProcs)
		} else {
			processAlerts = c.processWatcher.Snapshot()
		}
	}
	c.watchMu.Unlock()

	return MetricsSnapshot{
		CollectedAt:    now,
		Host:           hostInfo.Hostname,
		Platform:       fmt.Sprintf("%s %s", hostInfo.Platform, hostInfo.PlatformVersion),
		Uptime:         formatUptime(hostInfo.Uptime),
		UptimeSeconds:  hostInfo.Uptime,
		Procs:          hostInfo.Procs,
		Hardware:       hwInfo,
		HealthScore:    score,
		HealthScoreMsg: scoreMsg,
		CPU:            collected.cpuStats,
		GPU:            collected.gpuStats,
		Memory:         collected.memStats,
		Disks:          collected.diskStats,
		TrashSize:      collected.trashSize,
		TrashApprox:    collected.trashApprox,
		DiskIO:         collected.diskIO,
		Network:        collected.netStats,
		NetworkHistory: NetworkHistory{
			RxHistory: c.rxHistoryBuf.Slice(),
			TxHistory: c.txHistoryBuf.Slice(),
		},
		Proxy:                 collected.proxyStats,
		Batteries:             collected.batteryStats,
		Thermal:               collected.thermalStats,
		Sensors:               collected.sensorStats,
		Bluetooth:             collected.btStats,
		TopProcesses:          topProcs,
		topMemoryProcess:      topMemoryProc,
		ProcessCollectedAt:    processCollectedAt,
		ProcessStale:          processStale,
		ZombieCount:           zombieCount,
		ZombieParents:         zombieParents,
		ZombieParentsComplete: zombieParentsComplete,
		ProcessWatch:          c.processWatch,
		ProcessAlerts:         processAlerts,
	}
}

func (c *Collector) hardwareForSnapshot() HardwareInfo {
	if c.hasStatic {
		return c.cachedHW
	}
	return HardwareInfo{}
}

func (c *Collector) cacheProcessEnrichment(snapshot MetricsSnapshot) {
	if snapshot.ZombieCount == nil {
		return
	}
	collectedAt := snapshot.CollectedAt
	if snapshot.ProcessCollectedAt != nil {
		collectedAt = *snapshot.ProcessCollectedAt
	}
	if collectedAt.IsZero() {
		return
	}
	complete := false
	if snapshot.ZombieParentsComplete != nil {
		complete = *snapshot.ZombieParentsComplete
	}
	c.processEnrichment = processEnrichment{
		topProcesses:          slices.Clone(snapshot.TopProcesses),
		collectedAt:           collectedAt,
		zombieCount:           *snapshot.ZombieCount,
		zombieParents:         slices.Clone(snapshot.ZombieParents),
		zombieParentsComplete: complete,
		processAlerts:         slices.Clone(snapshot.ProcessAlerts),
	}
	c.hasProcessData = true
}

func (c *Collector) applyEnrichment(snapshot *MetricsSnapshot, preserveLiveProcesses bool) {
	if snapshot == nil {
		return
	}
	if c.hasEnrichment {
		c.enrichment.apply(snapshot)
		// Full, fast and process snapshots all pass here. Keep the registry
		// reading in the cache so a failed SMC sample falls back to telemetry.
		if snapshot.Thermal.probeDesktopPower && c.readDesktopPower != nil {
			if watts := c.readDesktopPower(); watts > 0 {
				snapshot.Thermal.SystemPower = watts
			}
		}
		// Reading either takes under a millisecond, so a watched snapshot does
		// not repeat one value until the next full refresh.
		if len(snapshot.GPU) > 0 && snapshot.GPU[0].Usage >= 0 && c.readGPUUsage != nil {
			if usage := c.readGPUUsage(); usage >= 0 {
				snapshot.GPU[0].Usage = usage
			}
		}
		c.applyFans(&snapshot.Thermal)
		snapshot.HealthScore, snapshot.HealthScoreMsg = calculateHealthScore(
			snapshot.CPU,
			snapshot.Memory,
			snapshot.Disks,
			snapshot.DiskIO,
			snapshot.Thermal,
			snapshot.Batteries,
			snapshot.UptimeSeconds,
		)
	}
	if !preserveLiveProcesses && c.hasProcessData {
		c.processEnrichment.apply(snapshot)
	}
}

// applyFans prefers the SMC over system_profiler, which reports no fan on Apple
// Silicon. With no SMC fan data the profiler's value stays.
func (c *Collector) applyFans(thermal *ThermalStatus) {
	if c.readFans == nil {
		return
	}
	if count, rpm := c.readFans(); count > 0 {
		thermal.FanCount, thermal.FanSpeed = count, rpm
	}
}

func (e snapshotEnrichment) apply(snapshot *MetricsSnapshot) {
	snapshot.Hardware = e.hardware
	snapshot.CPU.PCoreCount = e.cpuPCores
	snapshot.CPU.ECoreCount = e.cpuECores
	snapshot.CPU.PCoreLabel = e.cpuPCoreLabel
	snapshot.CPU.ECoreLabel = e.cpuECoreLabel
	snapshot.Memory.Cached = e.memoryCached
	snapshot.Memory.Pressure = e.memoryPressure
	// Disk capacity is slow-changing and the corrections (APFS purgeable,
	// diskutil, Finder) are expensive, so the fast path collects raw statfs
	// values and we overwrite them with the last full-refresh corrected
	// snapshot. DiskIO stays live. Skip when the cache is empty so the first
	// fast paint still shows raw disks instead of a blank card.
	if e.hasDisks && len(e.disks) > 0 {
		snapshot.Disks = slices.Clone(e.disks)
	}
	snapshot.GPU = slices.Clone(e.gpu)
	snapshot.TrashSize = e.trashSize
	snapshot.TrashApprox = e.trashApprox
	snapshot.Proxy = e.proxy
	snapshot.Batteries = slices.Clone(e.batteries)
	snapshot.Thermal = e.thermal
	snapshot.Sensors = slices.Clone(e.sensors)
	snapshot.Bluetooth = slices.Clone(e.bluetooth)
}

func (e processEnrichment) apply(snapshot *MetricsSnapshot) {
	snapshot.TopProcesses = slices.Clone(e.topProcesses)
	collectedAt := e.collectedAt
	stale := true
	snapshot.ProcessCollectedAt = &collectedAt
	snapshot.ProcessStale = &stale
	count := e.zombieCount
	complete := e.zombieParentsComplete
	snapshot.ZombieCount = &count
	snapshot.ZombieParents = slices.Clone(e.zombieParents)
	snapshot.ZombieParentsComplete = &complete
	snapshot.ProcessAlerts = slices.Clone(e.processAlerts)
}

var runCmd = func(ctx context.Context, name string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	if name == "ps" {
		cmd.Env = psLocaleEnv()
	} else {
		cmd.Env = cLocaleEnv()
	}
	output, err := cmd.Output()
	if err != nil {
		return "", err
	}
	return string(output), nil
}

// cLocaleEnv forces the C locale on metric subprocesses other than ps. ps and uptime
// localize their decimal separator, so under ru_RU.UTF-8 they emit "8,0" and
// every strconv.ParseFloat in the collectors fails (#1267). The shell commands
// in bin/ already export LC_ALL=C; status-go is exec'd directly and did not.
func cLocaleEnv() []string {
	return append(environWithoutLocale(), "LC_ALL=C")
}

// psLocaleEnv sets only LC_CTYPE, to UTF-8, so ps prints a process name such
// as "睡眠" as it is rather than vis-encoded ("M-gM^]M-!..."), as it does in
// the C locale. Every other category stays C because none is set, which keeps
// the decimal point that #1267 needs. ps falls back to vis-encoding whenever
// another category is set too, even LC_NUMERIC=C, so none is.
func psLocaleEnv() []string {
	return append(environWithoutLocale(), "LC_CTYPE=UTF-8")
}

func environWithoutLocale() []string {
	env := os.Environ()
	filtered := make([]string, 0, len(env)+1)
	for _, kv := range env {
		key, _, found := strings.Cut(kv, "=")
		if found && (key == "LC_ALL" || key == "LANG" || strings.HasPrefix(key, "LC_")) {
			continue
		}
		filtered = append(filtered, kv)
	}
	return filtered
}

var commandExists = func(name string) bool {
	if name == "" {
		return false
	}

	commandExistsCacheMu.Lock()
	if exists, ok := commandExistsCache[name]; ok {
		commandExistsCacheMu.Unlock()
		return exists
	}
	commandExistsCacheMu.Unlock()

	exists := lookPathExists(name)

	commandExistsCacheMu.Lock()
	commandExistsCache[name] = exists
	commandExistsCacheMu.Unlock()
	return exists
}

var (
	commandExistsCacheMu sync.Mutex
	commandExistsCache   = make(map[string]bool)
)

func lookPathExists(name string) (exists bool) {
	defer func() {
		if recover() != nil {
			exists = false
		}
	}()
	_, err := exec.LookPath(name)
	return err == nil
}
