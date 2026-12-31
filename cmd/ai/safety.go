package main

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// Global Never-Delete Allowlist filenames (case-insensitive basename checks).
// Credentials, tokens, configs, rules, and auth stores must never be deleted.
var neverDeleteExactNames = map[string]bool{
	"cookies":                 true,
	"cookies-journal":         true,
	"local storage":           true,
	"antigravity-oauth-token": true,
	"credential-user-scope":   true,
	".credentials.yaml":       true,
	"trae-jwt-token":          true,
	".claude.json":            true,
	"settings.json":           true,
	"settings.local.json":     true,
	"config.json":             true,
	"mcp_config.json":         true,
	"opencode.json":           true,
	"user_rules.md":           true,
	"preferences":             true,
	"auth.json":               true,
	"config.toml":             true,
	"app_storage.json":        true,
	"model.json":              true,
	"service.json":            true,
	"installed_plugins.json":  true,
	"known_marketplaces.json": true,
	"installed-plugins.json":  true,
	"skill-config.json":       true,
	"keybindings.json":        true,
	".workbuddy":              true,
	".workbuddy-key-fallback": true,
	".anonymous-user-id":      true,
}

// Global Never-Delete protected directory segments. Deleting these or anything
// inside them is refused unless an explicit replaceable-cache exception matches.
var neverDeleteDirNames = map[string]bool{
	"bin":            true,
	"plugin_bin":     true,
	"plugin_data":    true,
	"extensions":     true,
	"skills":         true,
	"commands":       true,
	"agents":         true,
	"hooks":          true,
	"mcps":           true,
	"dsh-runtimes":   true,
	"globalstorage":  true,
	"wasmttsengine":  true,
	"widevinecdm":    true,
	"builtin":        true,
	"builtin_skills": true,
	"tools":          true,
	"scripts":        true,
	"marketplaces":   true,
}

// Replaceable cache files inside a plugins/ directory that are safe in Tier 1.
var allowedPluginCacheNames = map[string]bool{
	"plugin-catalog-cache.json": true,
}

// User document and source-code extensions protected inside mixed folders
// such as ~/WorkBuddy.
var userDocumentExtensions = map[string]bool{
	".docx": true, ".doc": true, ".pdf": true, ".md": true,
	".xlsx": true, ".xls": true, ".pptx": true, ".ppt": true,
	".pages": true, ".numbers": true, ".key": true, ".rtf": true,
	".txt": true, ".csv": true,
	".go": true, ".rs": true, ".py": true, ".js": true, ".ts": true,
	".tsx": true, ".jsx": true, ".java": true, ".kt": true, ".swift": true,
	".c": true, ".cpp": true, ".h": true, ".hpp": true, ".cs": true,
	".rb": true, ".php": true, ".sh": true, ".sql": true, ".yaml": true,
	".yml": true, ".toml": true,
}

// Protected system socket and temp patterns that must never be touched.
var protectedTempPatterns = []string{
	".s.pgsql.",
	"mysql.sock",
	"mysqlx.sock",
	"com.apple.launchd.",
	"com.google.keystone",
	"powerlog",
	".vbox-",
	"cc-socks",
	"pnpm-store-operation-locks-",
}

// TCC-protected macOS folders never recursively walked during discovery.
var tccProtectedDirNames = map[string]bool{
	"Mail":             true,
	"Messages":         true,
	"Safari":           true,
	"Photos":           true,
	"Containers":       true,
	"Group Containers": true,
	"Mobile Documents": true,
	"CloudStorage":     true,
	"Keychains":        true,
	"Calendars":        true,
	"Contacts":         true,
}

// SafetyGuard enforces the 6 core safety rules across both CLI and MCP paths.
type SafetyGuard struct {
	Env        PathEnv
	IsPIDAlive func(pid int32) bool
}

// NewSafetyGuard creates a SafetyGuard wired to the host OS liveness check.
func NewSafetyGuard(env PathEnv) *SafetyGuard {
	return &SafetyGuard{
		Env:        env,
		IsPIDAlive: isProcessAlive,
	}
}

// CheckPath evaluates whether path is allowed to be deleted/truncated under
// tier and appPreserve patterns. Returns (allowed, reason).
func (g *SafetyGuard) CheckPath(targetPath string, tier Tier, appPreserve []string, protectDocs bool) (bool, string) {
	if strings.TrimSpace(targetPath) == "" {
		return false, "empty path"
	}
	if strings.ContainsRune(targetPath, 0) {
		return false, "invalid path"
	}
	// Reject uncleaned traversal segments in raw input.
	for _, part := range strings.Split(filepath.ToSlash(targetPath), "/") {
		if part == ".." {
			return false, "path traversal refused"
		}
	}

	cleaned := filepath.Clean(targetPath)
	slash := filepath.ToSlash(cleaned)
	lowerSlash := strings.ToLower(slash)

	// 1. Refuse critical OS roots and home root.
	if isCriticalSystemRoot(cleaned, g.Env) {
		return false, "protected system or home root"
	}

	// 2. Refuse TCC-protected macOS Library directories.
	if isTCCProtectedPath(cleaned, g.Env) {
		return false, "protected TCC user data directory"
	}

	// 3. Refuse top-level mixed user folder ~/WorkBuddy wholesale.
	if g.Env.Home != "" {
		workBuddyRoot := filepath.Clean(filepath.Join(g.Env.Home, "WorkBuddy"))
		if sameNormalizedPath(cleaned, workBuddyRoot) {
			return false, "protected user documents root (~/WorkBuddy)"
		}
	}

	// 4. Protected system sockets & root-owned temp entries.
	base := filepath.Base(cleaned)
	lowerBase := strings.ToLower(base)
	for _, pat := range protectedTempPatterns {
		if strings.Contains(lowerBase, pat) || strings.Contains(lowerSlash, "/"+pat) {
			return false, "protected system socket or lock"
		}
	}

	// Check filesystem metadata (without following symlinks) when present.
	if info, err := os.Lstat(cleaned); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			return false, "refusing to delete symlink target"
		}
		if g.isUnderTempRoot(cleaned) && isRootOwned(info) {
			return false, "root-owned temporary entry"
		}
		// Never delete arbitrary Unix domain sockets unless explicitly validated as dead PID socket.
		if info.Mode()&os.ModeSocket != 0 && !strings.HasPrefix(base, "zeb_def_ipc_") {
			return false, "active or unknown system socket"
		}
	}

	// 5. Strict Never-Delete Allowlist (Global).
	if reason := matchNeverDeleteAllowlist(cleaned, tier); reason != "" {
		return false, reason
	}

	// 6. User document protection inside mixed folders or when protectDocs is set.
	if protectDocs || g.isInsideWorkBuddy(cleaned) {
		if reason := checkUserDocumentProtection(cleaned, g.Env, tier); reason != "" {
			return false, reason
		}
	}

	// 7. Per-app declarative preserve patterns.
	for _, rawPat := range appPreserve {
		for _, expanded := range ExpandPathTemplate(rawPat, g.Env) {
			if matchPreservePattern(cleaned, expanded) {
				return false, "protected by app preserve allowlist"
			}
		}
	}

	return true, ""
}

// ValidateDeadPIDSocket enforces Section 3.3: PID-suffixed IPC sockets
// (e.g. zeb_def_ipc_<pid>) may be deleted ONLY when the PID no longer exists.
func (g *SafetyGuard) ValidateDeadPIDSocket(path string) (bool, string) {
	base := filepath.Base(path)
	const prefix = "zeb_def_ipc_"
	if !strings.HasPrefix(base, prefix) {
		return false, "not a PID-suffixed IPC socket"
	}
	pidStr := strings.TrimPrefix(base, prefix)
	pidVal, err := strconv.ParseInt(pidStr, 10, 32)
	if err != nil || pidVal <= 1 {
		return false, "invalid IPC socket PID"
	}
	aliveCheck := g.IsPIDAlive
	if aliveCheck == nil {
		aliveCheck = isProcessAlive
	}
	if aliveCheck(int32(pidVal)) {
		return false, "socket owner PID is still alive"
	}
	return true, ""
}

// IsTCCProtectedDir reports whether dirName under ~/Library should never be
// recursively crawled.
func IsTCCProtectedDir(dirName string) bool {
	return tccProtectedDirNames[dirName]
}

func isCriticalSystemRoot(cleaned string, env PathEnv) bool {
	slash := filepath.ToSlash(cleaned)
	if slash == "/" || slash == "." || slash == "" {
		return true
	}
	// Windows drive root like C:\, C:/, or C:
	if len(slash) <= 3 && (strings.HasSuffix(slash, ":/") || strings.HasSuffix(slash, ":")) {
		return true
	}
	for _, prefix := range []string{"/System", "/Library/Apple", "/usr", "/bin", "/sbin", "/etc", "/dev", "/proc", "/sys"} {
		if slash == prefix || strings.HasPrefix(slash, prefix+"/") {
			return true
		}
	}
	lower := strings.ToLower(slash)
	for _, winPrefix := range []string{"c:/windows", "c:/program files", "c:/program files (x86)"} {
		if lower == winPrefix || strings.HasPrefix(lower, winPrefix+"/") {
			return true
		}
	}
	if env.Home != "" {
		home := filepath.Clean(env.Home)
		if sameNormalizedPath(cleaned, home) {
			return true
		}
		for _, protectedHomeChild := range []string{
			filepath.Join(home, "Documents"),
			filepath.Join(home, "Desktop"),
			filepath.Join(home, "Downloads"),
			filepath.Join(home, "Pictures"),
			filepath.Join(home, "Movies"),
			filepath.Join(home, "Music"),
			filepath.Join(home, "Library"),
			filepath.Join(home, ".ssh"),
			filepath.Join(home, ".gnupg"),
			filepath.Join(home, ".aws"),
		} {
			if sameNormalizedPath(cleaned, protectedHomeChild) {
				return true
			}
		}
	}
	return false
}

func isTCCProtectedPath(cleaned string, env PathEnv) bool {
	if env.Home == "" {
		return false
	}
	libRoot := filepath.ToSlash(filepath.Clean(filepath.Join(env.Home, "Library")))
	slash := filepath.ToSlash(cleaned)
	if !strings.HasPrefix(slash, libRoot+"/") {
		return false
	}
	rel := strings.TrimPrefix(slash, libRoot+"/")
	firstSeg, _, _ := strings.Cut(rel, "/")
	return tccProtectedDirNames[firstSeg]
}

func matchNeverDeleteAllowlist(cleaned string, tier Tier) string {
	slash := filepath.ToSlash(cleaned)
	lowerSlash := strings.ToLower(slash)
	base := filepath.Base(cleaned)
	lowerBase := strings.ToLower(base)

	// Explicit replaceable plugin caches are allowed in Tier 1.
	if isReplaceablePluginCache(lowerSlash, lowerBase) {
		return ""
	}
	// Explicit Tier 1 Antigravity marketplace cache under ~/.gemini/*/cache/marketplaces/*.
	if strings.Contains(lowerSlash, "/cache/marketplaces/") {
		return ""
	}

	// Exact never-delete filenames or auth/config stores.
	if neverDeleteExactNames[lowerBase] {
		return "protected by never-delete allowlist (" + base + ")"
	}
	if strings.Contains(lowerBase, "antigravity-oauth-token") ||
		strings.Contains(lowerBase, "credential-user-scope") ||
		strings.Contains(lowerBase, "trae-jwt-token") {
		return "protected credential file"
	}

	// Preserve DeepSeek desktop runtime profiles/desktop/node_modules and ~/.dsh/profiles.
	if strings.Contains(lowerSlash, "/profiles/desktop/node_modules") ||
		strings.Contains(lowerSlash, "/.dsh/profiles") ||
		strings.Contains(lowerSlash, "/.dsh/dsh-runtimes") {
		return "protected runtime directory"
	}

	// Preserve ~/.gemini/config and ~/.config/opencode.
	if strings.Contains(lowerSlash, "/.gemini/config") ||
		strings.Contains(lowerSlash, "/.config/opencode") {
		return "protected configuration directory"
	}

	// Check each path segment against protected capability directories.
	segments := strings.Split(lowerSlash, "/")
	for i, seg := range segments {
		if seg == "" {
			continue
		}
		if seg == "plugins" {
			// plugins/ is protected except .tmp and replaceable catalog JSON caches
			// (which already returned early above).
			return "protected plugins directory"
		}
		if seg == "marketplaces" {
			// Already allowed /cache/marketplaces/ above; protect ~/.claude/plugins/marketplaces etc.
			return "protected marketplaces directory"
		}
		if neverDeleteDirNames[seg] {
			// Avoid false positive on system root "/bin" vs user capability "bin/".
			if i > 0 {
				return "protected capability directory (" + seg + ")"
			}
		}
		if seg == "local storage" || seg == "cookies" {
			return "protected browser/app auth storage"
		}
	}

	// Protect MEMORY.md unless Tier 3 was explicitly selected.
	if lowerBase == "memory.md" && tier < TierMemory {
		return "AI memory file protected below Tier 3"
	}

	return ""
}

func isReplaceablePluginCache(lowerSlash, lowerBase string) bool {
	if !strings.Contains(lowerSlash, "/plugins/") {
		return false
	}
	if strings.HasSuffix(lowerBase, ".tmp") {
		return true
	}
	if allowedPluginCacheNames[lowerBase] {
		return true
	}
	return strings.HasPrefix(lowerBase, "plugin-directory-cache-v2.json")
}

func (g *SafetyGuard) isUnderTempRoot(cleaned string) bool {
	for _, root := range []string{g.Env.SysTempDir, g.Env.DarwinTempDir, "/tmp", "/private/tmp"} {
		if root == "" {
			continue
		}
		r := filepath.ToSlash(filepath.Clean(root))
		s := filepath.ToSlash(cleaned)
		if strings.HasPrefix(s, r+"/") {
			return true
		}
	}
	return false
}

func (g *SafetyGuard) isInsideWorkBuddy(cleaned string) bool {
	if g.Env.Home == "" {
		return false
	}
	wb := filepath.ToSlash(filepath.Clean(filepath.Join(g.Env.Home, "WorkBuddy")))
	s := filepath.ToSlash(cleaned)
	return strings.HasPrefix(strings.ToLower(s), strings.ToLower(wb)+"/")
}

func checkUserDocumentProtection(cleaned string, env PathEnv, tier Tier) string {
	base := filepath.Base(cleaned)
	lowerBase := strings.ToLower(base)
	ext := strings.ToLower(filepath.Ext(base))

	// Allow Tier 3 memory markdown deletion only if explicitly in a memory directory.
	if ext == ".md" && tier >= TierMemory && strings.Contains(strings.ToLower(filepath.ToSlash(cleaned)), "/memory/") {
		return ""
	}
	if userDocumentExtensions[ext] {
		return "protected user document (" + ext + ")"
	}

	// Inside ~/WorkBuddy, ONLY explicit cache/backup patterns are permitted.
	if env.Home != "" {
		wb := filepath.ToSlash(filepath.Clean(filepath.Join(env.Home, "WorkBuddy")))
		s := filepath.ToSlash(cleaned)
		if strings.HasPrefix(strings.ToLower(s), strings.ToLower(wb)+"/") {
			if !strings.HasPrefix(lowerBase, "cache-backup-") &&
				!strings.HasPrefix(lowerBase, "tmp-") &&
				lowerBase != "ms-playwright" {
				return "protected WorkBuddy folder (only explicit cache-backup-* / ms-playwright / tmp-* allowed)"
			}
		}
	}

	// If target is a directory with protect_user_docs, refuse if it directly or
	// recursively contains user documents (bounded check).
	if info, err := os.Lstat(cleaned); err == nil && info.IsDir() {
		if dirContainsUserDocument(cleaned, 4) {
			return "directory contains protected user documents"
		}
	}

	return ""
}

func dirContainsUserDocument(dir string, maxDepth int) bool {
	if maxDepth <= 0 {
		return false
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return true // Fail closed on unreadable mixed folder.
	}
	for _, entry := range entries {
		if entry.Type()&os.ModeSymlink != 0 {
			continue
		}
		if entry.IsDir() {
			if dirContainsUserDocument(filepath.Join(dir, entry.Name()), maxDepth-1) {
				return true
			}
			continue
		}
		ext := strings.ToLower(filepath.Ext(entry.Name()))
		if userDocumentExtensions[ext] {
			return true
		}
	}
	return false
}

func matchPreservePattern(targetPath, pattern string) bool {
	t := filepath.ToSlash(filepath.Clean(targetPath))
	p := filepath.ToSlash(filepath.Clean(pattern))

	// Wildcard basename/substring patterns like "*antigravity-oauth-token*".
	if !strings.Contains(p, "/") {
		matched, err := filepath.Match(strings.ToLower(p), strings.ToLower(filepath.Base(t)))
		return err == nil && matched
	}

	// Recursive suffix "/**" matches the directory itself and everything underneath it.
	if strings.HasSuffix(p, "/**") {
		prefix := strings.TrimSuffix(p, "/**")
		lt, lp := strings.ToLower(t), strings.ToLower(prefix)
		if lt == lp || strings.HasPrefix(lt, lp+"/") {
			return true
		}
		// Support wildcard prefix segments like "~/.gemini/*/plugin_bin/**".
		if strings.ContainsAny(prefix, "*?[") {
			return matchWildcardPrefix(lt, lp)
		}
		return false
	}

	matched, err := filepath.Match(strings.ToLower(p), strings.ToLower(t))
	if err == nil && matched {
		return true
	}
	// Also protect descendants of an explicitly preserved path.
	return strings.HasPrefix(strings.ToLower(t), strings.ToLower(p)+"/")
}

func matchWildcardPrefix(targetSlash, prefixPattern string) bool {
	tSegs := strings.Split(targetSlash, "/")
	pSegs := strings.Split(prefixPattern, "/")
	if len(tSegs) < len(pSegs) {
		return false
	}
	for i := range pSegs {
		ok, err := filepath.Match(pSegs[i], tSegs[i])
		if err != nil || !ok {
			return false
		}
	}
	return true
}

func sameNormalizedPath(a, b string) bool {
	na := strings.TrimRight(filepath.ToSlash(filepath.Clean(a)), "/")
	nb := strings.TrimRight(filepath.ToSlash(filepath.Clean(b)), "/")
	return strings.EqualFold(na, nb)
}
