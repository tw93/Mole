//go:build darwin

package main

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

// createInsightEntries returns the list of hidden-space insight entries
// to show in the overview screen alongside the standard directory entries.
func createInsightEntries() []dirEntry {
	home := os.Getenv("HOME")
	if home == "" {
		return nil
	}
	gate := currentConsentGate()

	var entries []dirEntry

	// iOS Backups: ~/Library/Application Support/MobileSync/Backup
	backupPath := filepath.Join(home, "Library", "Application Support", "MobileSync", "Backup")
	if info, err := os.Stat(backupPath); err == nil && info.IsDir() {
		entries = append(entries, dirEntry{
			Name:  "iOS Backups",
			Path:  backupPath,
			IsDir: true,
			Size:  -1,
		})
	}

	// Old Downloads: ~/Downloads (files older than 90 days)
	downloadsPath := filepath.Join(home, "Downloads")
	if info, err := os.Stat(downloadsPath); err == nil && info.IsDir() {
		entries = append(entries, dirEntry{
			Name:  "Old Downloads (90d+)",
			Path:  downloadsPath,
			IsDir: true,
			Size:  -1,
		})
	}

	// Cleanable paths: things mo clean can remove or the user can safely delete.
	// System Caches (~Library/Caches) is intentionally omitted here because the
	// specific cache subdirectories below are already its children; listing both
	// would double-count the same bytes.
	cleanablePaths := []struct {
		name string
		path string
	}{
		// Universal (everyone has these)
		{"System Logs", filepath.Join(home, "Library", "Logs")},
		{"Homebrew Cache", filepath.Join(home, "Library", "Caches", "Homebrew")},

		// Developer-specific (only shown if path exists)
		{"Xcode DerivedData", filepath.Join(home, "Library", "Developer", "Xcode", "DerivedData")},
		{"Xcode Simulators", filepath.Join(home, "Library", "Developer", "CoreSimulator", "Devices")},
		{"Xcode Archives", filepath.Join(home, "Library", "Developer", "Xcode", "Archives")},
		{"Spotify Cache", filepath.Join(home, "Library", "Application Support", "Spotify", "PersistentCache")},
		{"JetBrains Cache", filepath.Join(home, "Library", "Caches", "JetBrains")},
		{"Docker Data", filepath.Join(home, "Library", "Containers", "com.docker.docker", "Data")},
		{"pip Cache", filepath.Join(home, "Library", "Caches", "pip")},
		{"uv Cache", filepath.Join(home, ".cache", "uv")},
		{"Gradle Cache", filepath.Join(home, ".gradle", "caches")},
		{"CocoaPods Cache", filepath.Join(home, "Library", "Caches", "CocoaPods")},
	}
	if !gate.isBlocked(filepath.Join(home, "Library", "Group Containers")) {
		if matches, err := filepath.Glob(filepath.Join(home, "Library", "Group Containers", "*dev.orbstack", "data")); err == nil {
			for _, match := range matches {
				if !gate.isBlocked(match) {
					if info, statErr := os.Stat(match); statErr == nil && info.IsDir() {
						cleanablePaths = append(cleanablePaths, struct {
							name string
							path string
						}{"OrbStack Data", match})
						break
					}
				}
			}
		}
	}
	for _, c := range cleanablePaths {
		if gate.isBlocked(c.path) {
			continue
		}
		if info, err := os.Stat(c.path); err == nil && info.IsDir() {
			entries = append(entries, dirEntry{
				Name:  c.name,
				Path:  c.path,
				IsDir: true,
				Size:  -1,
			})
		}
	}

	return entries
}

// measureInsightSize measures the size of a path.
// Old Downloads is treated specially: only files older than 90 days are counted.
func measureInsightSize(ctx context.Context, path string) (int64, error) {
	return measureInsightSizeWithPublication(ctx, path, nil)
}

func measureInsightSizeWithPublication(ctx context.Context, path string, publication *scanPublication) (int64, error) {
	if isOldDownloadsOverviewPath(path) {
		return measureOldDownloads(ctx, path, 90)
	}

	return measureOverviewSizeWithPublication(ctx, path, publication)
}

func isOldDownloadsOverviewPath(path string) bool {
	if path == "" {
		return false
	}
	home := os.Getenv("HOME")
	return home != "" && filepath.Clean(path) == filepath.Join(filepath.Clean(home), "Downloads")
}

// measureOldDownloads calculates total size of files in a directory
// that haven't been modified in the given number of days.
func measureOldDownloads(ctx context.Context, dir string, daysOld int) (int64, error) {
	gate := currentConsentGate()
	if gate.isBlocked(dir) {
		return 0, &os.PathError{Op: "open", Path: dir, Err: fs.ErrPermission}
	}
	ctx, cancel := context.WithTimeout(ctx, overviewDuTimeout)
	defer cancel()
	var failures scanFailures
	cutoff := time.Now().AddDate(0, 0, -daysOld)
	var total int64
	var seen sync.Map
	var hasLooseHardlink bool
	var oldDirs []string

	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0, err
	}
	rootDevice := scanDeviceOf(dir)

	for _, entry := range entries {
		if ctx.Err() != nil {
			failures.record(ctx.Err())
			break
		}
		// Skip hidden files.
		if strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		fullPath := filepath.Join(dir, entry.Name())
		if gate.isBlocked(fullPath) {
			failures.record(&os.PathError{Op: "open", Path: fullPath, Err: fs.ErrPermission})
			continue
		}

		info, err := entry.Info()
		if err != nil {
			failures.record(err)
			continue
		}

		if info.ModTime().Before(cutoff) {
			if entry.IsDir() {
				// du -x on a mount point measures the mounted volume, which
				// is not part of Downloads.
				if rootDevice.isOtherDevice(fullPath, info) {
					continue
				}
				oldDirs = append(oldDirs, fullPath)
			} else {
				// Count each visible aged loose hardlink and APFS clone once.
				size, _ := countableFileSize(fullPath, info, &seen)
				total += size
				if st, ok := info.Sys().(*syscall.Stat_t); ok && st.Nlink > 1 {
					hasLooseHardlink = true
				}
			}
		}
	}

	if len(oldDirs) == 0 || ctx.Err() != nil {
		failures.record(ctx.Err())
		return total, failures.err()
	}
	if err := validateDuTargets(dir, oldDirs); err != nil {
		failures.record(err)
		return total, failures.err()
	}

	// One du -c shares inode identities across folders, but cannot see the
	// ones already counted directly in Downloads.
	if !hasLooseHardlink {
		size, err := runDuTargets(ctx, dir, oldDirs, nil, overviewDuTimeout)
		if !errors.Is(err, syscall.E2BIG) {
			failures.record(err)
			return total + size, failures.err()
		}
	}

	// Share the same set across every folder, including the E2BIG fallback.
	for _, oldDir := range oldDirs {
		if ctx.Err() != nil {
			failures.record(ctx.Err())
			break
		}
		size, err := walkDirectorySize(ctx, oldDir, "", nil, &seen)
		failures.record(err)
		total += size
	}

	return total, failures.err()
}
