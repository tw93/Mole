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

	// Directory names and generic backup-exclusion tags can both describe
	// authored data. Require a cache tag that names a recognized build tool.
	return hasBuildToolCacheDirTag(path)
}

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
	lower := strings.ToLower(path)
	for _, fragment := range moCleanHandledPathFragments {
		if strings.Contains(lower, fragment) {
			return true
		}
	}

	return false
}

var moCleanHandledPathFragments = []string{
	`\appdata\local\temp\`,
	`\appdata\local\crashdumps\`,
	`\$recycle.bin\`,
}
