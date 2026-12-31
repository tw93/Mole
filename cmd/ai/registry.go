package main

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

//go:embed registry.yaml
var defaultRegistryYAML []byte

// LoadRegistry parses the embedded registry.yaml and merges any user override
// file present under ~/.config/mole/ai-rules.yaml or ~/.config/ai-cleaner/rules.yaml.
func LoadRegistry(env PathEnv) (*Registry, string, error) {
	reg, err := ParseRegistryYAML(defaultRegistryYAML)
	if err != nil {
		return nil, "", fmt.Errorf("parse embedded registry: %w", err)
	}
	var raw strings.Builder
	raw.WriteString(string(defaultRegistryYAML))

	for _, overridePath := range env.UserRuleOverridePaths() {
		data, readErr := os.ReadFile(overridePath)
		if readErr != nil {
			continue
		}
		var custom *Registry
		if strings.HasSuffix(strings.ToLower(overridePath), ".json") {
			var parsed Registry
			if err := json.Unmarshal(data, &parsed); err != nil {
				return nil, "", fmt.Errorf("parse %s: %w", overridePath, err)
			}
			custom = &parsed
		} else {
			parsed, parseErr := ParseRegistryYAML(data)
			if parseErr != nil {
				return nil, "", fmt.Errorf("parse %s: %w", overridePath, parseErr)
			}
			custom = parsed
		}
		reg = mergeRegistries(reg, custom)
		raw.WriteString("\n# --- user overrides: " + overridePath + " ---\n")
		raw.Write(data)
	}
	return reg, raw.String(), nil
}

func mergeRegistries(base, override *Registry) *Registry {
	if override == nil || len(override.Apps) == 0 {
		return base
	}
	out := &Registry{Apps: append([]AppRule(nil), base.Apps...)}
	index := make(map[string]int, len(out.Apps))
	for i, app := range out.Apps {
		index[app.ID] = i
	}
	for _, custom := range override.Apps {
		if idx, exists := index[custom.ID]; exists {
			out.Apps[idx] = mergeAppRule(out.Apps[idx], custom)
		} else {
			index[custom.ID] = len(out.Apps)
			out.Apps = append(out.Apps, custom)
		}
	}
	return out
}

func mergeAppRule(base, custom AppRule) AppRule {
	if custom.Name != "" {
		base.Name = custom.Name
	}
	if custom.QuitAppName != "" {
		base.QuitAppName = custom.QuitAppName
	}
	base.ProcessPatterns = append(base.ProcessPatterns, custom.ProcessPatterns...)
	base.Tier1Caches = append(base.Tier1Caches, custom.Tier1Caches...)
	base.Tier2Sessions = append(base.Tier2Sessions, custom.Tier2Sessions...)
	base.Tier3Memory = append(base.Tier3Memory, custom.Tier3Memory...)
	base.Preserve = append(base.Preserve, custom.Preserve...)
	return base
}

// ParseRegistryYAML parses the declarative registry YAML schema without any
// external YAML library, keeping binary size small and offline builds clean.
func ParseRegistryYAML(data []byte) (*Registry, error) {
	reg := &Registry{}
	lines := strings.Split(strings.ReplaceAll(string(data), "\r\n", "\n"), "\n")

	var currentApp *AppRule
	var currentSection string
	var currentEntry *RuleEntry

	flushEntry := func() {
		if currentApp == nil || currentEntry == nil {
			return
		}
		if currentEntry.Path != "" {
			switch currentSection {
			case "tier1_caches":
				currentApp.Tier1Caches = append(currentApp.Tier1Caches, *currentEntry)
			case "tier2_sessions":
				currentApp.Tier2Sessions = append(currentApp.Tier2Sessions, *currentEntry)
			case "tier3_memory":
				currentApp.Tier3Memory = append(currentApp.Tier3Memory, *currentEntry)
			}
		}
		currentEntry = nil
	}

	flushApp := func() {
		flushEntry()
		if currentApp != nil && currentApp.ID != "" {
			reg.Apps = append(reg.Apps, *currentApp)
		}
		currentApp = nil
		currentSection = ""
	}

	for lineNo, rawLine := range lines {
		line := stripYAMLComment(rawLine)
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || trimmed == "apps:" {
			continue
		}
		indent := leadingSpaces(line)

		// New app item: "  - id: ..."
		if indent == 2 && strings.HasPrefix(trimmed, "- ") {
			flushApp()
			currentApp = &AppRule{}
			kv := strings.TrimSpace(strings.TrimPrefix(trimmed, "- "))
			if k, v, ok := splitYAMLKV(kv); ok {
				if err := setAppField(currentApp, k, v); err != nil {
					return nil, fmt.Errorf("line %d: %w", lineNo+1, err)
				}
			}
			continue
		}

		if currentApp == nil {
			continue
		}

		// App-level property or section header (indent 4).
		if indent == 4 && !strings.HasPrefix(trimmed, "- ") {
			flushEntry()
			k, v, ok := splitYAMLKV(trimmed)
			if !ok {
				return nil, fmt.Errorf("line %d: expected key: value, got %q", lineNo+1, trimmed)
			}
			switch k {
			case "process_patterns", "tier1_caches", "tier2_sessions", "tier3_memory", "preserve":
				currentSection = k
			default:
				currentSection = ""
				if err := setAppField(currentApp, k, v); err != nil {
					return nil, fmt.Errorf("line %d: %w", lineNo+1, err)
				}
			}
			continue
		}

		// List item inside a section (indent 6).
		if indent == 6 && strings.HasPrefix(trimmed, "- ") {
			item := strings.TrimSpace(strings.TrimPrefix(trimmed, "- "))
			switch currentSection {
			case "process_patterns":
				currentApp.ProcessPatterns = append(currentApp.ProcessPatterns, unquoteYAML(item))
			case "preserve":
				currentApp.Preserve = append(currentApp.Preserve, unquoteYAML(item))
			case "tier1_caches", "tier2_sessions", "tier3_memory":
				flushEntry()
				if k, v, ok := splitYAMLKV(item); ok {
					currentEntry = &RuleEntry{}
					if err := setRuleField(currentEntry, k, v); err != nil {
						return nil, fmt.Errorf("line %d: %w", lineNo+1, err)
					}
				} else {
					currentEntry = &RuleEntry{Path: unquoteYAML(item)}
				}
			}
			continue
		}

		// RuleEntry property continuation (indent >= 8).
		if indent >= 8 && currentEntry != nil {
			if k, v, ok := splitYAMLKV(trimmed); ok {
				if err := setRuleField(currentEntry, k, v); err != nil {
					return nil, fmt.Errorf("line %d: %w", lineNo+1, err)
				}
			}
		}
	}

	flushApp()
	return reg, nil
}

func leadingSpaces(s string) int {
	n := 0
	for n < len(s) && s[n] == ' ' {
		n++
	}
	return n
}

func stripYAMLComment(line string) string {
	inSingle, inDouble := false, false
	for i := 0; i < len(line); i++ {
		switch line[i] {
		case '\'':
			if !inDouble {
				inSingle = !inSingle
			}
		case '"':
			if !inSingle && (i == 0 || line[i-1] != '\\') {
				inDouble = !inDouble
			}
		case '#':
			if !inSingle && !inDouble && (i == 0 || line[i-1] == ' ' || line[i-1] == '\t') {
				return line[:i]
			}
		}
	}
	return line
}

func splitYAMLKV(s string) (string, string, bool) {
	idx := strings.IndexByte(s, ':')
	if idx <= 0 {
		return "", "", false
	}
	key := strings.TrimSpace(s[:idx])
	if strings.ContainsAny(key, " /\\{}") {
		return "", "", false
	}
	val := strings.TrimSpace(s[idx+1:])
	return key, val, true
}

func unquoteYAML(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 {
		if (s[0] == '"' && s[len(s)-1] == '"') || (s[0] == '\'' && s[len(s)-1] == '\'') {
			return s[1 : len(s)-1]
		}
	}
	return s
}

func parseYAMLStringList(v string) []string {
	v = strings.TrimSpace(v)
	v = strings.TrimPrefix(v, "[")
	v = strings.TrimSuffix(v, "]")
	if strings.TrimSpace(v) == "" {
		return nil
	}
	parts := strings.Split(v, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if s := unquoteYAML(p); s != "" {
			out = append(out, s)
		}
	}
	return out
}

func setAppField(app *AppRule, key, val string) error {
	switch key {
	case "id":
		app.ID = unquoteYAML(val)
	case "name":
		app.Name = unquoteYAML(val)
	case "quit_app_name":
		app.QuitAppName = unquoteYAML(val)
	default:
		return fmt.Errorf("unknown app field %q", key)
	}
	return nil
}

func setRuleField(entry *RuleEntry, key, val string) error {
	switch key {
	case "path":
		entry.Path = unquoteYAML(val)
	case "category":
		entry.Category = unquoteYAML(val)
	case "action":
		entry.Action = unquoteYAML(val)
	case "warning":
		entry.Warning = unquoteYAML(val)
	case "require_process_gone":
		entry.RequireProcessGone = unquoteYAML(val)
	case "os":
		entry.OS = parseYAMLStringList(val)
	case "exclude_subpath_names":
		entry.ExcludeSubpathNames = parseYAMLStringList(val)
	case "requires_unlocked":
		entry.RequiresUnlocked = unquoteYAML(val) == "true"
	case "dead_pid_socket":
		entry.DeadPIDSocket = unquoteYAML(val) == "true"
	case "skip_today_log":
		entry.SkipTodayLog = unquoteYAML(val) == "true"
	case "skip_active_conversation":
		entry.SkipActiveConv = unquoteYAML(val) == "true"
	case "protect_user_docs":
		entry.ProtectUserDocs = unquoteYAML(val) == "true"
	default:
		return fmt.Errorf("unknown rule field %q", key)
	}
	return nil
}

// RuleMatchesOS returns true when a rule applies to targetOS.
func RuleMatchesOS(rule RuleEntry, targetOS string) bool {
	if len(rule.OS) == 0 {
		return true
	}
	for _, o := range rule.OS {
		if strings.EqualFold(o, targetOS) {
			return true
		}
	}
	return false
}

// ExpandPathTemplate resolves OS variables (~, $APP_SUPPORT, $DARWIN_C, etc.)
// and expands shell-style {a,b} brace alternatives into concrete glob patterns.
func ExpandPathTemplate(tmpl string, env PathEnv) []string {
	expanded := expandVars(tmpl, env)
	if expanded == "" {
		return nil
	}
	variants := expandBraces(expanded)
	out := make([]string, 0, len(variants))
	seen := make(map[string]struct{}, len(variants))
	for _, v := range variants {
		v = filepath.FromSlash(v)
		// Preserve a trailing glob segment like "/*" while cleaning duplicated separators.
		cleaned := filepath.Clean(v)
		if _, dup := seen[cleaned]; !dup {
			seen[cleaned] = struct{}{}
			out = append(out, cleaned)
		}
	}
	return out
}

func expandVars(tmpl string, env PathEnv) string {
	s := tmpl
	if strings.HasPrefix(s, "~/") {
		if env.Home == "" {
			return ""
		}
		s = env.Home + s[1:]
	} else if s == "~" {
		return env.Home
	}

	replacements := []struct {
		token string
		value string
	}{
		{"$LOCAL_APP_DATA", env.LocalAppData},
		{"$APP_SUPPORT", env.AppSupport},
		{"$DARWIN_C", env.DarwinCacheDir},
		{"$DARWIN_T", env.DarwinTempDir},
		{"$DATA_DIR", env.DataDir},
		{"$STATE_DIR", env.StateDir},
		{"$SYS_TMP", env.SysTempDir},
		{"$HOME", env.Home},
	}

	for _, r := range replacements {
		if strings.Contains(s, r.token) {
			if r.value == "" {
				return ""
			}
			s = strings.ReplaceAll(s, r.token, filepath.ToSlash(r.value))
		}
	}
	return s
}

// expandBraces recursively expands {a,b,c} groups without external shells.
func expandBraces(pattern string) []string {
	openIdx := strings.IndexByte(pattern, '{')
	if openIdx == -1 {
		return []string{pattern}
	}
	depth := 0
	closeIdx := -1
	for i := openIdx; i < len(pattern); i++ {
		switch pattern[i] {
		case '{':
			depth++
		case '}':
			depth--
			if depth == 0 {
				closeIdx = i
			}
		}
		if closeIdx != -1 {
			break
		}
	}
	if closeIdx == -1 {
		return []string{pattern}
	}

	prefix := pattern[:openIdx]
	suffix := pattern[closeIdx+1:]
	inner := pattern[openIdx+1 : closeIdx]

	var parts []string
	start := 0
	depth = 0
	for i := 0; i < len(inner); i++ {
		switch inner[i] {
		case '{':
			depth++
		case '}':
			depth--
		case ',':
			if depth == 0 {
				parts = append(parts, inner[start:i])
				start = i + 1
			}
		}
	}
	parts = append(parts, inner[start:])

	var results []string
	for _, part := range parts {
		for _, rest := range expandBraces(suffix) {
			results = append(results, expandBraces(prefix+part+rest)...)
		}
	}
	return results
}
