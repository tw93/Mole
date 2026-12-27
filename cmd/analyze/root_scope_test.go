package main

import (
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// validateRootTrashTarget compares owners with the running uid, so an ordinary
// test user stands in for root and a temp folder for /root.
func TestRootTrashStaysInsideRootsOwnHome(t *testing.T) {
	base := t.TempDir()
	home := filepath.Join(base, "root")
	inside := filepath.Join(home, "projects", "old")
	shared := filepath.Join(home, "shared")
	for _, dir := range []string{inside, filepath.Join(shared, "item"), filepath.Join(base, "srv", "app"), filepath.Join(base, "rootkit")} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Chmod(shared, 0o777); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(base, "srv"), filepath.Join(home, "link")); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", home)

	if err := validateRootTrashTarget(inside, home); err != nil {
		t.Fatalf("an item in root's own home was refused: %v", err)
	}
	for _, path := range []string{
		home,
		filepath.Join(base, "srv", "app"),
		filepath.Join(base, "rootkit"),
		filepath.Join(home, "..", "srv", "app"),
		filepath.Join(home, "link", "app"),
		filepath.Join(shared, "item"),
	} {
		if err := validateRootTrashTarget(path, home); err == nil {
			t.Errorf("%s was accepted", path)
		}
	}
	if os.Geteuid() != 0 {
		// Closed to other writers, but not this user's: only the owner differs.
		t.Setenv("HOME", "/usr")
		if err := validateRootTrashTarget("/usr/lib", "/usr"); err == nil {
			t.Error("accepted below a folder that belongs to someone else")
		}
	}
	t.Setenv("HOME", base)
	if err := validateRootTrashTarget(inside, home); err == nil {
		t.Error("accepted although HOME is another folder")
	}
}

// The limit has to sit in the check every move goes through.
func TestRootLimitGuardsEveryTrashMove(t *testing.T) {
	base := t.TempDir()
	home := filepath.Join(base, "root")
	for _, dir := range []string{filepath.Join(home, "old"), filepath.Join(home, ".ssh"), filepath.Join(base, "srv", "app")} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("HOME", home)
	t.Setenv("XDG_DATA_HOME", "")
	oldHome, oldRuns := rootHome, runsAsRoot
	t.Cleanup(func() { rootHome, runsAsRoot = oldHome, oldRuns })
	rootHome, runsAsRoot = home, func() bool { return true }

	for _, path := range []string{filepath.Join(base, "srv", "app"), filepath.Join(home, ".ssh"), home} {
		if err := moveToTrash(path); err == nil {
			t.Errorf("root moved %s", path)
		}
		if _, err := os.Lstat(path); err != nil {
			t.Errorf("%s is gone: %v", path, err)
		}
	}
	if err := moveToTrash(filepath.Join(home, "old")); err != nil {
		t.Fatalf("root could not move its own folder: %v", err)
	}

	// /root itself stays closed to everyone else and open to root's own items.
	rootHome = "/root"
	if isCriticalAnalyzeDeletePath("/root/project") {
		t.Error("root's own project counts as a system folder")
	}
	if !isCriticalAnalyzeDeletePath("/etc/project") {
		t.Error("/etc opened for root")
	}
	runsAsRoot = func() bool { return false }
	if !isCriticalAnalyzeDeletePath("/root/project") {
		t.Error("/root opened for an ordinary user")
	}
}

func TestMemoryFilesystemsAreNotDiskSpace(t *testing.T) {
	if !isMemoryFilesystem(unix.TMPFS_MAGIC) || isMemoryFilesystem(unix.EXT4_SUPER_MAGIC) {
		t.Fatal("tmpfs must be left out of the overview and ext4 kept")
	}
}
