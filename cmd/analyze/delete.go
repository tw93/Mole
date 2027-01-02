//go:build darwin

package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	tea "charm.land/bubbletea/v2"
	"golang.org/x/sys/unix"
)

const trashTimeout = 30 * time.Second

// trashBinary is Apple's own trash(8). It moves paths to the user Trash without
// involving Finder, which is what makes deletion work over SSH: the Finder
// AppleScript path raises a dialog on the physical machine that a remote user
// cannot answer, so the delete only ever times out (discussion #474).
//
// Invoked by absolute path rather than a PATH lookup so a "trash" shadowed
// earlier in the user's PATH can never receive a delete request. Arguments are
// always absolute paths, so no "--" separator is needed; passing one would make
// trash(8) report a missing file named "--" and exit non-zero even though it
// still trashed the real target, which would trigger a duplicate delete via the
// Finder fallback.
const trashBinary = "/usr/bin/trash"

func deletePathCmd(path string, counter *int64, audit *deleteAudit) tea.Cmd {
	return func() tea.Msg {
		audit.begin()
		count, err := trashPathWithProgress(path, counter)
		audit.record(path, err)
		audit.end()
		return deleteProgressMsg{
			done:       true,
			err:        err,
			count:      count,
			path:       path,
			logWarning: audit.warning(),
		}
	}
}

// deleteMultiplePathsCmd moves paths to Trash and aggregates results.
func deleteMultiplePathsCmd(paths []string, counter *int64, audit *deleteAudit) tea.Cmd {
	return func() tea.Msg {
		var totalCount int64
		var errors []string
		var removedPaths []string
		audit.begin()

		// Process deeper paths first to avoid parent/child conflicts.
		pathsToDelete := append([]string(nil), paths...)
		sort.Slice(pathsToDelete, func(i, j int) bool {
			return strings.Count(pathsToDelete[i], string(filepath.Separator)) > strings.Count(pathsToDelete[j], string(filepath.Separator))
		})

		for _, path := range pathsToDelete {
			count, err := trashPathWithProgress(path, counter)
			audit.record(path, err)
			totalCount += count
			if err != nil {
				if os.IsNotExist(err) {
					removedPaths = append(removedPaths, path)
					continue
				}
				errors = append(errors, err.Error())
				continue
			}
			removedPaths = append(removedPaths, path)
		}

		var resultErr error
		if len(errors) > 0 {
			resultErr = &multiDeleteError{errors: errors}
		}
		audit.end()

		return deleteProgressMsg{
			done:         true,
			err:          resultErr,
			count:        totalCount,
			path:         "",
			removedPaths: removedPaths,
			logWarning:   audit.warning(),
		}
	}
}

// multiDeleteError holds multiple deletion errors.
type multiDeleteError struct {
	errors []string
}

func (e *multiDeleteError) Error() string {
	if len(e.errors) == 1 {
		return e.errors[0]
	}
	return strings.Join(e.errors[:min(3, len(e.errors))], "; ")
}

// trashPathWithProgress moves one selected path to Trash and reports completion.
func trashPathWithProgress(root string, counter *int64) (int64, error) {
	// Verify path exists (use Lstat to handle broken symlinks).
	_, err := os.Lstat(root)
	if err != nil {
		return 0, err
	}

	// Trash moves one selected path as a unit. Recursively counting every file
	// first made large directory deletes appear hung before the move began.
	const count int64 = 1

	// Move through a headless Trash route, with Finder as the last compatibility fallback.
	if err := moveToTrash(root); err != nil {
		return 0, err
	}
	if counter != nil {
		atomic.AddInt64(counter, count)
	}

	return count, nil
}

// moveToTrash moves a file/directory to the user Trash. macOS 15+ ships
// trash(8); older supported systems use an atomic, no-overwrite move into the
// correct per-volume Trash. Finder is only the final compatibility fallback.
func moveToTrash(path string) error {
	// Validate raw input before Abs resolves ".." components away.
	if err := validateTrashTarget(path); err != nil {
		return err
	}

	absPath, err := filepath.Abs(path)
	if err != nil {
		return fmt.Errorf("failed to resolve path: %w", err)
	}

	// Validate resolved path as well (defense-in-depth).
	if err := validateTrashTarget(absPath); err != nil {
		return err
	}

	if trashErr := moveToTrashViaBinary(absPath); trashErr == nil {
		return nil
	}
	if filesystemErr := moveToTrashViaFilesystem(absPath); filesystemErr == nil {
		return nil
	}

	return moveToTrashViaFinder(absPath)
}

// moveToTrashViaBinary moves absPath to Trash using trash(8). Returns an error
// when the binary is missing so callers fall back to Finder.
func moveToTrashViaBinary(absPath string) error {
	if _, err := os.Stat(trashBinary); err != nil {
		return err
	}

	ctx, cancel := context.WithTimeout(context.Background(), trashTimeout)
	defer cancel()

	cmd := exec.CommandContext(ctx, trashBinary, absPath)
	output, err := cmd.CombinedOutput()
	if err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			return fmt.Errorf("timeout moving to Trash")
		}
		return fmt.Errorf("failed to move to Trash: %s", strings.TrimSpace(string(output)))
	}

	return nil
}

// moveToTrashViaFilesystem provides a headless path for macOS versions before
// trash(8). It uses renameatx_np(RENAME_EXCL), so a concurrent name collision
// can never overwrite an existing Trash item.
func moveToTrashViaFilesystem(absPath string) error {
	trashDir, err := trashDirectoryForPath(absPath)
	if err != nil {
		return err
	}

	base := filepath.Base(absPath)
	if base == "." || base == string(filepath.Separator) || base == "" {
		return fmt.Errorf("invalid Trash item name")
	}

	stamp := time.Now().UnixNano()
	for attempt := range 100 {
		name := base
		if attempt > 0 {
			name = fmt.Sprintf("%s.%d.%d.%d", base, stamp, os.Getpid(), attempt)
		}
		dest := filepath.Join(trashDir, name)
		err = unix.RenameatxNp(unix.AT_FDCWD, absPath, unix.AT_FDCWD, dest, unix.RENAME_EXCL)
		if err == nil {
			return nil
		}
		if err != syscall.EEXIST {
			return fmt.Errorf("failed to move to Trash: %w", err)
		}
	}

	return fmt.Errorf("failed to choose unique Trash destination for %s", absPath)
}

func trashDirectoryForPath(absPath string) (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("failed to resolve home directory: %w", err)
	}

	// A rename moves the link itself. Statfs follows its target, which may
	// be missing or on a different volume. Keep mount points on their own volume.
	info, err := os.Lstat(absPath)
	if err != nil {
		return "", fmt.Errorf("failed to inspect Trash item: %w", err)
	}
	if info.Mode()&os.ModeSymlink != 0 {
		absPath = filepath.Dir(absPath)
	}

	var pathFS, homeFS unix.Statfs_t
	if err := unix.Statfs(absPath, &pathFS); err != nil {
		return "", fmt.Errorf("failed to inspect target volume: %w", err)
	}
	if err := unix.Statfs(home, &homeFS); err != nil {
		return "", fmt.Errorf("failed to inspect home volume: %w", err)
	}

	if pathFS.Fsid == homeFS.Fsid {
		trashDir := filepath.Join(home, ".Trash")
		if err := ensureOwnedTrashDirectory(trashDir, true); err != nil {
			return "", err
		}
		return trashDir, nil
	}

	mountPoint := strings.TrimRight(string(pathFS.Mntonname[:]), "\x00")
	if mountPoint == "" {
		return "", fmt.Errorf("target volume has no mount point")
	}
	trashRoot := filepath.Join(mountPoint, ".Trashes")
	rootInfo, err := os.Lstat(trashRoot)
	if err != nil {
		return "", fmt.Errorf("volume Trash is unavailable: %w", err)
	}
	if rootInfo.Mode()&os.ModeSymlink != 0 || !rootInfo.IsDir() {
		return "", fmt.Errorf("volume Trash is not a normal directory")
	}

	trashDir := filepath.Join(trashRoot, fmt.Sprintf("%d", os.Getuid()))
	if err := ensureOwnedTrashDirectory(trashDir, true); err != nil {
		return "", err
	}
	return trashDir, nil
}

func ensureOwnedTrashDirectory(path string, create bool) error {
	info, err := os.Lstat(path)
	if os.IsNotExist(err) && create {
		if err := os.Mkdir(path, 0o700); err != nil {
			return fmt.Errorf("failed to create Trash directory: %w", err)
		}
		info, err = os.Lstat(path)
	}
	if err != nil {
		return fmt.Errorf("failed to inspect Trash directory: %w", err)
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return fmt.Errorf("trash path is not a normal directory")
	}

	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || stat.Uid != uint32(os.Getuid()) {
		return fmt.Errorf("trash directory is not owned by the current user")
	}
	if info.Mode().Perm()&0o022 != 0 {
		return fmt.Errorf("trash directory is writable by another user")
	}
	return nil
}

// moveToTrashViaFinder remains as a last fallback for unusual volume layouts.
func moveToTrashViaFinder(absPath string) error {
	// Escape path for AppleScript (handle quotes and backslashes).
	escapedPath := strings.ReplaceAll(absPath, "\\", "\\\\")
	escapedPath = strings.ReplaceAll(escapedPath, "\"", "\\\"")

	script := fmt.Sprintf(`tell application "Finder" to delete POSIX file "%s"`, escapedPath)

	ctx, cancel := context.WithTimeout(context.Background(), trashTimeout)
	defer cancel()

	cmd := exec.CommandContext(ctx, "/usr/bin/osascript", "-e", script)
	output, err := cmd.CombinedOutput()
	if err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			return fmt.Errorf("timeout moving to Trash")
		}
		return fmt.Errorf("failed to move to Trash: %s", strings.TrimSpace(string(output)))
	}

	return nil
}

func validateTrashTarget(path string) error {
	if err := validatePath(path); err != nil {
		return err
	}
	if isProtectedAnalyzeDeletePath(path) {
		return fmt.Errorf("protected path cannot be deleted: %s", path)
	}
	if resolvedPath, err := filepath.EvalSymlinks(path); err == nil && isProtectedAnalyzeDeletePath(resolvedPath) {
		return fmt.Errorf("protected path cannot be deleted: %s", path)
	}
	if isMountPointPath(path) {
		return fmt.Errorf("mount point cannot be deleted: %s", path)
	}
	return nil
}

// isMountPointPath reports whether path is itself where a volume is mounted, as
// a row of `mo analyze /Volumes` is. macOS refuses to trash one, after which the
// Finder fallback would act on the whole volume. Comparing the items, not their
// names, covers every spelling; a link to a volume is its own item and stays
// deletable.
func isMountPointPath(path string) bool {
	var fs unix.Statfs_t
	if err := unix.Statfs(path, &fs); err != nil {
		return false
	}
	item, err := os.Lstat(filepath.Clean(path))
	if err != nil {
		return false
	}
	mount, err := os.Lstat(unix.ByteSliceToString(fs.Mntonname[:]))
	return err == nil && os.SameFile(item, mount)
}

func isProtectedAnalyzeDeletePath(path string) bool {
	if path == "" {
		return false
	}

	cleanPath := filepath.Clean(path)

	// EDR / Darwin-cache protection is based on the absolute path and does not
	// depend on HOME, so check it first: an unset HOME must not let a Falcon
	// cache slip through (e.g. `env -u HOME mo analyze`).
	if isEndpointSecurityCachePath(cleanPath) {
		return true
	}
	if isCriticalAnalyzeDeletePath(cleanPath) {
		return true
	}
	if isSessionSocketFolderPath(cleanPath) || isTempSocketPath(cleanPath) {
		return true
	}
	if isLibraryHeadFolder(cleanPath, "/Library") {
		return true
	}

	homeRoots := protectedAnalyzeHomeRoots()
	if len(homeRoots) == 0 {
		return false
	}

	for _, homeRoot := range homeRoots {
		if cleanPath == homeRoot || isSameExistingPath(cleanPath, homeRoot) {
			return true
		}
		if isAnalyzeHeadHomeFolder(cleanPath, homeRoot) ||
			isLibraryHeadFolder(cleanPath, filepath.Join(homeRoot, "Library")) {
			return true
		}

		dockerDesktopState := filepath.Join(homeRoot, "Library", "Containers", "com.docker.docker")
		if cleanPath == dockerDesktopState || strings.HasPrefix(cleanPath, dockerDesktopState+string(filepath.Separator)) {
			return true
		}
		if isPathWithinExistingRoot(cleanPath, dockerDesktopState) ||
			containsProtectedRoot(cleanPath, dockerDesktopState) {
			return true
		}

		orbstackState := filepath.Join(homeRoot, ".orbstack")
		if cleanPath == orbstackState || strings.HasPrefix(cleanPath, orbstackState+string(filepath.Separator)) {
			return true
		}
		if isPathWithinExistingRoot(cleanPath, orbstackState) ||
			containsProtectedRoot(cleanPath, orbstackState) {
			return true
		}

		if isICloudStructuralPath(cleanPath, homeRoot) {
			return true
		}

		groupContainers := filepath.Join(homeRoot, "Library", "Group Containers")
		if entries, err := os.ReadDir(groupContainers); err == nil {
			for _, entry := range entries {
				if !strings.HasSuffix(strings.ToLower(entry.Name()), "dev.orbstack") {
					continue
				}
				stateRoot := filepath.Join(groupContainers, entry.Name())
				if isPathWithinExistingRoot(cleanPath, stateRoot) ||
					containsProtectedRoot(cleanPath, stateRoot) {
					return true
				}
			}
		}

		rel, err := filepath.Rel(strings.ToLower(groupContainers), strings.ToLower(cleanPath))
		if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
			continue
		}

		containerName := rel
		if idx := strings.Index(containerName, string(filepath.Separator)); idx >= 0 {
			containerName = containerName[:idx]
		}
		if strings.HasSuffix(strings.ToLower(containerName), "dev.orbstack") {
			return true
		}
	}
	return false
}

func isCriticalAnalyzeDeletePath(path string) bool {
	criticalRoots := []string{
		"/",
		"/Applications",
		"/Applications/Finder.app",
		"/Applications/Safari.app",
		"/Library",
		"/Library/Apple",
		"/Library/Application Support",
		"/Library/Extensions",
		"/Library/Keychains",
		"/System",
		"/Users",
		"/Volumes",
		"/Network",
		"/cores",
		"/dev",
		"/etc",
		"/home",
		"/net",
		"/tmp",
		"/var",
		"/private",
		"/private/etc",
		"/private/tmp",
		"/private/var",
		"/private/var/audit",
		"/private/var/db",
		"/private/var/root",
		"/private/var/tmp",
		"/private/var/folders",
		"/bin",
		"/sbin",
		"/usr",
		"/opt",
		"/opt/homebrew",
	}
	for _, root := range criticalRoots {
		if path == root || isSameExistingPath(path, root) {
			return true
		}
	}

	// A child directly under /Users is another account's home root, not an
	// ordinary directory. Protect every account root while keeping its
	// descendants available to the owning user.
	if isDirectChildOfExistingRoot(path, "/Users") {
		return true
	}

	// These system-owned trees are never an Analyze cleanup surface, even when
	// a caller starts inside one instead of selecting its top-level row.
	protectedTrees := []string{
		"/System",
		"/bin",
		"/sbin",
		"/usr",
		"/private/etc",
		"/private/var/audit",
		"/private/var/db",
		"/private/var/root",
		"/Library/Apple",
		"/Library/Extensions",
		"/Library/Keychains",
		"/Applications/Finder.app",
		"/Applications/Safari.app",
		"/dev",
	}
	for _, root := range protectedTrees {
		if strings.HasPrefix(path, root+string(filepath.Separator)) ||
			isPathWithinExistingRoot(path, root) {
			return true
		}
	}
	return false
}

// isSessionSocketFolderPath reports a folder in the temp directory that holds
// a login session's sockets, or anything inside one: launchd's listeners
// (SSH_AUTH_SOCK points into a com.apple.launchd.* folder), tmux's server
// socket, a hand-started ssh-agent's folder and X11's. Moved to the Trash,
// ssh-agent and tmux stay unreachable until the next login, and the folder
// holds nothing to reclaim. The rest of the temp directory stays the user's
// pick. Mole Mac refuses the launchd, tmux and X11 folders the same way.
// The parent is /private/tmp or the user's $TMPDIR (where ssh-agent puts its
// folder when TMPDIR is set), matched by name and by identity, so /tmp, a
// different letter case and a link to either are caught too.
func isSessionSocketFolderPath(path string) bool {
	tempRoots, tempInfos := sessionTempRoots()
	for current := filepath.Clean(path); ; current = filepath.Dir(current) {
		parent := filepath.Dir(current)
		if parent == current {
			return false
		}
		if isSessionSocketFolderName(filepath.Base(current)) && isTempDir(parent, tempRoots, tempInfos) {
			return true
		}
	}
}

// sessionTempRoots names /private/tmp, /tmp and a sane $TMPDIR, plus the
// identities a parent reached by another spelling is compared against.
func sessionTempRoots() ([]string, []os.FileInfo) {
	tempRoots := []string{"/private/tmp", "/tmp"}
	identityRoots := []string{"/private/tmp"}
	if userTemp, ok := sessionUserTempDir(); ok {
		tempRoots = append(tempRoots, userTemp)
		identityRoots = append(identityRoots, userTemp)
	}
	var tempInfos []os.FileInfo
	for _, root := range identityRoots {
		if info, err := os.Stat(root); err == nil {
			tempInfos = append(tempInfos, info)
		}
	}
	return tempRoots, tempInfos
}

// tempSocketEntryLimit bounds the listing of one temp folder.
const tempSocketEntryLimit = 4096

// isTempSocketPath reports any socket in the temp directory, and any direct
// child folder of it whose own entries include a socket: ssh-agent's
// ssh-XXXX/agent.<pid>, zellij's, PostgreSQL's .s.PGSQL.5432, MySQL's. Moving
// one breaks the session or the database connection and frees nothing. The
// type is read with lstat, so a link to a socket is not one, and the listing
// opens the folder without following a link, stops at the first socket or
// after tempSocketEntryLimit entries, and an unreadable folder answers false,
// leaving the name rule of isSessionSocketFolderPath. Mole Mac I-308.
func isTempSocketPath(path string) bool {
	tempRoots, tempInfos := sessionTempRoots()
	cleanPath := filepath.Clean(path)
	for current := cleanPath; ; current = filepath.Dir(current) {
		parent := filepath.Dir(current)
		if parent == current {
			return false
		}
		if !isTempDir(parent, tempRoots, tempInfos) {
			continue
		}
		if info, err := os.Lstat(cleanPath); err == nil && info.Mode()&os.ModeSocket != 0 {
			return true
		}
		return current == cleanPath && directoryHoldsSocket(cleanPath)
	}
}

func directoryHoldsSocket(path string) bool {
	fd, err := openRetryingEINTR(path, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC)
	if err != nil {
		return false
	}
	dir := os.NewFile(uintptr(fd), path)
	defer func() { _ = dir.Close() }()
	seen := 0
	for seen < tempSocketEntryLimit {
		entries, err := dir.ReadDir(256)
		for _, entry := range entries {
			if entry.Type()&os.ModeSocket != 0 {
				return true
			}
			seen++
			if seen >= tempSocketEntryLimit {
				return false
			}
		}
		if err != nil || len(entries) == 0 {
			return false
		}
	}
	return false
}

// sessionUserTempDir is $TMPDIR when it can be a temp directory: absolute, not
// / and not a home folder, so a TMPDIR pointed at $HOME does not turn the
// user's own ssh-* or tmux-* folders into refused ones.
func sessionUserTempDir() (string, bool) {
	dir := filepath.Clean(os.TempDir())
	if !filepath.IsAbs(dir) || dir == "/" {
		return "", false
	}
	for _, home := range protectedAnalyzeHomeRoots() {
		if dir == home || isSameExistingPath(dir, home) {
			return "", false
		}
	}
	return dir, true
}

func isTempDir(dir string, roots []string, infos []os.FileInfo) bool {
	for _, root := range roots {
		if strings.EqualFold(dir, root) {
			return true
		}
	}
	if len(infos) == 0 {
		return false
	}
	dirInfo, err := os.Stat(dir)
	if err != nil {
		return false
	}
	for _, info := range infos {
		if os.SameFile(dirInfo, info) {
			return true
		}
	}
	return false
}

// isSessionSocketFolderName matches the names the owners actually create:
// tmux-<uid>, ssh- plus 10 or 12 random letters and digits (OpenSSH's
// mkdtemp template, older and current) and launchd's
// com.apple.launchd.<random>, so a tmux-3.5a source tree stays movable.
func isSessionSocketFolderName(name string) bool {
	lower := strings.ToLower(name)
	switch {
	case lower == ".x11-unix":
		return true
	case strings.HasPrefix(lower, "com.apple.launchd.") && len(lower) > len("com.apple.launchd."):
		return true
	case strings.HasPrefix(lower, "tmux-"):
		return isAllDigits(lower[len("tmux-"):])
	case strings.HasPrefix(lower, "ssh-"):
		rest := lower[len("ssh-"):]
		return (len(rest) == 10 || len(rest) == 12) && isAllAlnum(rest)
	}
	return false
}

func isAllDigits(s string) bool {
	if s == "" {
		return false
	}
	for _, r := range s {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

func isAllAlnum(s string) bool {
	for _, r := range s {
		if (r < '0' || r > '9') && (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') {
			return false
		}
	}
	return s != ""
}

// analyzeHeadHomeFolders are the folders macOS creates in a home and relies
// on. Moving one whole breaks every app that keeps state there, so analyze
// refuses the folder itself and keeps what is inside it deletable, the same
// head-of-the-tree rule as Mole Mac's canTrashFromAnalyze.
var analyzeHeadHomeFolders = []string{"Library", "Documents", "Desktop", "Downloads", "Pictures", "Movies", "Music"}

func isAnalyzeHeadHomeFolder(path, homeRoot string) bool {
	for _, name := range analyzeHeadHomeFolders {
		folder := filepath.Join(homeRoot, name)
		// APFS is case-insensitive by default, so ~/documents names the same folder.
		if strings.EqualFold(path, folder) || isSameExistingPath(path, folder) {
			return true
		}
	}
	return false
}

// isLibraryHeadFolder reports a direct child of a Library folder (Caches,
// Preferences, Application Support): analyze offers what is inside instead.
func isLibraryHeadFolder(path, library string) bool {
	parent := filepath.Dir(path)
	if parent == path {
		return false
	}
	return strings.EqualFold(parent, library) || isDirectChildOfExistingRoot(path, library)
}

// isICloudStructuralPath reports iCloud Drive's own folders: Mobile Documents,
// each app container in it (com~apple~CloudDocs is iCloud Drive itself) and a
// container's Documents folder. Trashing one of them removes that whole store
// from every device signed in to the account. Files and folders inside them
// stay the user's to remove, as Mole Mac's Analyze allows inside an app's
// Documents.
func isICloudStructuralPath(path, homeRoot string) bool {
	mobileDocuments := filepath.Join(homeRoot, "Library", "Mobile Documents")
	// A recursive move of an existing ancestor includes the same protected
	// stores. Keep absent-state Library folders eligible, as with runtimes.
	if containsProtectedRoot(path, mobileDocuments) {
		return true
	}
	// These are directory boundaries, not reserved names for ordinary files.
	// Unknown metadata keeps the conservative lexical/identity policy below.
	if info, err := os.Stat(path); err == nil && !info.IsDir() {
		return false
	}
	rel, err := filepath.Rel(strings.ToLower(mobileDocuments), strings.ToLower(path))
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return isICloudStructuralByIdentity(path, mobileDocuments)
	}
	if rel == "." {
		return true
	}
	parts := strings.Split(rel, string(filepath.Separator))
	switch len(parts) {
	case 1:
		return true
	case 2:
		return parts[1] == "documents"
	}
	return false
}

// isICloudStructuralByIdentity applies the same depth rule when the path names
// Mobile Documents another way (/System/Volumes/Data/Users/..., a symlinked
// parent): it compares the path and its two parents with the real folder by
// file identity.
func isICloudStructuralByIdentity(path, mobileDocuments string) bool {
	if _, err := os.Stat(mobileDocuments); err != nil {
		return false
	}
	if isSameExistingPath(path, mobileDocuments) {
		return true
	}
	parent := filepath.Dir(path)
	if isSameExistingPath(parent, mobileDocuments) {
		return true
	}
	return strings.EqualFold(filepath.Base(path), "Documents") &&
		isSameExistingPath(filepath.Dir(parent), mobileDocuments)
}

func protectedAnalyzeHomeRoots() []string {
	var homeRoots []string
	seenHomeRoots := make(map[string]bool)
	addHomeRoot := func(home string) {
		if home == "" {
			return
		}
		cleanHome := filepath.Clean(home)
		if !seenHomeRoots[cleanHome] {
			homeRoots = append(homeRoots, cleanHome)
			seenHomeRoots[cleanHome] = true
		}
		if resolvedHome, err := filepath.EvalSymlinks(cleanHome); err == nil && !seenHomeRoots[resolvedHome] {
			homeRoots = append(homeRoots, resolvedHome)
			seenHomeRoots[resolvedHome] = true
		}
	}

	addHomeRoot(os.Getenv("HOME"))
	if currentUser, err := user.Current(); err == nil {
		addHomeRoot(currentUser.HomeDir)
	}
	return homeRoots
}

func containsProtectedRoot(path, protectedRoot string) bool {
	// An absent runtime must not make an otherwise empty container directory
	// undeletable. Unknown visibility still keeps its structural ancestors.
	if _, err := os.Lstat(protectedRoot); err != nil {
		if os.IsNotExist(err) {
			return false
		}
		cleanPath := filepath.Clean(path)
		cleanProtected := filepath.Clean(protectedRoot)
		if cleanPath == cleanProtected ||
			strings.HasPrefix(cleanProtected, cleanPath+string(filepath.Separator)) {
			return true
		}
	}
	if resolved, err := filepath.EvalSymlinks(protectedRoot); err == nil &&
		isPathWithinExistingRoot(resolved, path) {
		return true
	}
	return isPathWithinExistingRoot(protectedRoot, path)
}

func isPathWithinExistingRoot(path, protectedRoot string) bool {
	protectedInfo, err := os.Stat(protectedRoot)
	if err != nil {
		return false
	}

	for current := filepath.Clean(path); ; current = filepath.Dir(current) {
		if currentInfo, err := os.Stat(current); err == nil && os.SameFile(currentInfo, protectedInfo) {
			return true
		}
		parent := filepath.Dir(current)
		if parent == current {
			return false
		}
	}
}

func isSameExistingPath(path, protectedPath string) bool {
	pathInfo, pathErr := os.Stat(path)
	protectedInfo, protectedErr := os.Stat(protectedPath)
	return pathErr == nil && protectedErr == nil && os.SameFile(pathInfo, protectedInfo)
}

func isDirectChildOfExistingRoot(path, protectedRoot string) bool {
	cleanPath := filepath.Clean(path)
	return cleanPath != filepath.Clean(protectedRoot) &&
		filepath.Dir(cleanPath) != cleanPath &&
		isSameExistingPath(filepath.Dir(cleanPath), protectedRoot)
}

// endpointSecurityBundlePrefixes mirrors ENDPOINT_SECURITY_BUNDLE_PREFIXES in
// lib/core/app_protection_data.sh. Deleting anything inside one of these EDR/MDM
// agents' per-user Darwin caches trips sensor tamper detection (e.g. CrowdStrike
// MacFalconSensorTamper, MITRE T1562.001), so analyze must never Trash them.
var endpointSecurityBundlePrefixes = []string{
	"com.crowdstrike.",
	"com.sentinelone.",
	"com.sentinel-labs.",
	"com.eset.",
	"com.jamf.",
	"com.jamfsoftware.",
	"com.paloaltonetworks.",
	"com.cisco.anyconnect",
	"com.cisco.secureclient",
	"com.alibaba.security.",
}

// isEndpointSecurityCachePath reports whether path is an endpoint-security / EDR
// agent file under the per-user Darwin folder (/private/var/folders or its
// /var/folders symlink form). Mirror of is_endpoint_security_cache_path() in
// lib/core/app_protection.sh.
func isEndpointSecurityCachePath(path string) bool {
	lowerPath := strings.ToLower(path)
	if !strings.HasPrefix(lowerPath, "/private/var/folders/") && !strings.HasPrefix(lowerPath, "/var/folders/") {
		return false
	}
	// A whole Darwin user/cache container also moves any protected agent
	// below it. Keep the structural ancestors; ordinary app cache leaves stay
	// eligible without an unbounded recursive scan of the shared container.
	rel := strings.TrimPrefix(strings.TrimPrefix(lowerPath, "/private"), "/var/folders/")
	if len(strings.Split(rel, string(filepath.Separator))) <= 3 {
		return true
	}
	for _, prefix := range endpointSecurityBundlePrefixes {
		if strings.Contains(lowerPath, prefix) {
			return true
		}
	}
	return false
}

// validatePath checks path safety for external commands.
// Returns error if path is empty, relative, contains null bytes, or has traversal.
func validatePath(path string) error {
	if path == "" {
		return fmt.Errorf("path is empty")
	}
	if !filepath.IsAbs(path) {
		return fmt.Errorf("path must be absolute: %s", path)
	}
	if strings.Contains(path, "\x00") {
		return fmt.Errorf("path contains null bytes")
	}
	// Check for path traversal attempts (.. components).
	if slices.Contains(strings.Split(path, string(filepath.Separator)), "..") {
		return fmt.Errorf("path contains traversal components: %s", path)
	}
	return nil
}
