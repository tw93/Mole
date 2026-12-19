//go:build darwin

package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	tea "charm.land/bubbletea/v2"
)

var (
	jsonMode = flag.Bool("json", false, "output analysis as JSON instead of TUI")
)

// parsedPaths holds the positional paths parseArgs collected. flag.Args() only
// holds what followed the last flag, so it cannot be read after
// interspersed parsing.
var parsedPaths []string

// scanPaths returns the positional paths parseArgs collected.
func scanPaths() []string {
	return parsedPaths
}

// usageText is the help every other Void subcommand prints by hand. The Go flag
// package would otherwise render "Usage of /usr/local/bin/analyze-go:", naming a
// bundled binary the user never typed, so the text is written out here instead.
const usageText = `Usage: vo analyze [OPTIONS] [PATH...]

Explore disk usage. Without PATH, scans a machine-wide overview.

Options:
  --json          Output the analysis as JSON (JSONL for multiple paths)
  -h, --help      Show this help message

Examples:
  vo analyze                     Machine-wide overview
  vo analyze ~/Library           Scan one directory
  vo analyze --json /Volumes     Machine-readable output
  vo analyze --json ~/A ~/B      Scan multiple directories as JSONL
`

// parseArgs applies Void's CLI conventions to the flag package: help goes to
// stdout and exits 0, and an unknown flag goes to stderr and exits 1 the way
// every bash subcommand does, rather than the flag package's stderr-and-2.
// It returns the exit code and whether main should keep running.
func parseArgs(args []string, stdout, stderr io.Writer) (int, bool) {
	flag.CommandLine.Init("vo analyze", flag.ContinueOnError)
	// Parse must not print: this function decides which stream each message
	// belongs on, and the default handler writes usage to stderr for both.
	flag.CommandLine.SetOutput(io.Discard)
	flag.CommandLine.Usage = func() {}

	paths, err := parseInterspersed(flag.CommandLine, args)
	switch {
	case errors.Is(err, flag.ErrHelp):
		_, _ = fmt.Fprint(stdout, usageText)
		return 0, false
	case err != nil:
		_, _ = fmt.Fprintln(stderr, err)
		_, _ = fmt.Fprintln(stderr, "Use 'vo analyze --help' for usage information")
		return 1, false
	}
	parsedPaths = paths
	return 0, true
}

// parseInterspersed accepts flags on either side of a path, so
// `vo analyze ~/Downloads --json` means the same as `vo analyze --json
// ~/Downloads`. The flag package stops at the first positional; this parses,
// takes that positional, and parses the rest again. A literal -- still ends
// flags, so a path that starts with '-' is passed after it. Every flag here is
// boolean, so an argument just before the stop point equal to -- can only be
// the terminator; a flag that takes a value would need a stricter check.
func parseInterspersed(fs *flag.FlagSet, args []string) ([]string, error) {
	var paths []string
	rest := args
	for {
		if err := fs.Parse(rest); err != nil {
			return nil, err
		}
		remaining := fs.Args()
		consumed := len(rest) - len(remaining)
		if consumed > 0 && rest[consumed-1] == "--" {
			return append(paths, remaining...), nil
		}
		if len(remaining) == 0 {
			return paths, nil
		}
		paths = append(paths, remaining[0])
		rest = remaining[1:]
	}
}

func main() {
	if code, keepGoing := parseArgs(os.Args[1:], os.Stdout, os.Stderr); !keepGoing {
		os.Exit(code)
	}

	targets, isOverview, err := resolveScanTargets(os.Getenv("VO_ANALYZE_PATH"), scanPaths(), *jsonMode)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}

	go pruneAnalyzerCache()
	if *jsonMode {
		runJSONMode(targets, isOverview)
	} else {
		runTUIMode(targets[0], isOverview)
	}
}

// resolveScanTarget decides which scan a single-target invocation asks for.
// Kept separate from main so the overview-vs-directory routing has a test that
// fails when it flips: an end-to-end overview scan measures the real
// /Applications and /Library, which cost 106s of a single CI test file's 134s.
func resolveScanTarget(envPath string, args []string) (string, bool, error) {
	target := envPath
	if target == "" && len(args) > 0 {
		target = args[0]
	}

	// No explicit target means the machine-wide overview, not the root
	// directory: "/" is only where the overview rows are anchored.
	if target == "" {
		return "/", true, nil
	}

	abs, err := filepath.Abs(target)
	if err != nil {
		return "", false, fmt.Errorf("cannot resolve %q: %v", target, err)
	}
	return abs, false, nil
}

// resolveScanTargets resolves one or more targets. Multiple positional paths
// are accepted only in --json mode, where each path is emitted as one JSONL
// line; the interactive TUI always browses a single root or the overview.
func resolveScanTargets(envPath string, args []string, isJSON bool) ([]string, bool, error) {
	if envPath != "" || len(args) <= 1 {
		abs, isOverview, err := resolveScanTarget(envPath, args)
		if err != nil {
			return nil, false, err
		}
		return []string{abs}, isOverview, nil
	}

	if !isJSON {
		return nil, false, errors.New("multiple paths are only supported with --json\nUse 'vo analyze --help' for usage information")
	}

	targets := make([]string, 0, len(args))
	for _, arg := range args {
		abs, err := filepath.Abs(arg)
		if err != nil {
			return nil, false, fmt.Errorf("cannot resolve %q: %v", arg, err)
		}
		targets = append(targets, abs)
	}
	return targets, false, nil
}

func runTUIMode(path string, isOverview bool) {
	m := newModel(path, isOverview)
	defer m.cancelBackgroundCacheWrites(nil)
	// Warm overview cache only when the user opens a specific directory.
	// Overview mode already schedules the same measurements for the foreground UI;
	// running the prefetcher there doubles the du/io workload on cold start.
	if !isOverview {
		prefetchCtx, prefetchCancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer prefetchCancel()
		m.startOverviewPrefetch(prefetchCtx)
	}

	p := tea.NewProgram(m)
	final, err := p.Run()
	if finalModel, ok := final.(model); ok {
		m = finalModel
	}
	m.stopMeasurementsForExit()
	if err != nil {
		fmt.Fprintf(os.Stderr, "analyzer error: %v\n", err)
		os.Exit(1)
	}
}

func newModel(path string, isOverview bool) model {
	var filesScanned, dirsScanned, bytesScanned int64
	currentPath := &atomic.Value{}
	currentPath.Store("")
	var diskFreeBytes int64
	var stat syscall.Statfs_t
	if err := syscall.Statfs(path, &stat); err == nil {
		diskFreeBytes = int64(stat.Bavail) * int64(stat.Bsize)
	}

	m := model{
		path:                path,
		selected:            0,
		status:              "Preparing scan...",
		diskFree:            diskFreeBytes,
		scanning:            !isOverview,
		filesScanned:        &filesScanned,
		dirsScanned:         &dirsScanned,
		bytesScanned:        &bytesScanned,
		currentPath:         currentPath,
		showLargeFiles:      false,
		isOverview:          isOverview,
		cache:               make(map[string]historyEntry),
		overviewSizeCache:   make(map[string]int64),
		overviewScanningSet: make(map[string]*scanPublication),
		cachePublications:   make(map[string]*scanPublication),
		multiSelected:       make(map[string]bool),
		largeMultiSelected:  make(map[string]bool),
		liveSortMode:        liveSortFreezeOnMove,
		snapshotRunner:      runLocalSnapshotCommand,
	}

	if isOverview {
		m.scanning = false
		m.hydrateOverviewEntries()
		m.selected = 0
		m.offset = 0
		if nextPendingOverviewIndex(m.entries) >= 0 {
			m.overviewScanning = true
			m.status = "Checking system folders..."
		} else {
			m.status = "Ready"
		}
	}

	// Try to peek last total files for progress bar, even if cache is stale
	if !isOverview {
		if total, err := peekCacheTotalFiles(path); err == nil && total > 0 {
			m.lastTotalFiles = total
		}
	}

	return m
}

func createOverviewEntries() []dirEntry {
	return createOverviewEntriesWithInsights(createInsightEntries())
}

func createOverviewEntriesWithInsights(insightEntries []dirEntry) []dirEntry {
	home := os.Getenv("HOME")
	entries := []dirEntry{}

	// Separate Home and ~/Library to avoid double counting.
	if home != "" {
		home = filepath.Clean(home)
		entries = append(entries, dirEntry{Name: "Home", Path: home, IsDir: true, Size: -1})

		userLibrary := filepath.Join(home, "Library")
		if _, err := os.Stat(userLibrary); err == nil {
			// Renamed from "App Library" to "User Library" so it parallels
			// "System Library" (`/Library`) and is not confused with
			// `/Applications`. Path unchanged.
			entries = append(entries, dirEntry{Name: "User Library", Path: userLibrary, IsDir: true, Size: -1})
		}
	}

	entries = append(entries, systemOverviewRoots()...)
	entries = append(entries, mountedVolumeOverviewEntries()...)

	// Hidden space insights: paths that silently accumulate disk usage.
	entries = append(entries, insightEntries...)

	return entries
}

func systemOverviewRoots() []dirEntry {
	return []dirEntry{
		{Name: "Applications", Path: "/Applications", IsDir: true, Size: -1},
		{Name: "System Library", Path: "/Library", IsDir: true, Size: -1},
	}
}

func sumKnownEntrySizes(entries []dirEntry) int64 {
	var total int64
	for _, entry := range entries {
		if entry.Size > 0 {
			total += entry.Size
		}
	}
	return total
}

func nextPendingOverviewIndex(entries []dirEntry) int {
	for i, entry := range entries {
		if entry.Size < 0 {
			return i
		}
	}
	return -1
}

func hasPendingOverviewEntries(entries []dirEntry) bool {
	for _, entry := range entries {
		if entry.Size < 0 {
			return true
		}
	}
	return false
}

func safeOpen(path string, reveal bool) error {
	if err := validatePath(path); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), openCommandTimeout)
	defer cancel()
	args := []string{path}
	if reveal {
		args = []string{"-R", path}
	}
	return exec.CommandContext(ctx, "open", args...).Run()
}

// An absolute path, so a same-named tool on PATH never receives the paths.
const clipboardBinary = "/usr/bin/pbcopy"

// A variable, so tests can replace it and leave the real clipboard alone.
var copyToClipboard = func(text string) error {
	ctx, cancel := context.WithTimeout(context.Background(), openCommandTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, clipboardBinary)
	cmd.Stdin = strings.NewReader(text)
	// pbcopy reads its input in the locale encoding. In a C or unset locale
	// it turns non-ASCII file names into mojibake.
	cmd.Env = append(os.Environ(), "LC_ALL=en_US.UTF-8")
	return cmd.Run()
}

// safePreview opens the file with the default macOS application.
func safePreview(path string) error {
	if err := validatePath(path); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), openCommandTimeout)
	defer cancel()
	return exec.CommandContext(ctx, "open", path).Run()
}
