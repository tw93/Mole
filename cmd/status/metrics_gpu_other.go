//go:build !darwin || !arm64

package main

func readGPUUsage() float64 { return -1 }
