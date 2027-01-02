//go:build darwin

package main

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/unix"
	"golang.org/x/text/unicode/norm"
)

// Without Full Disk Access, opening another app's container or the Music, TV,
// Photos, or iMovie libraries asks tccd for consent and blocks until someone
// answers, naming the user's terminal. Match Mole Mac's ConsentFolderGate
// (I-543) and Mole CLI's container check (157296a6): match on the path alone
// so no stat, readdir, or du probe touches a closed library before access is
// granted.

const (
	systemTCCDatabasePath  = "/Library/Application Support/com.apple.TCC/TCC.db"
	consentRecheckInterval = 5 * time.Second
)

var (
	consentAppDataRoots = []string{
		"Library/Containers",
		"Library/Group Containers",
	}

	consentMediaLibraryRoots = []string{
		"Music/Music",
		"Movies/TV",
		"Library/Photos",
		"Library/Caches/com.apple.Music",
		"Pictures/Photos Library.photoslibrary",
	}

	// Basename-ambiguous roots under HOME where du -I cannot be used without
	// hiding open folders (such as ~/Music itself or ~/Projects/TV). Instead,
	// du expands their parent directory around the exact closed child.
	consentExpandedDuHomeRoots = []string{
		"Music/Music",
		"Movies/TV",
	}

	consentClosedLibrarySuffixes = []string{
		".photoslibrary",
		".imovielibrary",
	}

	// BSD du -I masks match with fnmatch(3) (case-sensitive) and skip matching
	// directories via FTS_SKIP before open(2).
	consentDuLibraryMasks = []string{
		"*.[pP][hH][oO][tT][oO][sS][lL][iI][bB][rR][aA][rR][yY]",
		"*.[iI][mM][oO][vV][iI][eE][lL][iI][bB][rR][aA][rR][yY]",
	}

	fullDiskAccessProbeFn = probeSystemFullDiskAccess

	consentSnapshotMu sync.Mutex
	consentCached     consentSnapshot
)

type consentSnapshot struct {
	checkedAt time.Time
	home      string
	envFDA    string
	hasEnvFDA bool
	gate      consentGate
}

type consentGate struct {
	granted         bool
	normHome        string
	normLibrary     string
	normLibCaches   string
	blockedFolders  []string
	expandedDuRoots []string
}

func probeSystemFullDiskAccess() bool {
	fd, err := openRetryingEINTR(systemTCCDatabasePath, unix.O_RDONLY|unix.O_CLOEXEC)
	if err != nil {
		return false
	}
	defer func() { _ = unix.Close(fd) }()

	var buf [1]byte
	for {
		_, readErr := unix.Read(fd, buf[:])
		if errors.Is(readErr, unix.EINTR) {
			continue
		}
		return readErr == nil
	}
}

func resolveFullDiskAccessGranted(envFDA string, hasEnvFDA bool) bool {
	if hasEnvFDA {
		trimmed := strings.TrimSpace(envFDA)
		if trimmed != "" {
			return trimmed == "1"
		}
	}
	return fullDiskAccessProbeFn()
}

func currentConsentGate() consentGate {
	home := os.Getenv("HOME")
	envFDA, hasEnvFDA := os.LookupEnv("MOLE_HAS_FDA")
	now := time.Now()

	consentSnapshotMu.Lock()
	if !consentCached.checkedAt.IsZero() &&
		consentCached.home == home &&
		consentCached.envFDA == envFDA &&
		consentCached.hasEnvFDA == hasEnvFDA &&
		now.Sub(consentCached.checkedAt) >= 0 &&
		now.Sub(consentCached.checkedAt) < consentRecheckInterval {
		gate := consentCached.gate
		consentSnapshotMu.Unlock()
		return gate
	}
	consentSnapshotMu.Unlock()

	granted := resolveFullDiskAccessGranted(envFDA, hasEnvFDA)
	gate := newConsentGate(home, granted)

	consentSnapshotMu.Lock()
	consentCached = consentSnapshot{
		checkedAt: now,
		home:      home,
		envFDA:    envFDA,
		hasEnvFDA: hasEnvFDA,
		gate:      gate,
	}
	consentSnapshotMu.Unlock()
	return gate
}

func newConsentGate(home string, granted bool) consentGate {
	if granted {
		return consentGate{granted: true}
	}

	gate := consentGate{granted: false}
	if strings.TrimSpace(home) == "" {
		return gate
	}

	normHome := normalizeConsentPath(home)
	if normHome == "" || normHome == "/" {
		return gate
	}

	gate.normHome = normHome
	gate.normLibrary = normHome + "/library"
	gate.normLibCaches = normHome + "/library/caches"

	allRoots := make([]string, 0, len(consentAppDataRoots)+len(consentMediaLibraryRoots))
	allRoots = append(allRoots, consentAppDataRoots...)
	allRoots = append(allRoots, consentMediaLibraryRoots...)
	seen := make(map[string]bool, len(allRoots))
	for _, rel := range allRoots {
		full := normalizeConsentPath(filepath.Join(home, filepath.FromSlash(rel)))
		if full != "" && !seen[full] {
			seen[full] = true
			gate.blockedFolders = append(gate.blockedFolders, full)
		}
	}

	for _, rel := range consentExpandedDuHomeRoots {
		full := normalizeConsentPath(filepath.Join(home, filepath.FromSlash(rel)))
		if full != "" {
			gate.expandedDuRoots = append(gate.expandedDuRoots, full)
		}
	}
	return gate
}

// normalizeConsentPath folds Unicode to NFC, cleans lexical segments, collapses
// Darwin's /private/{var,tmp,etc} firmlinks/symlinks without touching disk, and
// lowercases for APFS case-insensitive comparison.
func normalizeConsentPath(path string) string {
	if path == "" {
		return ""
	}
	cleaned := filepath.Clean(norm.NFC.String(path))
	for _, link := range []string{"/var", "/tmp", "/etc"} {
		priv := "/private" + link
		if cleaned == priv {
			cleaned = link
			break
		}
		if strings.HasPrefix(cleaned, priv+"/") {
			cleaned = link + cleaned[len(priv):]
			break
		}
	}
	return strings.ToLower(cleaned)
}

func isInsideClosedLibraryNormalized(normPath string) bool {
	for _, suffix := range consentClosedLibrarySuffixes {
		if strings.HasSuffix(normPath, suffix) || strings.Contains(normPath, suffix+"/") {
			return true
		}
	}
	return false
}

func pathEqualsOrWithinNormalized(normPath, normRoot string) bool {
	if normRoot == "" {
		return false
	}
	if normRoot == "/" {
		return strings.HasPrefix(normPath, "/")
	}
	return normPath == normRoot || strings.HasPrefix(normPath, normRoot+"/")
}

func (g consentGate) isBlocked(path string) bool {
	if g.granted || path == "" {
		return false
	}
	normPath := normalizeConsentPath(path)
	if normPath == "" {
		return false
	}
	if isInsideClosedLibraryNormalized(normPath) {
		return true
	}
	for _, folder := range g.blockedFolders {
		if pathEqualsOrWithinNormalized(normPath, folder) {
			return true
		}
	}
	return false
}

// reachesBlocked reports whether walking path would enter a blocked folder:
// path is blocked itself, lies inside a blocked folder, or is an ancestor of
// one of the home-rooted blocked folders.
func (g consentGate) reachesBlocked(path string) bool {
	if g.granted || path == "" {
		return false
	}
	if g.isBlocked(path) {
		return true
	}
	normPath := normalizeConsentPath(path)
	if normPath == "" {
		return false
	}
	prefix := normPath
	if prefix != "/" {
		prefix += "/"
	}
	for _, folder := range g.blockedFolders {
		if strings.HasPrefix(folder, prefix) {
			return true
		}
	}
	return false
}

// hasExpandedDuDescendant reports whether path is a strict ancestor of a closed
// media folder whose basename is too generic for `du -I` (~/Music/Music or
// ~/Movies/TV).
func (g consentGate) hasExpandedDuDescendant(path string) bool {
	if g.granted || path == "" || len(g.expandedDuRoots) == 0 {
		return false
	}
	normPath := normalizeConsentPath(path)
	if normPath == "" {
		return false
	}
	prefix := normPath
	if prefix != "/" {
		prefix += "/"
	}
	for _, root := range g.expandedDuRoots {
		if strings.HasPrefix(root, prefix) {
			return true
		}
	}
	return false
}

// duIgnoreNamesForTargets merges BSD `du -I` masks needed to keep closed
// libraries and containers out of a du traversal when Full Disk Access is not
// granted.
func (g consentGate) duIgnoreNamesForTargets(targets, baseIgnores []string) []string {
	if g.granted {
		return baseIgnores
	}

	out := slices.Clone(baseIgnores)
	appendUnique := func(names ...string) {
		for _, name := range names {
			if !slices.Contains(out, name) {
				out = append(out, name)
			}
		}
	}

	appendUnique(consentDuLibraryMasks...)

	if g.normLibrary == "" {
		return out
	}

	reachesLibrary := false
	reachesLibCaches := false
	for _, target := range targets {
		normTarget := normalizeConsentPath(target)
		if normTarget == "" {
			continue
		}
		if pathEqualsOrWithinNormalized(g.normLibrary, normTarget) {
			reachesLibrary = true
			reachesLibCaches = true
			break
		}
		if pathEqualsOrWithinNormalized(g.normLibCaches, normTarget) || pathEqualsOrWithinNormalized(normTarget, g.normLibCaches) {
			reachesLibCaches = true
		}
	}

	if reachesLibrary {
		appendUnique("Containers", "Group Containers", "Photos", "com.apple.Music")
	} else if reachesLibCaches {
		appendUnique("com.apple.Music")
	}
	return out
}
