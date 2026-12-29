package main

import (
	"context"
	"fmt"
	stdnet "net"
	"net/url"
	"os"
	"runtime"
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

var noiseInterfacePrefixes = [...]string{"lo", "awdl", "utun", "llw", "bridge", "gif", "stf", "xhc", "anpi", "ap"}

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

// Only full collection may spawn commands; fast frames reuse the latest route.
func (c *Collector) collectNetworkFull() []NetworkStatus {
	c.defaultNetInterface = defaultRouteInterface()
	// The CPU sample and route lookup both precede this counter read.
	// Using the frame start would charge their delay to the next poll.
	return c.collectNetwork(time.Now())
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
		// Some restricted environments can break netstat-backed collectors.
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

	totalRx, totalTx := networkTotals(result)

	// Update history using the global/aggregated stats
	c.rxHistoryBuf.Add(totalRx)
	c.txHistoryBuf.Add(totalTx)

	return result
}

// The IPv4 default route identifies the active tunnel without guessing from
// cumulative bytes on idle system tunnels. A failed probe keeps physical rates.
func defaultRouteInterface() string {
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	out, err := runCmd(ctx, "route", "-n", "get", "default")
	if err != nil {
		return ""
	}
	for line := range strings.Lines(out) {
		key, value, ok := strings.Cut(strings.TrimSpace(line), ":")
		if ok && key == "interface" {
			return strings.TrimSpace(value)
		}
	}
	return ""
}

func isTunnelInterface(name string) bool {
	for _, prefix := range []string{"utun", "tun", "ipsec", "ppp"} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

// Tunnel and carrier counters describe overlapping traffic. Keep both as
// interface rows, but use the routed tunnel for the card and history totals.
func networkTotals(stats []NetworkStatus) (rx, tx float64) {
	for _, n := range stats {
		if n.defaultTunnel {
			return n.RxRateMBs, n.TxRateMBs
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

	// macOS: check system proxy via scutil.
	if runtime.GOOS == "darwin" {
		ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
		defer cancel()
		out, err := runCmd(ctx, "scutil", "--proxy")
		if err == nil {
			if proxy := collectProxyFromScutilOutput(out); proxy.Enabled {
				return proxy
			}
		}

		if proxy := collectProxyFromTunInterfaces(); proxy.Enabled {
			return proxy
		}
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

func collectProxyFromScutilOutput(out string) ProxyStatus {
	if out == "" {
		return ProxyStatus{Enabled: false}
	}

	if scutilProxyEnabled(out, "SOCKSEnable") {
		host := joinHostPort(scutilProxyValue(out, "SOCKSProxy"), scutilProxyValue(out, "SOCKSPort"))
		if host == "" {
			host = "System Proxy"
		}
		return ProxyStatus{Enabled: true, Type: "SOCKS", Host: host}
	}

	if scutilProxyEnabled(out, "HTTPSEnable") {
		host := joinHostPort(scutilProxyValue(out, "HTTPSProxy"), scutilProxyValue(out, "HTTPSPort"))
		if host == "" {
			host = "System Proxy"
		}
		return ProxyStatus{Enabled: true, Type: "HTTPS", Host: host}
	}

	if scutilProxyEnabled(out, "HTTPEnable") {
		host := joinHostPort(scutilProxyValue(out, "HTTPProxy"), scutilProxyValue(out, "HTTPPort"))
		if host == "" {
			host = "System Proxy"
		}
		return ProxyStatus{Enabled: true, Type: "HTTP", Host: host}
	}

	if scutilProxyEnabled(out, "ProxyAutoConfigEnable") {
		pacURL := scutilProxyValue(out, "ProxyAutoConfigURLString")
		host := parseProxyHost(pacURL)
		if host == "" {
			host = "PAC"
		}
		return ProxyStatus{Enabled: true, Type: "PAC", Host: host}
	}

	if scutilProxyEnabled(out, "ProxyAutoDiscoveryEnable") {
		return ProxyStatus{Enabled: true, Type: "WPAD", Host: "Auto Discovery"}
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
		if strings.HasPrefix(lower, "utun") || strings.HasPrefix(lower, "tun") {
			// macOS system utuns send a few packets and never receive one.
			if s.BytesRecv > 0 {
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
	// no proxy is configured in the environment or in scutil, which is exactly
	// the case where an active `utun` is most likely iCloud Private Relay or a
	// VPN. Calling that "Proxy TUN" told users something false about a machine
	// that has no proxy at all.
	// Keep the existing JSON type value for automation consumers. IsTunnel is
	// the presentation hint that lets the terminal UI use an honest label.
	return ProxyStatus{Enabled: true, Type: "TUN", Host: host, IsTunnel: true}
}

func scutilProxyEnabled(out, key string) bool {
	return scutilProxyValue(out, key) == "1"
}

func scutilProxyValue(out, key string) string {
	prefix := key + " :"
	for line := range strings.Lines(out) {
		line = strings.TrimSpace(line)
		if after, ok := strings.CutPrefix(line, prefix); ok {
			return strings.TrimSpace(after)
		}
	}
	return ""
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
	return stdnet.JoinHostPort(strings.Trim(host, "[]"), port)
}
