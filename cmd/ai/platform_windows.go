//go:build windows

package main

import (
	"os"
	"path/filepath"
)

func resolvePlatformPathEnv(home string) PathEnv {
	appData := os.Getenv("APPDATA")
	if appData == "" {
		appData = filepath.Join(home, "AppData", "Roaming")
	}
	localAppData := os.Getenv("LOCALAPPDATA")
	if localAppData == "" {
		localAppData = filepath.Join(home, "AppData", "Local")
	}
	tempDir := os.TempDir()
	if tempDir == "" {
		tempDir = filepath.Join(localAppData, "Temp")
	}
	configDir := filepath.Join(home, ".config")

	return PathEnv{
		OS:             "windows",
		Home:           home,
		AppSupport:     appData,
		LocalAppData:   localAppData,
		ConfigDir:      configDir,
		CacheDir:       filepath.Join(localAppData, "cache"),
		DataDir:        localAppData,
		StateDir:       localAppData,
		DarwinCacheDir: tempDir,
		DarwinTempDir:  tempDir,
		SysTempDir:     tempDir,
		MoleLogDir:     filepath.Join(localAppData, "mole", "logs"),
	}
}
