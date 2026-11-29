package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const (
	cargoCacheDirTag  = cacheDirTagSignature + "\n# This file is a cache directory tag created by cargo.\n"
	swiftCacheDirTag  = cacheDirTagSignature + "\n# This file is a cache directory tag created by (Swift Package Manager).\n"
	backupCacheDirTag = cacheDirTagSignature + "\n# This file is a cache directory tag.\n"
)

func TestCleanableHintRequiresCacheEvidence(t *testing.T) {
	// Use relative paths so the host temporary directory does not trigger the
	// separate mo-clean exclusion before the cache evidence is tested.
	t.Chdir(t.TempDir())
	for _, name := range []string{"build", "dist", "vendor", ".yarn", ".bundle", "node_modules"} {
		dir := name
		if err := os.Mkdir(dir, 0755); err != nil {
			t.Fatal(err)
		}
		if isCleanableDir(dir) {
			t.Errorf("unverified directory %s was marked cleanable", name)
		}
	}
}

func TestCleanableHintRequiresBuildToolCacheTag(t *testing.T) {
	// A relative path keeps the temporary directory's own mo-clean policy out
	// of the classifier test.
	t.Chdir(t.TempDir())
	tests := []struct {
		name string
		tag  string
		want bool
	}{
		{name: "Cargo", tag: cargoCacheDirTag, want: true},
		{name: "Swift Package Manager", tag: swiftCacheDirTag, want: true},
		{name: "Swift Package Manager with CRLF", tag: strings.ReplaceAll(swiftCacheDirTag, "\n", "\r\n"), want: true},
		{name: "Virtual Machines", tag: backupCacheDirTag},
		{name: "backup mentions SwiftPM", tag: cacheDirTagSignature + "\n# Local snapshots for projects that use Swift Package Manager.\n"},
		{name: "backup mentions Cargo", tag: cacheDirTagSignature + "\n# Preserve the artifacts created by cargo for comparison.\n"},
		{name: "writer line with suffix", tag: strings.Replace(cargoCacheDirTag, "created by cargo.", "created by cargo. Keep these backups.", 1)},
		{name: "incomplete writer line", tag: strings.TrimSuffix(swiftCacheDirTag, "\n")},
		{name: "signature only", tag: cacheDirTagSignature},
		{name: "invalid signature", tag: "Signature: invalid\n# This file was created by cargo.\n"},
		{name: "late writer", tag: cacheDirTagSignature + "\n# " + strings.Repeat(" ", 1024) + "created by cargo"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if err := os.Mkdir(tt.name, 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(tt.name, cacheDirTagFileName), []byte(tt.tag), 0o644); err != nil {
				t.Fatal(err)
			}
			if got := isCleanableDir(tt.name); got != tt.want {
				t.Errorf("isCleanableDir(%q) = %t, want %t", tt.name, got, tt.want)
			}
		})
	}
}

func TestCleanableHintExcludesHandledPaths(t *testing.T) {
	for _, path := range []string{
		`C:\Users\test\AppData\Local\Temp\tagged`,
		`C:\Users\test\AppData\Local\CrashDumps\tagged`,
		`C:\$Recycle.Bin\tagged`,
	} {
		if !isHandledByMoClean(path) {
			t.Errorf("handled path %q should not be offered again", path)
		}
	}
}
