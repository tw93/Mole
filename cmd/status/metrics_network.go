package main

import (
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/shirou/gopsutil/v4/net"
)

type networkSample struct {
	net.IOCountersStat
	at time.Time
}

var ioCountersFunc = net.IOCounters

const (
	minNetworkSampleInterval = 100 * time.Millisecond
	networkIPCacheTTL        = 10 * time.Second
	networkSampleTTL         = time.Minute
)

// noiseInterfacePrefixes are loopback and container or VM plumbing: Docker's
// bridge and per-container veth pairs, user-defined bridges (br-<id>), libvirt
// virbr and vnet taps. They carry traffic that the physical interface already
// counted, or none a person looks at.
var noiseInterfacePrefixes = [...]string{"lo", "docker", "veth", "br-", "virbr", "vnet", "cni", "flannel"}

func collectIOCountersSafely() (stats []net.IOCountersStat, err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("panic collecting network counters: %v", r)
		}
	}()
	return ioCountersFunc(true)
}

func (c *Collector) primeNetworkCounters(now time.Time) {
	stats, err := collectIOCountersSafely()
	if err != nil {
		return
	}
	c.lastNetAt = now
	for _, s := range stats {
		c.prevNet[s.Name] = networkSample{IOCountersStat: s, at: now}
	}
}

// Only full collection re-reads the route table; fast frames reuse the latest route.
func (c *Collector) collectNetworkFull(now time.Time) []NetworkStatus {
	c.defaultNetInterface = defaultRouteFunc()
	return c.collectNetwork(now)
}

func (c *Collector) collectNetwork(now time.Time) []NetworkStatus {
	if c.prevNet == nil {
		c.prevNet = make(map[string]networkSample)
	}
	if c.rxHistoryBuf == nil {
		c.rxHistoryBuf = NewRingBuffer(NetworkHistorySize)
	}
	if c.txHistoryBuf == nil {
		c.txHistoryBuf = NewRingBuffer(NetworkHistorySize)
	}

	stats, err := collectIOCountersSafely()
	if err != nil {
		// Restricted environments can hide /proc/net/dev.
		// Degrade gracefully to keep status output available.
		c.rxHistoryBuf.Add(0)
		c.txHistoryBuf.Add(0)
		return nil
	}

	// Map interface IPs.
	ifAddrs := c.getInterfaceIPsCached(now)
	defaultInterface := c.defaultNetInterface

	if c.lastNetAt.IsZero() {
		c.lastNetAt = now
		for _, s := range stats {
			c.prevNet[s.Name] = networkSample{IOCountersStat: s, at: now}
		}
	}

	var result []NetworkStatus
	for _, cur := range stats {
		if (isNoiseInterface(cur.Name) || isTunnelInterface(cur.Name)) && cur.Name != defaultInterface {
			continue
		}
		prev, ok := c.prevNet[cur.Name]
		// The TTL bounds gaps for missing interfaces. Consecutive polls can
		// be more than a minute apart with --watch --interval 1m or longer.
		if !ok || (!prev.at.Equal(c.lastNetAt) && now.Sub(prev.at) > networkSampleTTL) {
			continue
		}
		elapsed := max(now.Sub(prev.at), minNetworkSampleInterval).Seconds()
		rx := float64(counterDelta(cur.BytesRecv, prev.BytesRecv)) / 1024.0 / 1024.0 / elapsed
		tx := float64(counterDelta(cur.BytesSent, prev.BytesSent)) / 1024.0 / 1024.0 / elapsed
		result = append(result, NetworkStatus{
			Name:          cur.Name,
			RxRateMBs:     rx,
			TxRateMBs:     tx,
			IP:            ifAddrs[cur.Name],
			defaultTunnel: cur.Name == defaultInterface && isTunnelInterface(cur.Name),
			defaultRoute:  cur.Name == defaultInterface,
		})
	}

	// A successful poll may omit one interface. Keep its counter and time
	// together across short gaps, without retaining departed interfaces forever.
	c.lastNetAt = now
	for name, previous := range c.prevNet {
		if now.Sub(previous.at) > networkSampleTTL {
			delete(c.prevNet, name)
		}
	}
	for _, s := range stats {
		c.prevNet[s.Name] = networkSample{IOCountersStat: s, at: now}
	}

	collected := slices.Clone(result)
	sort.Slice(result, func(i, j int) bool {
		// Keep the routed tunnel visible even when its physical carrier is busier.
		if result[i].defaultTunnel != result[j].defaultTunnel {
			return result[i].defaultTunnel
		}
		return result[i].RxRateMBs+result[i].TxRateMBs > result[j].RxRateMBs+result[j].TxRateMBs
	})
	if len(result) > 3 {
		// Idle interfaces tie at zero and the kernel lists Thunderbolt ports
		// before Wi-Fi en0, so an idle routed interface could fall off the cap.
		for i := 3; i < len(result); i++ {
			if result[i].Name == defaultInterface {
				result[2] = result[i]
				break
			}
		}
		result = result[:3]
	}
	markStackedInterfaces(result, collected)

	totalRx, totalTx := networkTotals(result)

	// Update history using the global/aggregated stats
	c.rxHistoryBuf.Add(totalRx)
	c.txHistoryBuf.Add(totalTx)

	return result
}

// defaultRouteFunc is replaceable so tests can script the routing table.
var defaultRouteFunc = defaultRouteInterface

// The IPv4 default route identifies the active tunnel without guessing from
// cumulative bytes on idle system tunnels. A failed read keeps physical rates.
func defaultRouteInterface() string {
	data, err := os.ReadFile("/proc/net/route")
	if err != nil {
		return ""
	}
	return parseDefaultRouteInterface(string(data))
}

// parseDefaultRouteInterface picks the up interface with destination 0.0.0.0
// and mask 0.0.0.0 that has the lowest metric. Columns:
// Iface Destination Gateway Flags RefCnt Use Metric Mask ...
func parseDefaultRouteInterface(raw string) string {
	best, bestMetric := "", -1
	for line := range strings.Lines(raw) {
		f := strings.Fields(line)
		if len(f) < 8 || f[1] != "00000000" || f[7] != "00000000" {
			continue
		}
		flags, err := strconv.ParseUint(f[3], 16, 32)
		if err != nil || flags&0x1 == 0 { // RTF_UP
			continue
		}
		metric, err := strconv.Atoi(f[6])
		if err != nil {
			continue
		}
		if bestMetric < 0 || metric < bestMetric {
			best, bestMetric = f[0], metric
		}
	}
	return best
}

func isTunnelInterface(name string) bool {
	for _, prefix := range []string{"tun", "wg", "tailscale", "ppp", "ipsec"} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

// markStackedInterfaces stops the totals counting traffic twice when a bond,
// bridge or VLAN and the interface under it both have a row. sysfs names each
// lower interface in a lower_<name> link. The lower rows count, unless the row
// limit cut one of them: then the upper interface counts instead, and every
// row anywhere below it is skipped.
func markStackedInterfaces(shown, collected []NetworkStatus) {
	isLower := func(upper, lower string) bool {
		return pathExists(filepath.Join(sysRoot, "sys/class/net", upper, "lower_"+lower))
	}
	for i := range shown {
		name := shown[i].Name
		hasLower, cut := false, false
		for _, n := range collected {
			if !isLower(name, n.Name) {
				continue
			}
			hasLower = true
			if !slices.ContainsFunc(shown, func(s NetworkStatus) bool { return s.Name == n.Name }) {
				cut = true
			}
		}
		if !cut {
			shown[i].stacked = shown[i].stacked || hasLower
			continue
		}
		// Walk down through hidden rows too. Each name is queued once, so a
		// loop in the links still ends.
		seen := map[string]bool{name: true}
		for queue := []string{name}; len(queue) > 0; queue = queue[1:] {
			for _, n := range collected {
				if !seen[n.Name] && isLower(queue[0], n.Name) {
					seen[n.Name] = true
					queue = append(queue, n.Name)
				}
			}
		}
		for row := range shown {
			if row != i && seen[shown[row].Name] {
				shown[row].stacked = true
			}
		}
	}
}

// Tunnel and carrier counters describe overlapping traffic. Keep both as
// interface rows, but use the routed tunnel for the card and history totals.
// Rows marked stacked stay out of the sum.
func networkTotals(stats []NetworkStatus) (rx, tx float64) {
	for _, n := range stats {
		if n.defaultTunnel {
			return n.RxRateMBs, n.TxRateMBs
		}
		if n.stacked {
			continue
		}
		rx += n.RxRateMBs
		tx += n.TxRateMBs
	}
	return rx, tx
}

func (c *Collector) getInterfaceIPsCached(now time.Time) map[string]string {
	if c.cachedNetIPs != nil && now.Sub(c.lastNetIPAt) < networkIPCacheTTL {
		return c.cachedNetIPs
	}
	c.cachedNetIPs = getInterfaceIPs()
	c.lastNetIPAt = now
	return c.cachedNetIPs
}

func getInterfaceIPs() map[string]string {
	result := make(map[string]string)
	ifaces, err := net.Interfaces()
	if err != nil {
		return result
	}
	for _, iface := range ifaces {
		for _, addr := range iface.Addrs {
			// IPv4 only.
			if strings.Contains(addr.Addr, ".") && !strings.HasPrefix(addr.Addr, "127.") {
				ip, _, _ := strings.Cut(addr.Addr, "/")
				result[iface.Name] = ip
				break
			}
		}
	}
	return result
}

func isNoiseInterface(name string) bool {
	lower := strings.ToLower(name)
	for _, prefix := range noiseInterfacePrefixes {
		if strings.HasPrefix(lower, prefix) {
			return true
		}
	}
	return false
}

func collectProxy() ProxyStatus {
	if proxy := collectProxyFromEnv(os.Getenv); proxy.Enabled {
		return proxy
	}

	if proxy := collectProxyFromTunInterfaces(); proxy.Enabled {
		return proxy
	}

	return ProxyStatus{Enabled: false}
}

func collectProxyFromEnv(getenv func(string) string) ProxyStatus {
	// Include ALL_PROXY for users running proxy tools that only export a single variable.
	envKeys := []string{
		"https_proxy", "HTTPS_PROXY",
		"http_proxy", "HTTP_PROXY",
		"all_proxy", "ALL_PROXY",
	}
	for _, key := range envKeys {
		val := strings.TrimSpace(getenv(key))
		if val == "" {
			continue
		}

		proxyType := "HTTP"
		lower := strings.ToLower(val)
		if strings.HasPrefix(lower, "socks") {
			proxyType = "SOCKS"
		}

		host := parseProxyHost(val)
		if host == "" {
			if strings.Contains(val, "@") {
				host = "Proxy"
			} else {
				host = val
			}
		}
		return ProxyStatus{Enabled: true, Type: proxyType, Host: host}
	}

	return ProxyStatus{Enabled: false}
}

func collectProxyFromTunInterfaces() ProxyStatus {
	stats, err := collectIOCountersSafely()
	if err != nil {
		return ProxyStatus{Enabled: false}
	}

	var activeTun []string
	for _, s := range stats {
		lower := strings.ToLower(s.Name)
		if strings.HasPrefix(lower, "tun") {
			if s.BytesRecv+s.BytesSent > 0 {
				activeTun = append(activeTun, s.Name)
			}
		}
	}
	if len(activeTun) == 0 {
		return ProxyStatus{Enabled: false}
	}
	sort.Strings(activeTun)
	host := activeTun[0]
	if len(activeTun) > 1 {
		host = activeTun[0] + "+"
	}
	// Reported as a tunnel, never as a proxy. This branch is only reached when
	// no proxy is configured in the environment, which is exactly the case
	// where an active `tun` is most likely a VPN. Calling that "Proxy TUN"
	// told users something false about a machine that has no proxy at all.
	// Keep the existing JSON type value for automation consumers. IsTunnel is
	// the presentation hint that lets the terminal UI use an honest label.
	return ProxyStatus{Enabled: true, Type: "TUN", Host: host, IsTunnel: true}
}

func parseProxyHost(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}

	// An unescaped /, ? or # in the password ends the authority early, so the
	// text before it is userinfo that would read as the host. Name no host then.
	rest := raw
	if _, after, ok := strings.Cut(rest, "://"); ok {
		rest = after
	}
	if idx := strings.IndexAny(rest, "/?#"); idx != -1 && strings.Contains(rest[idx:], "@") {
		return ""
	}

	target := raw
	if !strings.Contains(target, "://") {
		target = "http://" + target
	}
	parsed, err := url.Parse(target)
	if err == nil && parsed.Host != "" {
		return strings.TrimPrefix(parsed.Host, "@")
	}

	// Fall back without userinfo when unescaped password characters (such as %,
	// @, or [) prevent url.Parse from parsing the authority.
	authority := raw
	if idx := strings.Index(authority, "://"); idx != -1 {
		authority = authority[idx+3:]
	}
	if idx := strings.IndexAny(authority, "/?#"); idx != -1 {
		authority = authority[:idx]
	}
	if at := strings.LastIndex(authority, "@"); at != -1 {
		authority = authority[at+1:]
	}
	return strings.TrimSpace(authority)
}

func joinHostPort(host, port string) string {
	host = strings.TrimSpace(host)
	port = strings.TrimSpace(port)
	if host == "" {
		return ""
	}
	if port == "" {
		return host
	}
	if _, err := strconv.Atoi(port); err != nil {
		return host
	}
	return host + ":" + port
}
