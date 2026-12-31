//go:build darwin

package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

func resolvePlatformPathEnv(home string) PathEnv {
	darwinC := runGetconf("DARWIN_USER_CACHE_DIR")
	darwinT := runGetconf("DARWIN_USER_TEMP_DIR")
	if darwinT == "" {
		darwinT = os.TempDir()
	}
	if darwinC == "" && darwinT != "" {
		// Standard /var/folders/<xx>/<id>/T -> .../C sibling fallback.
		cleanT := filepath.Clean(darwinT)
		if filepath.Base(cleanT) == "T" {
			candidate := filepath.Join(filepath.Dir(cleanT), "C")
			if info, err := os.Stat(candidate); err == nil && info.IsDir() {
				darwinC = candidate
			}
		}
	}

	sysTmp := "/private/tmp"
	if _, err := os.Stat(sysTmp); err != nil {
		sysTmp = "/tmp"
	}

	return PathEnv{
		OS:             "darwin",
		Home:           home,
		AppSupport:     filepath.Join(home, "Library", "Application Support"),
		LocalAppData:   filepath.Join(home, "Library", "Caches"),
		ConfigDir:      filepath.Join(home, ".config"),
		CacheDir:       filepath.Join(home, ".cache"),
		DataDir:        filepath.Join(home, ".local", "share"),
		StateDir:       filepath.Join(home, ".local", "state"),
		DarwinCacheDir: strings.TrimRight(darwinC, "/"),
		DarwinTempDir:  strings.TrimRight(darwinT, "/"),
		SysTempDir:     sysTmp,
		MoleLogDir:     filepath.Join(home, "Library", "Logs", "mole"),
	}
}

func runGetconf(key string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/usr/bin/getconf", key).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}
