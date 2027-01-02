//go:build darwin

package main

import (
	"context"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// A same-named tool earlier on PATH must never receive the paths analyze opens
// or searches. The open targets are missing, so the real open(1) only fails.
func TestSystemToolsIgnorePathLookalikes(t *testing.T) {
	root := t.TempDir()
	bin := filepath.Join(root, "bin")
	marker := filepath.Join(root, "ran")
	if err := os.Mkdir(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("LOOKALIKE_MARKER", marker)
	for _, name := range []string{"open", "mdfind"} {
		script := "#!/bin/sh\nprintf '%s\\n' \"$0\" >> \"$LOOKALIKE_MARKER\"\n"
		if err := os.WriteFile(filepath.Join(bin, name), []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))

	missing := filepath.Join(root, "missing")
	if err := safeOpen(missing, true); err == nil {
		t.Error("revealing a missing path succeeded")
	}
	if err := safePreview(missing); err == nil {
		t.Error("previewing a missing path succeeded")
	}
	_, _ = spotlightQueryRunner(context.Background(), root, "kMDItemFSSize > 1")

	if ran, err := os.ReadFile(marker); err == nil {
		t.Fatalf("PATH lookalikes ran:\n%s", ran)
	}
}

// The Finder fallback sends Apple events, so its command is checked in source.
func TestExternalCommandsUseAbsolutePaths(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	literals := map[string]int{}
	for _, file := range files {
		if strings.HasSuffix(file, "_test.go") {
			continue
		}
		fset := token.NewFileSet()
		parsed, err := parser.ParseFile(fset, file, nil, 0)
		if err != nil {
			t.Fatal(err)
		}
		ast.Inspect(parsed, func(node ast.Node) bool {
			call, ok := node.(*ast.CallExpr)
			if !ok {
				return true
			}
			fn, ok := call.Fun.(*ast.SelectorExpr)
			if !ok {
				return true
			}
			index := map[string]int{"Command": 0, "CommandContext": 1}
			position, known := index[fn.Sel.Name]
			if pkg, isIdent := fn.X.(*ast.Ident); !known || !isIdent || pkg.Name != "exec" {
				return true
			}
			literal, ok := call.Args[position].(*ast.BasicLit)
			if !ok {
				return true
			}
			name, err := strconv.Unquote(literal.Value)
			if err != nil {
				t.Fatal(err)
			}
			literals[name]++
			if !filepath.IsAbs(name) {
				t.Errorf("%s runs %q through PATH", fset.Position(literal.Pos()), name)
			}
			return true
		})
	}
	if literals["/usr/bin/osascript"] == 0 {
		t.Errorf("the Finder fallback command was not found, saw %v", literals)
	}
}
