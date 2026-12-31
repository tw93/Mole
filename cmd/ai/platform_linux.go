//go:build !darwin && !windows

package main

import (
	"os"
	"path/filepath"
	"runtime"
)

func resolvePlatformPathEnv(home string) PathEnv {
	configDir := os.Getenv("XDG_CONFIG_HOME")
	if configDir == "" {
		configDir = filepath.Join(home, ".config")
	}
	cacheDir := os.Getenv("XDG_CACHE_HOME")
	if cacheDir == "" {
		cacheDir = filepath.Join(home, ".cache")
	}
	dataDir := os.Getenv("XDG_DATA_HOME")
	if dataDir == "" {
		dataDir = filepath.Join(home, ".local", "share")
	}
	stateDir := os.Getenv("XDG_STATE_HOME")
	if stateDir == "" {
		stateDir = filepath.Join(home, ".local", "state")
	}
	sysTmp := "/tmp"
	userTmp := os.TempDir()
	if userTmp == "" {
		userTmp = sysTmp
	}

	return PathEnv{
		OS:             runtime.GOOS,
		Home:           home,
		AppSupport:     configDir,
		LocalAppData:   cacheDir,
		ConfigDir:      configDir,
		CacheDir:       cacheDir,
		DataDir:        dataDir,
		StateDir:       stateDir,
		DarwinCacheDir: cacheDir,
		DarwinTempDir:  userTmp,
		SysTempDir:     sysTmp,
		MoleLogDir:     filepath.Join(stateDir, "mole"),
	}
}
