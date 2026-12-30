package main

import "sync"

// gpuAPI is the part of IOKit and CoreFoundation needed to read one number
// from the GPU driver's PerformanceStatistics dictionary.
type gpuAPI struct {
	matching func(string) uintptr
	service  func(uint32, uintptr) uint32
	release  func(uint32) int32
	property func(uint32, uintptr, uintptr, uint32) uintptr

	newString    func(uintptr, string, uint32) uintptr
	typeID       func(uintptr) uintptr
	dictTypeID   func() uintptr
	numberTypeID func() uintptr
	dictValue    func(uintptr, uintptr) uintptr
	numberValue  func(uintptr, int, *int64) bool
	cfRelease    func(uintptr)

	// CFString keys, created once and kept for the life of the process.
	statsKey, utilizationKey uintptr
}

var loadGPUAPI = sync.OnceValue(func() *gpuAPI {
	const utf8 = 0x08000100 // kCFStringEncodingUTF8
	api := new(gpuAPI)
	if !bindFramework("/System/Library/Frameworks/IOKit.framework/IOKit", map[string]any{
		"IOServiceMatching":               &api.matching,
		"IOServiceGetMatchingService":     &api.service,
		"IOObjectRelease":                 &api.release,
		"IORegistryEntryCreateCFProperty": &api.property,
	}) || !bindFramework("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", map[string]any{
		"CFStringCreateWithCString": &api.newString,
		"CFGetTypeID":               &api.typeID,
		"CFDictionaryGetTypeID":     &api.dictTypeID,
		"CFNumberGetTypeID":         &api.numberTypeID,
		"CFDictionaryGetValue":      &api.dictValue,
		"CFNumberGetValue":          &api.numberValue,
		"CFRelease":                 &api.cfRelease,
	}) {
		return nil
	}
	api.statsKey = api.newString(0, "PerformanceStatistics", utf8)
	api.utilizationKey = api.newString(0, "Device Utilization %", utf8)
	if api.statsKey == 0 || api.utilizationKey == 0 {
		return nil
	}
	return api
})

func readGPUUsage() float64 {
	api := loadGPUAPI()
	if api == nil {
		return -1
	}
	return api.usage()
}

// usage returns the GPU's utilization in percent, or -1 when the driver does
// not report a valid one. 0 is a real reading: the GPU is idle. Apple Silicon
// has a single accelerator, so the first match is the GPU.
func (api *gpuAPI) usage() float64 {
	const sint64 = 4 // kCFNumberSInt64Type
	matching := api.matching("IOAccelerator")
	if matching == 0 {
		return -1
	}
	service := api.service(0, matching) // consumes matching
	if service == 0 {
		return -1
	}
	defer api.release(service)
	stats := api.property(service, api.statsKey, 0, 0)
	if stats == 0 {
		return -1
	}
	defer api.cfRelease(stats)
	if api.typeID(stats) != api.dictTypeID() {
		return -1
	}
	number := api.dictValue(stats, api.utilizationKey) // borrowed from stats
	if number == 0 || api.typeID(number) != api.numberTypeID() {
		return -1
	}
	var percent int64
	if !api.numberValue(number, sint64, &percent) || percent < 0 || percent > 100 {
		return -1
	}
	return float64(percent)
}
