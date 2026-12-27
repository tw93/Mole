package main

import (
	"encoding/binary"
	"fmt"
	"math"
	"sync"
	"unsafe"

	"github.com/ebitengine/purego"
)

// AppleSMC's external method 2 takes an 80-byte SMCParamStruct. Only the
// key info, command, result and payload are needed for read-only queries.
type smcKeyData struct {
	key      uint32
	_        [24]byte // version and power limits
	dataSize uint32
	dataType uint32
	_        [4]byte // attributes and alignment
	result   uint8
	_        uint8 // status
	command  uint8
	_        uint8
	_        uint32
	data     [32]byte
}

type smcPowerAPI struct {
	matching func(string) uintptr
	service  func(uint32, uintptr) uint32
	release  func(uint32) int32
	taskSelf func() uint32
	open     func(uint32, uint32, uint32, *uint32) int32
	close    func(uint32) int32
	call     func(uint32, uint32, *smcKeyData, uintptr, *smcKeyData, *uintptr) int32
}

// bindFramework points each function at its symbol in a system framework, and
// reports whether all of them exist. The release build has CGO_ENABLED=0.
func bindFramework(path string, funcs map[string]any) bool {
	lib, err := purego.Dlopen(path, purego.RTLD_LAZY|purego.RTLD_LOCAL)
	if err != nil {
		return false
	}
	for name, fn := range funcs {
		addr, err := purego.Dlsym(lib, name)
		if err != nil {
			_ = purego.Dlclose(lib)
			return false
		}
		purego.RegisterFunc(fn, addr)
	}
	return true
}

var loadSMCPowerAPI = sync.OnceValue(func() *smcPowerAPI {
	api := new(smcPowerAPI)
	if !bindFramework("/System/Library/Frameworks/IOKit.framework/IOKit", map[string]any{
		"IOServiceMatching":           &api.matching,
		"IOServiceGetMatchingService": &api.service,
		"IOObjectRelease":             &api.release,
		"mach_task_self":              &api.taskSelf,
		"IOServiceOpen":               &api.open,
		"IOServiceClose":              &api.close,
		"IOConnectCallStructMethod":   &api.call,
	}) {
		return nil
	}
	return api
})

// withSMC runs fn over one short-lived connection, or not at all when the SMC
// is unavailable.
func withSMC(fn func(api *smcPowerAPI, conn uint32)) {
	api := loadSMCPowerAPI()
	if api == nil {
		return
	}
	matching := api.matching("AppleSMC")
	if matching == 0 {
		return
	}
	service := api.service(0, matching)
	if service == 0 {
		return
	}
	defer api.release(service)
	var conn uint32
	if api.open(service, api.taskSelf(), 0, &conn) != 0 {
		return
	}
	defer api.close(conn)

	fn(api, conn)
}

func readSMCDesktopPower() (watts float64) {
	withSMC(func(api *smcPowerAPI, conn uint32) {
		watts = desktopSMCWatts(func(key string) float64 {
			value, _ := api.readFloat(conn, key)
			return value
		})
	})
	return watts
}

func readSMCFans() (count, rpm int) {
	withSMC(func(api *smcPowerAPI, conn uint32) { count, rpm = api.readFans(conn) })
	return count, rpm
}

func desktopSMCWatts(read func(string) float64) float64 {
	if watts := read("PSTR"); watts > 0 && watts < 1000 {
		return watts
	}
	volts := read("VD0R")
	amps := read("ID0R")
	if watts := volts * amps; volts > 0 && amps > 0 && watts < 1000 {
		return watts
	}
	return 0
}

// readFans returns how many fans the Mac has and the speed of the fastest one.
// Apple Silicon laptops stop their fans when cool, so 0 RPM is a real reading,
// but only when every fan was read: otherwise there is no fan data to report.
func (api *smcPowerAPI) readFans(conn uint32) (count, rpm int) {
	const (
		maxFans = 10 // F0Ac to F9Ac: SMC keys are four characters.
		maxRPM  = 30000
	)
	data, ok := api.read(conn, "FNum", smcUint8, 1)
	count = int(data[0])
	if !ok || count > maxFans {
		return 0, 0
	}
	allRead := true
	for i := range count {
		speed, ok := api.readFloat(conn, fmt.Sprintf("F%dAc", i))
		if !ok || !(speed >= 0 && speed <= maxRPM) {
			allRead = false
			continue
		}
		rpm = max(rpm, int(math.Round(speed)))
	}
	if rpm == 0 && !allRead {
		return 0, 0
	}
	return count, rpm
}

func (api *smcPowerAPI) readFloat(conn uint32, key string) (float64, bool) {
	data, ok := api.read(conn, key, smcFloat, 4)
	return float64(math.Float32frombits(binary.LittleEndian.Uint32(data[:4]))), ok
}

const (
	smcFloat = 0x666c7420 // "flt "
	smcUint8 = 0x75693820 // "ui8 "
)

// read returns a key's payload, or zeros and false when the key is missing or
// does not have the expected type and size.
func (api *smcPowerAPI) read(conn uint32, key string, dataType, dataSize uint32) ([32]byte, bool) {
	const (
		readKeyInfo = 9
		readBytes   = 5
	)
	in := smcKeyData{key: binary.BigEndian.Uint32([]byte(key)), command: readKeyInfo}
	var out smcKeyData
	query := func() bool {
		size := unsafe.Sizeof(out)
		out = smcKeyData{}
		return api.call(conn, 2, &in, unsafe.Sizeof(in), &out, &size) == 0 &&
			size == unsafe.Sizeof(out) && out.result == 0
	}
	if !query() || out.dataType != dataType || out.dataSize != dataSize {
		return [32]byte{}, false
	}
	in.command, in.dataSize = readBytes, dataSize
	if !query() {
		return [32]byte{}, false
	}
	return out.data, true
}
