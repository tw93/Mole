//go:build darwin

package main

import (
	"bytes"
	"encoding/binary"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/shirou/gopsutil/v4/disk"
	"github.com/shirou/gopsutil/v4/host"
	"github.com/shirou/gopsutil/v4/net"
	"golang.org/x/sys/unix"
)

func init() {
	collectHostInfoFunc = collectDarwinHostInfo
	ioCountersFunc = readDarwinNetIOCounters
	diskPartitionsFunc = readDarwinDiskPartitions
	readMemoryPressureLevelFunc = readDarwinMemoryPressureLevel
	readCoreTopologyFunc = readDarwinCoreTopology
	readCoreTierNamesFunc = readDarwinCoreTierNames
	readOSProductVersionFunc = readDarwinOSProductVersion
	trashCloneIdentityFunc = readDarwinTrashCloneIdentity
}

func readDarwinMemoryPressureLevel() (string, error) {
	level, err := unix.SysctlUint32("kern.memorystatus_vm_pressure_level")
	if err != nil {
		return "", err
	}
	return strconv.FormatUint(uint64(level), 10), nil
}

func readDarwinCoreTopology() (pCores, eCores int) {
	p, errP := unix.SysctlUint32("hw.perflevel0.logicalcpu")
	e, errE := unix.SysctlUint32("hw.perflevel1.logicalcpu")
	if errP != nil || errE != nil || p == 0 || e == 0 {
		return 0, 0
	}
	return int(p), int(e)
}

func readDarwinCoreTierNames() (top, lower string) {
	top, errTop := unix.Sysctl("hw.perflevel0.name")
	lower, errLower := unix.Sysctl("hw.perflevel1.name")
	if errTop != nil || errLower != nil {
		return "", ""
	}
	return top, lower
}

func readDarwinOSProductVersion() (string, error) {
	v, err := unix.Sysctl("kern.osproductversion")
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(v), nil
}

type darwinStaticHostMeta struct {
	hostname        string
	platform        string
	platformVersion string
}

var getDarwinStaticHostMeta = sync.OnceValue(func() darwinStaticHostMeta {
	hostname, _ := os.Hostname()
	platform := "darwin"
	if p, err := unix.Sysctl("kern.ostype"); err == nil && p != "" {
		platform = strings.ToLower(strings.TrimSpace(p))
	}
	platformVersion, _ := unix.Sysctl("kern.osproductversion")
	platformVersion = strings.ToLower(strings.TrimSpace(platformVersion))
	return darwinStaticHostMeta{
		hostname:        hostname,
		platform:        platform,
		platformVersion: platformVersion,
	}
})

func collectDarwinHostInfo(countProcs bool) *host.InfoStat {
	meta := getDarwinStaticHostMeta()
	if meta.platformVersion == "" {
		return collectGopsutilHostInfo(countProcs)
	}

	var uptime uint64
	if tv, err := unix.SysctlTimeval("kern.boottime"); err == nil && tv.Sec > 0 {
		boot := time.Unix(tv.Sec, int64(tv.Usec)*1000)
		if d := time.Since(boot); d > 0 {
			uptime = uint64(d.Seconds())
		}
	}

	// Counting copies the kernel's whole process table, about 600 KB on a
	// Mac running 900 processes, so it runs only when the count is reported.
	var procs uint64
	if countProcs {
		procs = countDarwinProcs()
	}

	return &host.InfoStat{
		Hostname:        meta.hostname,
		Uptime:          uptime,
		Procs:           procs,
		Platform:        meta.platform,
		PlatformVersion: meta.platformVersion,
	}
}

var (
	darwinProcsMu  sync.Mutex
	darwinProcsBuf []byte
)

func countDarwinProcs() uint64 {
	mib := [4]int32{1 /* CTL_KERN */, 14 /* KERN_PROC */, 0 /* KERN_PROC_ALL */, 0}
	kinfoSize := unsafe.Sizeof(unix.KinfoProc{})

	darwinProcsMu.Lock()
	defer darwinProcsMu.Unlock()

	for range 4 {
		if len(darwinProcsBuf) == 0 {
			var needed uintptr
			// #nosec G103 -- sysctl(KERN_PROC_ALL) requires raw pointer arguments
			_, _, errno := unix.Syscall6(
				unix.SYS___SYSCTL,
				uintptr(unsafe.Pointer(&mib[0])),
				uintptr(len(mib)),
				0,
				uintptr(unsafe.Pointer(&needed)),
				0,
				0,
			)
			if errno != 0 || needed == 0 {
				break
			}
			// Grow with slack so steady-state ticks reuse without reallocating.
			darwinProcsBuf = make([]byte, needed+kinfoSize*32)
		}

		needed := uintptr(len(darwinProcsBuf))
		// #nosec G103 -- sysctl(KERN_PROC_ALL) writes into the caller-owned byte buffer
		_, _, errno := unix.Syscall6(
			unix.SYS___SYSCTL,
			uintptr(unsafe.Pointer(&mib[0])),
			uintptr(len(mib)),
			uintptr(unsafe.Pointer(&darwinProcsBuf[0])),
			uintptr(unsafe.Pointer(&needed)),
			0,
			0,
		)
		if errno == 0 {
			return uint64(needed / kinfoSize)
		}
		if errno == unix.ENOMEM {
			darwinProcsBuf = nil
			continue
		}
		break
	}

	procs, err := unix.SysctlKinfoProcSlice("kern.proc.all")
	if err != nil {
		return 0
	}
	return uint64(len(procs))
}

// XNU <net/route.h> & <net/if.h> binary layout for NET_RT_IFLIST2 / RTM_IFINFO2.
const (
	darwinRTMIfInfo2      = 0x12
	darwinRTAIfp          = 0x10
	darwinIfMsghdr2Size   = 160
	darwinIfiIpacketsOff  = 56
	darwinIfiIerrorsOff   = 64
	darwinIfiOpacketsOff  = 72
	darwinIfiOerrorsOff   = 80
	darwinIfiIqdropsOff   = 128
	darwinSockaddrDLMin   = 8
	darwinSockaddrFamOff  = 1
	darwinSockaddrNlenOff = 5
	darwinSockaddrDataOff = 8
	darwinIfmIndexOff     = 12
)

// XNU <net/if_mib.h> struct ifmibdata layout and MIB names.
const (
	darwinNetLinkGeneric = 0
	darwinIFMIBIfData    = 2
	darwinIFDataGeneral  = 1
	darwinIfmibdataSize  = 180
	darwinIfmdNameSize   = 16
	darwinIfmdIbytesOff  = 116
	darwinIfmdObytesOff  = 124
)

func readDarwinNetIOCounters(pernic bool) ([]net.IOCountersStat, error) {
	mib := [6]int32{
		unix.CTL_NET,
		unix.AF_ROUTE,
		0,
		0,
		unix.NET_RT_IFLIST2,
		0,
	}

	var buf []byte
	for range 3 {
		var needed uintptr
		_, _, errno := unix.Syscall6(
			unix.SYS___SYSCTL,
			uintptr(unsafe.Pointer(&mib[0])), //nolint:gosec // __sysctl MIB array stays live on stack across syscall
			uintptr(len(mib)),
			0,
			uintptr(unsafe.Pointer(&needed)), //nolint:gosec // __sysctl output length stays live on stack across syscall
			0,
			0,
		)
		if errno != 0 {
			return net.IOCounters(pernic)
		}
		if needed == 0 {
			return net.IOCounters(pernic)
		}
		buf = make([]byte, needed+needed/8+64)
		actual := uintptr(len(buf))
		_, _, errno = unix.Syscall6(
			unix.SYS___SYSCTL,
			uintptr(unsafe.Pointer(&mib[0])), //nolint:gosec // __sysctl MIB array stays live on stack across syscall
			uintptr(len(mib)),
			uintptr(unsafe.Pointer(&buf[0])), //nolint:gosec // destination slice backing array stays live across syscall
			uintptr(unsafe.Pointer(&actual)), //nolint:gosec // __sysctl output length stays live on stack across syscall
			0,
			0,
		)
		if errno == 0 {
			buf = buf[:actual]
			break
		}
		if errno != unix.ENOMEM {
			return net.IOCounters(pernic)
		}
		buf = nil
	}
	if len(buf) == 0 {
		return net.IOCounters(pernic)
	}

	stats := make([]net.IOCountersStat, 0, 16)
	for off := 0; off+4 <= len(buf); {
		msglen := int(binary.LittleEndian.Uint16(buf[off : off+2]))
		if msglen <= 0 || off+msglen > len(buf) {
			break
		}
		if buf[off+3] == darwinRTMIfInfo2 && msglen >= darwinIfMsghdr2Size {
			addrs := binary.LittleEndian.Uint32(buf[off+4 : off+8])
			if addrs&darwinRTAIfp != 0 {
				sa := off + darwinIfMsghdr2Size
				if sa+darwinSockaddrDLMin <= off+msglen && buf[sa+darwinSockaddrFamOff] == unix.AF_LINK {
					nlen := int(buf[sa+darwinSockaddrNlenOff])
					if nlen > 0 && sa+darwinSockaddrDataOff+nlen <= off+msglen {
						name := string(buf[sa+darwinSockaddrDataOff : sa+darwinSockaddrDataOff+nlen])
						stat := net.IOCountersStat{
							Name:        name,
							PacketsSent: binary.LittleEndian.Uint64(buf[off+darwinIfiOpacketsOff : off+darwinIfiOpacketsOff+8]),
							PacketsRecv: binary.LittleEndian.Uint64(buf[off+darwinIfiIpacketsOff : off+darwinIfiIpacketsOff+8]),
							Errin:       binary.LittleEndian.Uint64(buf[off+darwinIfiIerrorsOff : off+darwinIfiIerrorsOff+8]),
							Errout:      binary.LittleEndian.Uint64(buf[off+darwinIfiOerrorsOff : off+darwinIfiOerrorsOff+8]),
							Dropin:      binary.LittleEndian.Uint64(buf[off+darwinIfiIqdropsOff : off+darwinIfiIqdropsOff+8]),
						}
						index := binary.LittleEndian.Uint16(buf[off+darwinIfmIndexOff : off+darwinIfmIndexOff+2])
						// A cut value after a full one reads as 0, and the next full
						// one as a spike, so an entry without full counters is left out.
						if fullByteCountersFunc(&stat, index) {
							stats = append(stats, stat)
						}
					}
				}
			}
		}
		off += msglen
	}
	if len(stats) == 0 {
		return net.IOCounters(pernic)
	}
	if !pernic {
		var total net.IOCountersStat
		total.Name = "all"
		for _, s := range stats {
			total.BytesSent += s.BytesSent
			total.BytesRecv += s.BytesRecv
			total.PacketsSent += s.PacketsSent
			total.PacketsRecv += s.PacketsRecv
			total.Errin += s.Errin
			total.Errout += s.Errout
			total.Dropin += s.Dropin
		}
		return []net.IOCountersStat{total}, nil
	}
	return stats, nil
}

var fullByteCountersFunc = readDarwinFullByteCounters

// For programs not shipped with macOS, NET_RT_IFLIST2 cuts the byte counters
// to 32 bits and rounds them down to 1 KiB, so a busy interface looks reset
// every 4 GiB. The interface MIB row is not cut. A failed read leaves s alone
// and returns false.
func readDarwinFullByteCounters(s *net.IOCountersStat, index uint16) bool {
	mib := [6]int32{
		unix.CTL_NET,
		unix.AF_LINK,
		darwinNetLinkGeneric,
		darwinIFMIBIfData,
		int32(index),
		darwinIFDataGeneral,
	}
	var row [darwinIfmibdataSize]byte
	size := uintptr(len(row))
	_, _, errno := unix.Syscall6(
		unix.SYS___SYSCTL,
		uintptr(unsafe.Pointer(&mib[0])), //nolint:gosec // __sysctl MIB array stays live on stack across syscall
		uintptr(len(mib)),
		uintptr(unsafe.Pointer(&row[0])), //nolint:gosec // fixed destination array stays live across syscall
		uintptr(unsafe.Pointer(&size)),   //nolint:gosec // __sysctl output length stays live on stack across syscall
		0,
		0,
	)
	return errno == 0 && parseDarwinIfmibRow(s, row[:], size)
}

// parseDarwinIfmibRow copies the byte counters into s from row, a struct
// ifmibdata of which the kernel filled size bytes.
func parseDarwinIfmibRow(s *net.IOCountersStat, row []byte, size uintptr) bool {
	// The name check covers an index reused since the interface list was read.
	if size < darwinIfmdObytesOff+8 || cBytesToString(row[:darwinIfmdNameSize]) != s.Name {
		return false
	}
	s.BytesRecv = binary.LittleEndian.Uint64(row[darwinIfmdIbytesOff : darwinIfmdIbytesOff+8])
	s.BytesSent = binary.LittleEndian.Uint64(row[darwinIfmdObytesOff : darwinIfmdObytesOff+8])
	return true
}

func cBytesToString(b []byte) string {
	if idx := bytes.IndexByte(b, 0); idx >= 0 {
		b = b[:idx]
	}
	return string(b)
}

func readDarwinDiskPartitions(_ bool) ([]disk.PartitionStat, error) {
	count, err := unix.Getfsstat(nil, unix.MNT_NOWAIT)
	if err != nil {
		return nil, err
	}
	if count <= 0 {
		return nil, nil
	}
	fs := make([]unix.Statfs_t, count)
	count, err = unix.Getfsstat(fs, unix.MNT_NOWAIT)
	if err != nil {
		return nil, err
	}
	fs = fs[:count]
	ret := make([]disk.PartitionStat, 0, len(fs))
	for i := range fs {
		st := &fs[i]
		opts := []string{"rw"}
		if st.Flags&unix.MNT_RDONLY != 0 {
			opts[0] = "ro"
		}
		if st.Flags&unix.MNT_DONTBROWSE != 0 {
			opts = append(opts, "nobrowse")
		}
		ret = append(ret, disk.PartitionStat{
			Device:     cBytesToString(st.Mntfromname[:]),
			Mountpoint: cBytesToString(st.Mntonname[:]),
			Fstype:     cBytesToString(st.Fstypename[:]),
			Opts:       opts,
		})
	}
	return ret, nil
}

const (
	trashAttrCmnextCloneID  uint32 = 0x00000100
	trashAttrCmnextExtFlags uint32 = 0x00000200
	trashEFSharesAllBlocks  uint64 = 0x00000040
)

type trashAttrList struct {
	bitmapCount uint16
	reserved    uint16
	commonAttr  uint32
	volAttr     uint32
	dirAttr     uint32
	fileAttr    uint32
	forkAttr    uint32
}

// readDarwinTrashCloneIdentity reports an APFS file's clone id and whether it
// still shares every block with another file, matching cmd/analyze/clone_darwin.go.
func readDarwinTrashCloneIdentity(path string) (cloneID uint64, sharesAll bool, ok bool) {
	p, err := unix.BytePtrFromString(path)
	if err != nil {
		return 0, false, false
	}
	list := trashAttrList{
		bitmapCount: unix.ATTR_BIT_MAP_COUNT,
		forkAttr:    trashAttrCmnextCloneID | trashAttrCmnextExtFlags,
	}
	var buf [20]byte
	_, _, errno := unix.Syscall6(unix.SYS_GETATTRLIST, //nolint:gosec,staticcheck // x/sys has no getattrlist wrapper; KeepAlive pins buffers below
		uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(&list)), //nolint:gosec // see above
		uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), //nolint:gosec // see above
		uintptr(unix.FSOPT_NOFOLLOW|unix.FSOPT_ATTR_CMN_EXTENDED), 0)
	runtime.KeepAlive(p)
	runtime.KeepAlive(&list)
	if errno != 0 || binary.LittleEndian.Uint32(buf[0:4]) < uint32(len(buf)) {
		return 0, false, false
	}
	return binary.LittleEndian.Uint64(buf[4:12]), binary.LittleEndian.Uint64(buf[12:20])&trashEFSharesAllBlocks != 0, true
}
