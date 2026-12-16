//go:build !darwin

package main

import "errors"

func collectNativeProcesses(processNameNeeds) (processSample, error) {
	return processSample{}, errors.New("native process reader is darwin-only")
}
