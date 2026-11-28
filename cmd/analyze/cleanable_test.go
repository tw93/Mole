//go:build darwin

package main

import (
	"os"
	"path/filepath"
	"testing"
)

func writeCacheDirTag(t testing.TB, dir string, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, cacheDirTagFileName), []byte(content), 0o644); err != nil {
		t.Fatalf("write cache dir tag: %v", err)
	}
}

// The tag Cargo writes (rust-lang/cargo crates/cargo-util/src/paths.rs).
const cargoCacheDirTag = cacheDirTagSignature + "\n# This file is a cache directory tag created by cargo.\n# For information about cache directory tags see https://bford.info/cachedir/\n"

// The tag Swift Package Manager writes (swiftlang/swift-package-manager
// Sources/CoreCommands/SwiftCommandState.swift).
const swiftPMCacheDirTag = cacheDirTagSignature + "\n# This file is a cache directory tag created by (Swift Package Manager).\n# For information about cache directory tags, see:\n#.   http://www.brynosaurus.com/cachedir/"

func TestIsCleanableDirAcceptsBuildToolCacheDirTag(t *testing.T) {
	tests := map[string]string{
		"cargo":   cargoCacheDirTag,
		"swiftpm": swiftPMCacheDirTag,
	}

	for name, content := range tests {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			writeCacheDirTag(t, dir, content)

			if !isCleanableDir(dir) {
				t.Fatalf("expected a CACHEDIR.TAG written by %s to make the directory cleanable", name)
			}
		})
	}
}

func TestIsCleanableDirRejectsBackupToolCacheDirTag(t *testing.T) {
	// restic, borg and Kopia users tag a Downloads or VM folder to leave it
	// out of backups; the tag alone does not make it rebuildable (#2152).
	dir := filepath.Join(t.TempDir(), "Virtual Machines")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatalf("create tagged directory: %v", err)
	}
	writeCacheDirTag(t, dir, cacheDirTagSignature+"\n# This file is a cache directory tag.\n# For information about cache directory tags, see:\n#\thttp://www.brynosaurus.com/cachedir/\n")

	if isCleanableDir(dir) {
		t.Fatalf("expected a backup tool's CACHEDIR.TAG to leave the directory non-cleanable")
	}
}

func TestIsCleanableDirRejectsInvalidCacheDirTag(t *testing.T) {
	tests := map[string]string{
		"wrong signature": "Signature: invalid\n# This file is a cache directory tag created by cargo.\n",
		"short file":      cacheDirTagSignature[:len(cacheDirTagSignature)-1],
	}

	for name, content := range tests {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			writeCacheDirTag(t, dir, content)

			if isCleanableDir(dir) {
				t.Fatalf("expected invalid CACHEDIR.TAG directory to stay non-cleanable")
			}
		})
	}
}

func TestIsCleanableDirRejectsSymlinkCacheDirTag(t *testing.T) {
	dir := t.TempDir()
	realTag := filepath.Join(dir, "real-tag")
	if err := os.WriteFile(realTag, []byte(cargoCacheDirTag), 0o644); err != nil {
		t.Fatalf("write real tag: %v", err)
	}
	if err := os.Symlink(realTag, filepath.Join(dir, cacheDirTagFileName)); err != nil {
		t.Fatalf("symlink cache dir tag: %v", err)
	}

	if isCleanableDir(dir) {
		t.Fatalf("expected symlink CACHEDIR.TAG directory to stay non-cleanable")
	}
}
