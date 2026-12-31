package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestParseArgsHelpGoesToStdoutAndNeverNamesBundledBinary(t *testing.T) {
	for _, args := range [][]string{{"--help"}, {"-h"}, {"help"}, {"scan", "--help"}} {
		var stdout, stderr bytes.Buffer
		_, code, keepGoing := parseArgs(args, &stdout, &stderr)
		if keepGoing {
			t.Fatalf("parseArgs(%v) kept going, want early exit", args)
		}
		if code != 0 {
			t.Errorf("parseArgs(%v) code = %d, want 0", args, code)
		}
		if stderr.Len() != 0 {
			t.Errorf("parseArgs(%v) stderr = %q, want empty", args, stderr.String())
		}
		if !strings.HasPrefix(stdout.String(), "Usage: mo ai") {
			t.Errorf("stdout = %q, want Usage: mo ai prefix", stdout.String())
		}
		if strings.Contains(stdout.String(), "ai-go") || strings.Contains(stdout.String(), "Usage of ") {
			t.Errorf("stdout leaked bundled binary name: %q", stdout.String())
		}
	}
}

func TestParseArgsUnknownFlagAndSubcommandExitOne(t *testing.T) {
	for _, args := range [][]string{{"--bogus"}, {"unknowncmd"}, {"clean", "--tier", "invalid"}} {
		var stdout, stderr bytes.Buffer
		_, code, keepGoing := parseArgs(args, &stdout, &stderr)
		if keepGoing || code != 1 {
			t.Fatalf("parseArgs(%v) = (%d, %v), want (1, false)", args, code, keepGoing)
		}
		if stdout.Len() != 0 {
			t.Errorf("stdout = %q, want empty on error", stdout.String())
		}
		if !strings.Contains(stderr.String(), "mo ai --help") {
			t.Errorf("stderr = %q, want hint to mo ai --help", stderr.String())
		}
	}
}

func TestParseArgsValidSubcommandsAndOptions(t *testing.T) {
	var stdout, stderr bytes.Buffer
	cfg, code, keepGoing := parseArgs([]string{
		"clean",
		"--apps", "antigravity,claude,trae-cn",
		"--tier", "1,2",
		"--quit-locked",
		"--dry-run",
		"--json",
	}, &stdout, &stderr)
	if !keepGoing || code != 0 {
		t.Fatalf("parseArgs failed: code=%d stderr=%q", code, stderr.String())
	}
	if cfg.subcommand != "clean" || !cfg.quitLocked || !cfg.dryRun || !cfg.jsonOut {
		t.Errorf("parsed cfg = %+v", cfg)
	}
	if len(cfg.apps) != 3 || len(cfg.tiers) != 2 {
		t.Errorf("apps=%v tiers=%v", cfg.apps, cfg.tiers)
	}

	sizeBytes, err := parseSizeArg("50MB")
	if err != nil || sizeBytes != 50_000_000 {
		t.Errorf("parseSizeArg(50MB) = (%d, %v), want 50000000", sizeBytes, err)
	}
}
