package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

const usageText = `Usage: mo analyze [OPTIONS] [PATH]

Explore disk usage. Without PATH, shows an overview of your folders and drives.

Options:
  --json          Output the analysis as JSON instead of the interactive TUI
  -h, --help      Show this help message

Examples:
  mo analyze                 Folders and drives overview
  mo analyze ~\Downloads     Scan one directory
  mo analyze D:\             Scan a whole drive
  mo analyze --json D:\      Machine-readable output
`

// cliOptions is what one invocation asked for. path is the legacy -path flag;
// args are the positional arguments left after the flags.
type cliOptions struct {
	path     string
	jsonMode bool
	args     []string
}

// parseArgs applies Mole's CLI conventions to the flag package: help goes to
// stdout and exits 0, and an unknown flag goes to stderr and exits 1. It
// returns the parsed options, the exit code and whether main should run. Flags
// may appear on either side of PATH; a literal -- ends flag parsing.
func parseArgs(args []string, stdout, stderr io.Writer) (cliOptions, int, bool) {
	flags := flag.NewFlagSet("mo analyze", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	flags.Usage = func() {}
	pathFlag := flags.String("path", "", "Path to analyze")
	jsonFlag := flags.Bool("json", false, "output analysis as JSON instead of TUI")

	paths, err := parseInterspersed(flags, args)
	switch {
	case errors.Is(err, flag.ErrHelp):
		_, _ = fmt.Fprint(stdout, usageText)
		return cliOptions{}, 0, false
	case err != nil:
		_, _ = fmt.Fprintln(stderr, err)
		_, _ = fmt.Fprintln(stderr, "Use 'mo analyze --help' for usage information")
		return cliOptions{}, 1, false
	}
	return cliOptions{path: *pathFlag, jsonMode: *jsonFlag, args: paths}, 0, true
}

// parseInterspersed accepts flags on either side of a path, so
// `mo analyze D:\ --json` means the same as `mo analyze --json D:\`. The flag
// package stops at the first positional; this parses, takes that positional,
// and parses the rest again. A literal -- ends flags, while a flag value equal
// to -- (such as `-path --`) does not.
func parseInterspersed(fs *flag.FlagSet, args []string) ([]string, error) {
	var paths []string
	rest := args
	for {
		if err := fs.Parse(rest); err != nil {
			return nil, err
		}
		remaining := fs.Args()
		consumed := len(rest) - len(remaining)
		if endedAtFlagTerminator(fs, rest[:consumed]) {
			return append(paths, remaining...), nil
		}
		if len(remaining) == 0 {
			return paths, nil
		}
		paths = append(paths, remaining[0])
		rest = remaining[1:]
	}
}

func endedAtFlagTerminator(fs *flag.FlagSet, consumed []string) bool {
	for i := 0; i < len(consumed); i++ {
		arg := consumed[i]
		if arg == "--" {
			return i == len(consumed)-1
		}
		name := strings.TrimLeft(arg, "-")
		if name == "" || strings.Contains(name, "=") {
			continue
		}
		f := fs.Lookup(name)
		if f == nil {
			continue
		}
		if bf, ok := f.Value.(interface{ IsBoolFlag() bool }); !ok || !bf.IsBoolFlag() {
			i++
		}
	}
	return false
}

// resolveScanTarget decides which scan an invocation asks for: no target means
// the overview, anything else must be an existing path.
func resolveScanTarget(envPath string, args []string) (string, bool, error) {
	target := envPath
	if target == "" && len(args) > 0 {
		target = args[0]
	}
	if target == "" {
		return overviewPath, true, nil
	}

	abs, err := filepath.Abs(target)
	if err != nil {
		return "", false, fmt.Errorf("cannot resolve %q: %v", target, err)
	}
	if _, err := os.Stat(abs); err != nil {
		return "", false, fmt.Errorf("path does not exist: %s", abs)
	}
	return abs, false, nil
}
