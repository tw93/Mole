package main

import (
	"io"
	"os"
	"path/filepath"
	"strings"
)

const (
	cacheDirTagFileName  = "CACHEDIR.TAG"
	cacheDirTagSignature = "Signature: 8a477f597d28d172789f06886806bc55"
	// A writer names itself in the comment under the signature, well within
	// this bounded read, as in mo purge.
	cacheDirTagReadLimit = 1024
)

// isCleanableDir marks paths safe to delete manually (not handled by mo clean).
func isCleanableDir(path string) bool {
	if path == "" {
		return false
	}

	// Exclude paths mo clean already handles.
	if isHandledByMoClean(path) {
		return false
	}

	baseName := filepath.Base(path)

	// A CACHEDIR.TAG says "leave this out of backups", not "this can be
	// rebuilt": restic, borg and Kopia users tag a Downloads or VM folder with
	// it. Only the tag a build tool wrote counts, as in mo purge.
	if hasBuildToolCacheDirTag(path) {
		return true
	}

	// Project dependencies and build outputs are safe.
	if projectDependencyDirs[baseName] {
		return true
	}

	return false
}

// hasBuildToolCacheDirTag reports a regular CACHEDIR.TAG that starts with the
// signature and names Cargo or Swift Package Manager as its writer, the rule
// used by the other Mole CLI editions.
func hasBuildToolCacheDirTag(path string) bool {
	tagPath := filepath.Join(path, cacheDirTagFileName)
	info, err := os.Lstat(tagPath)
	if err != nil || !info.Mode().IsRegular() {
		return false
	}

	file, err := os.Open(tagPath)
	if err != nil {
		return false
	}
	defer func() {
		_ = file.Close()
	}()

	head, err := io.ReadAll(io.LimitReader(file, cacheDirTagReadLimit))
	if err != nil {
		return false
	}
	// Both tools put their writer comment immediately after the signature.
	// Require its newline so a truncated read cannot match a partial line.
	signature, comments, ok := strings.Cut(string(head), "\n")
	if !ok || strings.TrimSuffix(signature, "\r") != cacheDirTagSignature {
		return false
	}
	writer, _, ok := strings.Cut(comments, "\n")
	if !ok {
		return false
	}
	writer = strings.TrimSuffix(writer, "\r")
	return writer == "# This file is a cache directory tag created by cargo." ||
		writer == "# This file is a cache directory tag created by (Swift Package Manager)."
}

// isHandledByMoClean checks if a path is cleaned by mo clean.
func isHandledByMoClean(path string) bool {
	for _, fragment := range moCleanHandledPathFragments {
		if strings.Contains(path, fragment) {
			return true
		}
	}

	return false
}

var moCleanHandledPathFragments = []string{
	"/.cache/",
	"/.local/share/Trash/",
}

// Project dependency and build directories.
var projectDependencyDirs = map[string]bool{
	// JavaScript/Node.
	"node_modules":     true,
	"bower_components": true,
	".yarn":            true,
	".pnpm-store":      true,

	// Python.
	"venv":               true,
	".venv":              true,
	"virtualenv":         true,
	"__pycache__":        true,
	".pytest_cache":      true,
	".mypy_cache":        true,
	".ruff_cache":        true,
	".tox":               true,
	".eggs":              true,
	"htmlcov":            true,
	".ipynb_checkpoints": true,

	// Ruby.
	"vendor":  true,
	".bundle": true,

	// Java/Kotlin/Scala.
	".gradle": true,
	"out":     true,

	// Build outputs.
	"build":         true,
	"dist":          true,
	"target":        true,
	".next":         true,
	".nuxt":         true,
	".output":       true,
	".parcel-cache": true,
	".turbo":        true,
	".vite":         true,
	".nx":           true,
	"coverage":      true,
	".coverage":     true,
	".nyc_output":   true,

	// Frontend framework outputs.
	".angular":    true,
	".svelte-kit": true,
	".astro":      true,
	".docusaurus": true,

	// Swift and Dart.
	".build":     true,
	".dart_tool": true,

	// Other tools.
	".terraform": true,
}
