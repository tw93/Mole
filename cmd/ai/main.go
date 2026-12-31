package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
)

const usageText = `Usage: mo ai [COMMAND] [OPTIONS]

Audit and safely clean caches, logs, orphaned temp files, conversation
databases, AI memory, and zombie background processes across local AI tools
(Antigravity, Claude, OpenCode, Trae CN, DeepSeek Harness, WorkBuddy, Codex).

Commands:
  (default)         Interactive TUI checklist grouped by App and Safety Tier
  scan              Fast read-only audit of AI tool storage and locks
  clean             Clean selected tiers and apps with before/after summary
  ram               Inspect AI process RAM and stop verified zombie daemons
  discover          Find large unregistered AI dotfiles and cache folders
  mcp               Run as a stdio MCP server for LLM-assisted inspection

Options:
  --tier LIST       Safety tiers to target: 1, 2, 3 or cache,sessions,memory (default: 1)
  --apps LIST       Comma-separated app IDs (antigravity,claude,opencode,trae-cn,deepseek,workbuddy,codex,tmp)
  --dry-run, -n     Preview changes without deleting files or stopping processes
  --yes, -y         Confirm non-interactive cleanup execution
  --quit-locked     Gracefully quit locked non-ancestor apps before cleaning DBs
  --kill-zombies    With 'ram', stop verified zombie/stale AI daemons
  --min-size SIZE   With 'discover', minimum folder size (e.g. 50MB, 1GB; default: 50MB)
  --deep            Include deeper inspection and open DB lock details
  --json            Output machine-readable JSON
  -h, --help        Show this help message

Examples:
  mo ai
  mo ai scan --json
  mo ai clean --tier 1 --dry-run
  mo ai clean --apps antigravity,claude,trae-cn --tier 1,2 --quit-locked --dry-run
  mo ai ram --kill-zombies --dry-run
  mo ai discover --min-size 50MB
  mo ai mcp
`

type cliConfig struct {
	subcommand  string
	tiers       []Tier
	apps        []string
	dryRun      bool
	yes         bool
	quitLocked  bool
	killZombies bool
	force       bool
	deep        bool
	jsonOut     bool
	minSize     int64
}

func parseArgs(args []string, stdout, stderr io.Writer) (cliConfig, int, bool) {
	cfg := cliConfig{
		subcommand: "tui",
		tiers:      []Tier{TierCaches},
		minSize:    50 * 1024 * 1024,
	}

	var rest []string
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		switch args[0] {
		case "scan", "clean", "ram", "discover", "mcp":
			cfg.subcommand = args[0]
			rest = args[1:]
		case "help":
			_, _ = fmt.Fprint(stdout, usageText)
			return cfg, 0, false
		default:
			_, _ = fmt.Fprintf(stderr, "Unknown ai subcommand: %s\n", args[0])
			_, _ = fmt.Fprintln(stderr, "Use 'mo ai --help' for usage information")
			return cfg, 1, false
		}
	} else {
		rest = args
	}

	fs := flag.NewFlagSet("mo ai", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.Usage = func() {}

	var (
		tierStr     string
		appsStr     string
		minSizeStr  string
		dryRunShort bool
		yesShort    bool
	)
	fs.StringVar(&tierStr, "tier", "", "comma-separated tiers")
	fs.StringVar(&appsStr, "apps", "", "comma-separated app IDs")
	fs.BoolVar(&cfg.dryRun, "dry-run", false, "preview without modifying files")
	fs.BoolVar(&dryRunShort, "n", false, "preview without modifying files")
	fs.BoolVar(&cfg.yes, "yes", false, "confirm non-interactive cleanup")
	fs.BoolVar(&yesShort, "y", false, "confirm non-interactive cleanup")
	fs.BoolVar(&cfg.quitLocked, "quit-locked", false, "quit locked non-ancestor apps before cleaning")
	fs.BoolVar(&cfg.killZombies, "kill-zombies", false, "stop verified zombie/stale AI daemons")
	fs.BoolVar(&cfg.force, "force", false, "force kill stubborn zombie processes after SIGTERM")
	fs.BoolVar(&cfg.deep, "deep", false, "deeper scan")
	fs.BoolVar(&cfg.jsonOut, "json", false, "JSON output")
	fs.StringVar(&minSizeStr, "min-size", "50MB", "minimum folder size for discover")

	if err := fs.Parse(rest); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			_, _ = fmt.Fprint(stdout, usageText)
			return cfg, 0, false
		}
		_, _ = fmt.Fprintln(stderr, err)
		_, _ = fmt.Fprintln(stderr, "Use 'mo ai --help' for usage information")
		return cfg, 1, false
	}

	cfg.dryRun = cfg.dryRun || dryRunShort
	cfg.yes = cfg.yes || yesShort

	if tierStr != "" {
		parsedTiers, err := parseTierList(tierStr)
		if err != nil {
			_, _ = fmt.Fprintln(stderr, err)
			_, _ = fmt.Fprintln(stderr, "Use 'mo ai --help' for usage information")
			return cfg, 1, false
		}
		cfg.tiers = parsedTiers
	}

	if appsStr != "" {
		for _, a := range strings.Split(appsStr, ",") {
			if trimmed := strings.TrimSpace(a); trimmed != "" {
				cfg.apps = append(cfg.apps, trimmed)
			}
		}
	}

	if minSizeStr != "" {
		parsedSize, err := parseSizeArg(minSizeStr)
		if err != nil {
			_, _ = fmt.Fprintln(stderr, err)
			return cfg, 1, false
		}
		cfg.minSize = parsedSize
	}

	// If default invocation received --json or --dry-run, map cleanly to scan/clean.
	if cfg.subcommand == "tui" && cfg.jsonOut {
		cfg.subcommand = "scan"
	}

	return cfg, 0, true
}

func parseTierList(raw string) ([]Tier, error) {
	seen := make(map[Tier]bool)
	var out []Tier
	for _, tok := range strings.Split(raw, ",") {
		switch strings.ToLower(strings.TrimSpace(tok)) {
		case "":
			continue
		case "1", "cache", "caches", "tmp":
			if !seen[TierCaches] {
				seen[TierCaches] = true
				out = append(out, TierCaches)
			}
		case "2", "session", "sessions", "backups", "history":
			if !seen[TierSessions] {
				seen[TierSessions] = true
				out = append(out, TierSessions)
			}
		case "3", "memory", "ram":
			if !seen[TierMemory] {
				seen[TierMemory] = true
				out = append(out, TierMemory)
			}
		case "all":
			return []Tier{TierCaches, TierSessions, TierMemory}, nil
		default:
			return nil, fmt.Errorf("invalid tier %q (expected 1, 2, 3, cache, sessions, memory, or all)", tok)
		}
	}
	if len(out) == 0 {
		return []Tier{TierCaches}, nil
	}
	return out, nil
}

func parseSizeArg(raw string) (int64, error) {
	s := strings.ToUpper(strings.TrimSpace(raw))
	mult := int64(1)
	switch {
	case strings.HasSuffix(s, "GB"):
		mult = 1000 * 1000 * 1000
		s = strings.TrimSuffix(s, "GB")
	case strings.HasSuffix(s, "MB"):
		mult = 1000 * 1000
		s = strings.TrimSuffix(s, "MB")
	case strings.HasSuffix(s, "KB"):
		mult = 1000
		s = strings.TrimSuffix(s, "KB")
	case strings.HasSuffix(s, "G"):
		mult = 1024 * 1024 * 1024
		s = strings.TrimSuffix(s, "G")
	case strings.HasSuffix(s, "M"):
		mult = 1024 * 1024
		s = strings.TrimSuffix(s, "M")
	case strings.HasSuffix(s, "K"):
		mult = 1024
		s = strings.TrimSuffix(s, "K")
	case strings.HasSuffix(s, "B"):
		s = strings.TrimSuffix(s, "B")
	}
	val, err := strconv.ParseFloat(strings.TrimSpace(s), 64)
	if err != nil || val < 0 {
		return 0, fmt.Errorf("invalid size %q (example: 50MB, 1GB)", raw)
	}
	return int64(val * float64(mult)), nil
}

func isStdoutTTY() bool {
	info, err := os.Stdout.Stat()
	if err != nil {
		return false
	}
	return (info.Mode() & os.ModeCharDevice) != 0
}

func writeJSON(w io.Writer, v any) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	enc.SetEscapeHTML(false)
	return enc.Encode(v)
}

func main() {
	cfg, code, keepGoing := parseArgs(os.Args[1:], os.Stdout, os.Stderr)
	if !keepGoing {
		os.Exit(code)
	}

	env := DefaultPathEnv()
	reg, rawYAML, err := LoadRegistry(env)
	if err != nil {
		fmt.Fprintf(os.Stderr, "failed to load AI registry: %v\n", err)
		os.Exit(1)
	}

	scanner := NewScanner(env)
	cleaner := NewCleaner(env, scanner)
	ctx := context.Background()

	switch cfg.subcommand {
	case "mcp":
		srv := NewMCPServer(env, reg, rawYAML, scanner, cleaner)
		if err := srv.Serve(ctx, os.Stdin, os.Stdout); err != nil {
			fmt.Fprintf(os.Stderr, "mcp server error: %v\n", err)
			os.Exit(1)
		}

	case "scan":
		report, err := scanner.Scan(ctx, reg, ScanOptions{
			Apps:       cfg.apps,
			Tiers:      cfg.tiers,
			IncludeTmp: true,
			Deep:       cfg.deep,
		})
		if err != nil {
			fmt.Fprintf(os.Stderr, "scan failed: %v\n", err)
			os.Exit(1)
		}
		_ = SaveLastReport(env, report)
		if cfg.jsonOut || !isStdoutTTY() {
			if err := writeJSON(os.Stdout, report); err != nil {
				fmt.Fprintf(os.Stderr, "json output failed: %v\n", err)
				os.Exit(1)
			}
			return
		}
		renderScanTable(os.Stdout, report)

	case "clean":
		// Require --dry-run or --yes when not running interactively.
		if !cfg.dryRun && !cfg.yes && !isStdoutTTY() {
			fmt.Fprintln(os.Stderr, "Non-interactive cleanup requires --yes or --dry-run")
			os.Exit(1)
		}
		report, err := scanner.Scan(ctx, reg, ScanOptions{
			Apps:       cfg.apps,
			Tiers:      cfg.tiers,
			IncludeTmp: true,
			Deep:       true,
		})
		if err != nil {
			fmt.Fprintf(os.Stderr, "scan failed: %v\n", err)
			os.Exit(1)
		}
		var quitApps []string
		if cfg.quitLocked {
			for _, f := range report.Findings {
				if f.Action == ActionSkipLocked && !f.IsAncestor && f.AppID != "" {
					quitApps = append(quitApps, f.AppID)
				}
			}
		}
		plan, err := cleaner.CreatePlan(ctx, reg, report, nil, nil, quitApps)
		if err != nil {
			fmt.Fprintf(os.Stderr, "plan failed: %v\n", err)
			os.Exit(1)
		}
		res, err := cleaner.ExecutePlan(ctx, reg, plan, CleanOptions{
			DryRun:     cfg.dryRun,
			QuitLocked: cfg.quitLocked,
			ForceKill:  cfg.force,
		})
		if err != nil {
			fmt.Fprintf(os.Stderr, "cleanup failed: %v\n", err)
			os.Exit(1)
		}
		if cfg.jsonOut {
			if err := writeJSON(os.Stdout, res); err != nil {
				fmt.Fprintf(os.Stderr, "json output failed: %v\n", err)
				os.Exit(1)
			}
			return
		}
		renderCleanSummary(os.Stdout, res)

	case "ram":
		procs, err := scanner.Proc.ListAIProcesses(ctx, reg, cfg.deep)
		if err != nil {
			fmt.Fprintf(os.Stderr, "process scan failed: %v\n", err)
			os.Exit(1)
		}
		if cfg.killZombies {
			if !cfg.dryRun && !cfg.yes && !isStdoutTTY() {
				fmt.Fprintln(os.Stderr, "Stopping zombie processes non-interactively requires --yes or --dry-run")
				os.Exit(1)
			}
			stopped, reclaimed, notes, stopErr := scanner.Proc.StopZombies(ctx, reg, nil, cfg.dryRun, cfg.force)
			if stopErr != nil {
				fmt.Fprintf(os.Stderr, "failed stopping zombies: %v\n", stopErr)
				os.Exit(1)
			}
			out := map[string]any{
				"dry_run":         cfg.dryRun,
				"stopped_pids":    stopped,
				"ram_freed_bytes": reclaimed,
				"notes":           notes,
				"processes":       procs,
			}
			if cfg.jsonOut {
				_ = writeJSON(os.Stdout, out)
				return
			}
			renderRAMTable(os.Stdout, procs)
			if cfg.dryRun {
				fmt.Printf("\n[DRY RUN] Would stop %d zombie/stale processes (%s RAM)\n", len(stopped), formatRAM(reclaimed))
			} else {
				fmt.Printf("\nStopped %d zombie/stale processes (%s RAM reclaimed)\n", len(stopped), formatRAM(reclaimed))
			}
			for _, note := range notes {
				fmt.Println("  " + note)
			}
			return
		}
		if cfg.jsonOut {
			_ = writeJSON(os.Stdout, map[string]any{"processes": procs, "count": len(procs)})
			return
		}
		renderRAMTable(os.Stdout, procs)

	case "discover":
		entries, err := scanner.DiscoverUnknownBloat(ctx, reg, cfg.minSize)
		if err != nil {
			fmt.Fprintf(os.Stderr, "discover failed: %v\n", err)
			os.Exit(1)
		}
		if cfg.jsonOut {
			_ = writeJSON(os.Stdout, map[string]any{"entries": entries, "count": len(entries)})
			return
		}
		renderDiscoverTable(os.Stdout, entries, cfg.minSize)

	default: // "tui"
		if !isStdoutTTY() {
			report, err := scanner.Scan(ctx, reg, ScanOptions{
				Apps:       cfg.apps,
				Tiers:      cfg.tiers,
				IncludeTmp: true,
			})
			if err != nil {
				fmt.Fprintf(os.Stderr, "scan failed: %v\n", err)
				os.Exit(1)
			}
			renderScanTable(os.Stdout, report)
			return
		}
		p := tea.NewProgram(newAITUIModel(env, reg, scanner, cleaner))
		if _, err := p.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "ai tui error: %v\n", err)
			os.Exit(1)
		}
	}
}
