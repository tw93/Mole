//go:build darwin

package main

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"testing"
	"unsafe"

	"golang.org/x/sys/unix"
)

func TestReadScanDirMatchesStdlibAndCloneAccounting(t *testing.T) {
	root := t.TempDir()

	plain := filepath.Join(root, "alpha.bin")
	empty := filepath.Join(root, "empty.txt")
	unicodeName := filepath.Join(root, "报告-café.dat")
	subDir := filepath.Join(root, "subdir")
	if err := os.MkdirAll(subDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(empty, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(unicodeName, []byte("unicode-payload"), 0o644); err != nil {
		t.Fatal(err)
	}

	payload := make([]byte, 1<<20)
	if _, err := rand.Read(payload); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(plain, payload, 0o644); err != nil {
		t.Fatal(err)
	}

	hardlink := filepath.Join(root, "alpha-hardlink.bin")
	if err := os.Link(plain, hardlink); err != nil {
		t.Fatal(err)
	}

	sparse := filepath.Join(root, "sparse.img")
	sf, err := os.OpenFile(sparse, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := sf.WriteAt([]byte("tail"), 4<<20); err != nil {
		sf.Close()
		t.Fatal(err)
	}
	if err := sf.Close(); err != nil {
		t.Fatal(err)
	}

	cloneShared := filepath.Join(root, "clone-shared.bin")
	cloneEdited := filepath.Join(root, "clone-edited.bin")
	clonesCreated := true
	for _, dst := range []string{cloneShared, cloneEdited} {
		if err := unix.Clonefile(plain, dst, 0); err != nil {
			if errors.Is(err, unix.ENOTSUP) || errors.Is(err, unix.EXDEV) {
				clonesCreated = false
				break
			}
			t.Fatalf("clonefile %s: %v", dst, err)
		}
	}
	if clonesCreated {
		ef, err := os.OpenFile(cloneEdited, os.O_RDWR, 0)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := ef.WriteAt([]byte{0x5A}, 64); err != nil {
			ef.Close()
			t.Fatal(err)
		}
		if err := ef.Close(); err != nil {
			t.Fatal(err)
		}
	}

	fileLink := filepath.Join(root, "link-file")
	dirLink := filepath.Join(root, "link-dir")
	brokenLink := filepath.Join(root, "link-broken")
	if err := os.Symlink(plain, fileLink); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(subDir, dirLink); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(root, "does-not-exist"), brokenLink); err != nil {
		t.Fatal(err)
	}

	bulkEntries, err := readScanDir(root)
	if err != nil {
		t.Fatalf("readScanDir: %v", err)
	}
	stdEntries, err := readScanDirStdlib(root)
	if err != nil {
		t.Fatalf("readScanDirStdlib: %v", err)
	}
	if len(bulkEntries) != len(stdEntries) {
		t.Fatalf("entry count %d, want %d", len(bulkEntries), len(stdEntries))
	}

	var bulkSeen, stdSeen sync.Map
	var bulkTotal, stdTotal int64
	for i := range bulkEntries {
		b := &bulkEntries[i]
		s := &stdEntries[i]
		if b.Name() != s.Name() {
			t.Fatalf("entry %d name %q, want %q", i, b.Name(), s.Name())
		}
		if b.Type() != s.Type() {
			t.Fatalf("entry %s type %v, want %v", b.Name(), b.Type(), s.Type())
		}
		fullPath := filepath.Join(root, b.Name())
		if b.IsDir() || b.Type()&os.ModeSymlink != 0 {
			continue
		}
		if !b.bulkOK {
			t.Fatalf("regular file %s should carry bulk attributes", b.Name())
		}

		bSize, bAttr, bAccess, err := b.countableSize(fullPath, &bulkSeen)
		if err != nil {
			t.Fatalf("bulk countableSize %s: %v", b.Name(), err)
		}
		sSize, sAttr, sAccess, err := s.countableSize(fullPath, &stdSeen)
		if err != nil {
			t.Fatalf("std countableSize %s: %v", s.Name(), err)
		}
		if bSize != sSize || bAttr != sAttr {
			t.Fatalf("entry %s bulk=(%d,%v) want std=(%d,%v)", b.Name(), bSize, bAttr, sSize, sAttr)
		}
		if !bAccess.Equal(sAccess) {
			t.Fatalf("entry %s access time %v, want %v", b.Name(), bAccess, sAccess)
		}
		bulkTotal += bSize
		stdTotal += sSize
	}

	if bulkTotal != stdTotal {
		t.Fatalf("bulk total %d, want %d", bulkTotal, stdTotal)
	}
}

func TestDecodeBulkScanEntryHandlesPerEntryErrorAndTruncatedRecords(t *testing.T) {
	if _, ok := decodeBulkScanEntry("/tmp", make([]byte, 20)); ok {
		t.Fatal("expected short record to be skipped")
	}

	// Build a minimal record with ATTR_CMN_ERROR + ATTR_CMN_NAME ("locked\0").
	rec := make([]byte, 48)
	binary.LittleEndian.PutUint32(rec[0:4], uint32(len(rec)))
	binary.LittleEndian.PutUint32(rec[4:8], attrCmnError|attrCmnName)
	binary.LittleEndian.PutUint32(rec[24:28], uint32(unix.EACCES))
	// attrreference_t at offset 28 pointing to offset 36 ("locked\0", 7 bytes).
	binary.LittleEndian.PutUint32(rec[28:32], 8)
	binary.LittleEndian.PutUint32(rec[32:36], 7)
	copy(rec[36:], "locked\x00")

	entry, ok := decodeBulkScanEntry("/tmp", rec)
	if !ok {
		t.Fatal("expected error entry to decode")
	}
	if entry.Name() != "locked" || !errors.Is(entry.err, unix.EACCES) {
		t.Fatalf("got name=%q err=%v, want name=locked EACCES", entry.Name(), entry.err)
	}
}

func TestDecodeBulkScanEntryRequiresMountStatusAndAccTimeFlag(t *testing.T) {
	// Directory record omitting ATTR_DIR_MOUNTSTATUS must not claim bulkOK,
	// so mountpoint detection falls back to os.Lstat.
	dirRec := make([]byte, 48)
	binary.LittleEndian.PutUint32(dirRec[0:4], uint32(len(dirRec)))
	binary.LittleEndian.PutUint32(dirRec[4:8], attrCmnName|attrCmnDevID|attrCmnObjType)
	binary.LittleEndian.PutUint32(dirRec[24:28], 16) // name data offset from 24 -> 40
	binary.LittleEndian.PutUint32(dirRec[28:32], 4)  // "mnt\0"
	binary.LittleEndian.PutUint32(dirRec[32:36], 1)  // dev
	binary.LittleEndian.PutUint32(dirRec[36:40], vtypeDir)
	copy(dirRec[40:], "mnt\x00")

	dirEntry, ok := decodeBulkScanEntry("/tmp", dirRec)
	if !ok {
		t.Fatal("expected dir record to decode")
	}
	if dirEntry.bulkOK {
		t.Fatal("dir record without ATTR_DIR_MOUNTSTATUS must not set bulkOK")
	}

	// Directory record with DIR_MNTSTATUS_MNTPOINT sets mountPoint=true and bulkOK=false.
	mntRec := make([]byte, 52)
	binary.LittleEndian.PutUint32(mntRec[0:4], uint32(len(mntRec)))
	binary.LittleEndian.PutUint32(mntRec[4:8], attrCmnName|attrCmnDevID|attrCmnObjType)
	binary.LittleEndian.PutUint32(mntRec[12:16], attrDirMountStatus)
	binary.LittleEndian.PutUint32(mntRec[24:28], 20) // name offset from 24 -> 44
	binary.LittleEndian.PutUint32(mntRec[28:32], 4)
	binary.LittleEndian.PutUint32(mntRec[32:36], 1)
	binary.LittleEndian.PutUint32(mntRec[36:40], vtypeDir)
	binary.LittleEndian.PutUint32(mntRec[40:44], dirMntStatusMntPoint)
	copy(mntRec[44:], "vol\x00")

	mntEntry, ok := decodeBulkScanEntry("/tmp", mntRec)
	if !ok {
		t.Fatal("expected mountpoint dir record to decode")
	}
	if !mntEntry.mountPoint || mntEntry.bulkOK {
		t.Fatalf("got mountPoint=%v bulkOK=%v, want true, false", mntEntry.mountPoint, mntEntry.bulkOK)
	}

	// Regular file omitting ATTR_CMN_ACCTIME must report zero access time
	// rather than the Unix epoch (which would render as >56yr).
	fileRec := make([]byte, 80)
	binary.LittleEndian.PutUint32(fileRec[0:4], uint32(len(fileRec)))
	binary.LittleEndian.PutUint32(fileRec[4:8], attrCmnName|attrCmnDevID|attrCmnObjType|attrCmnFileID)
	binary.LittleEndian.PutUint32(fileRec[16:20], attrFileLinkCount|attrFileTotalSize|attrFileAllocSize)
	binary.LittleEndian.PutUint32(fileRec[24:28], 44) // name offset from 24 -> 68
	binary.LittleEndian.PutUint32(fileRec[28:32], 5)  // "a.db\0"
	binary.LittleEndian.PutUint32(fileRec[32:36], 1)  // dev
	binary.LittleEndian.PutUint32(fileRec[36:40], vtypeReg)
	binary.LittleEndian.PutUint64(fileRec[40:48], 42)   // ino
	binary.LittleEndian.PutUint32(fileRec[48:52], 1)    // nlink
	binary.LittleEndian.PutUint64(fileRec[52:60], 4096) // totalSize
	binary.LittleEndian.PutUint64(fileRec[60:68], 4096) // allocSize
	copy(fileRec[68:], "a.db\x00")

	fileEntry, ok := decodeBulkScanEntry("/tmp", fileRec)
	if !ok {
		t.Fatal("expected regular file record to decode")
	}
	if !fileEntry.bulkOK || fileEntry.hasAccTime {
		t.Fatalf("got bulkOK=%v hasAccTime=%v, want true, false", fileEntry.bulkOK, fileEntry.hasAccTime)
	}
	_, atime, err := fileEntry.actualSize("/tmp/a.db")
	if err != nil {
		t.Fatalf("actualSize: %v", err)
	}
	if !atime.IsZero() {
		t.Fatalf("actualSize access time = %v, want zero time", atime)
	}
	_, _, ctime, err := fileEntry.countableSize("/tmp/a.db", nil)
	if err != nil {
		t.Fatalf("countableSize: %v", err)
	}
	if !ctime.IsZero() {
		t.Fatalf("countableSize access time = %v, want zero time", ctime)
	}
}

func TestReadScanDirRetriesInterruptedOpen(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "kept.txt"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	interrupts := 2
	t.Cleanup(func() { openDirFn = unix.Open })
	openDirFn = func(path string, mode int, perm uint32) (int, error) {
		if interrupts > 0 {
			interrupts--
			return -1, unix.EINTR
		}
		return unix.Open(path, mode, perm)
	}

	entries, err := readScanDir(root)
	if err != nil {
		t.Fatalf("readScanDir after EINTR: %v", err)
	}
	if interrupts != 0 || len(entries) != 1 || entries[0].name != "kept.txt" {
		t.Fatalf("interrupts left %d, entries %v", interrupts, entries)
	}
}

func TestDirectoryHoldsSocketRetriesInterruptedOpen(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "mole-sock-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = unix.Close(fd) })
	if err := unix.Bind(fd, &unix.SockaddrUnix{Name: filepath.Join(dir, "s")}); err != nil {
		t.Fatal(err)
	}

	interrupts := 1
	t.Cleanup(func() { openDirFn = unix.Open })
	openDirFn = func(path string, mode int, perm uint32) (int, error) {
		if interrupts > 0 {
			interrupts--
			return -1, unix.EINTR
		}
		return unix.Open(path, mode, perm)
	}
	if !directoryHoldsSocket(dir) || interrupts != 0 {
		t.Fatalf("socket folder read as empty after EINTR (interrupts left %d)", interrupts)
	}
}

func TestScanDirEntryCompactSizeAndSysFields(t *testing.T) {
	if got := unsafe.Sizeof(scanDirEntry{}); got > 128 {
		t.Fatalf("scanDirEntry size = %d bytes, want <= 128 bytes", got)
	}

	rec := make([]byte, 80)
	binary.LittleEndian.PutUint32(rec[0:4], uint32(len(rec)))
	binary.LittleEndian.PutUint32(rec[4:8], attrCmnName|attrCmnDevID|attrCmnObjType|attrCmnFileID)
	binary.LittleEndian.PutUint32(rec[16:20], attrFileLinkCount|attrFileTotalSize|attrFileAllocSize)
	binary.LittleEndian.PutUint32(rec[24:28], 44)
	binary.LittleEndian.PutUint32(rec[28:32], 5)
	binary.LittleEndian.PutUint32(rec[32:36], 7) // dev
	binary.LittleEndian.PutUint32(rec[36:40], vtypeReg)
	binary.LittleEndian.PutUint64(rec[40:48], 99)   // ino
	binary.LittleEndian.PutUint32(rec[48:52], 2)    // nlink
	binary.LittleEndian.PutUint64(rec[52:60], 1234) // totalSize
	binary.LittleEndian.PutUint64(rec[60:68], 4096) // allocSize
	copy(rec[68:], "a.db\x00")

	entry, ok := decodeBulkScanEntry("/tmp", rec)
	if !ok {
		t.Fatal("decodeBulkScanEntry failed")
	}
	st, ok := entry.Sys().(*syscall.Stat_t)
	if !ok {
		t.Fatalf("Sys() type = %T, want *syscall.Stat_t", entry.Sys())
	}
	if st.Dev != 7 || st.Ino != 99 || st.Nlink != 2 || st.Size != 1234 || st.Blocks != 8 {
		t.Fatalf("unexpected Stat_t fields: %+v", st)
	}
}

func TestSparseCloneHardlinkAccounting(t *testing.T) {
	root := t.TempDir()
	src := filepath.Join(root, "source")
	edited := filepath.Join(root, "edited")
	if err := os.WriteFile(src, make([]byte, 1<<20), 0o600); err != nil {
		t.Fatal(err)
	}
	// Extending by truncation leaves a hole. A tail write may allocate it.
	if err := os.Truncate(src, (16<<20)+4); err != nil {
		t.Fatal(err)
	}
	for _, dst := range []string{filepath.Join(root, "shared"), edited} {
		if err := unix.Clonefile(src, dst, 0); errors.Is(err, unix.ENOTSUP) || errors.Is(err, unix.EXDEV) {
			t.Skip(err)
		} else if err != nil {
			t.Fatal(err)
		}
	}
	f, err := os.OpenFile(edited, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	_, writeErr := f.WriteAt([]byte("edit"), 0)
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	if writeErr != nil {
		t.Fatal(writeErr)
	}
	// A CoW write can materialize the hole, so only require sparsity on the source.
	if err := os.Link(edited, filepath.Join(root, "alias")); err != nil {
		t.Fatal(err)
	}
	allocated := func(path string) int64 {
		t.Helper()
		var st unix.Stat_t
		if err := unix.Stat(path, &st); err != nil {
			t.Fatal(err)
		}
		n := st.Blocks * 512
		if n <= 0 || (path == src && n >= st.Size) {
			t.Fatalf("expected sparse file %s: allocated=%d size=%d", path, n, st.Size)
		}
		return min(n, st.Size)
	}
	want := allocated(src) + allocated(edited)
	entries, err := readScanDir(root)
	if err != nil {
		t.Fatal(err)
	}
	var seen sync.Map
	var total int64
	duplicates := 0
	for i := range entries {
		e := &entries[i]
		if !e.bulkOK {
			t.Fatalf("no bulk attributes for %s", e.Name())
		}
		size, attr, _, err := e.countableSize(filepath.Join(root, e.Name()), &seen)
		if err != nil {
			t.Fatal(err)
		}
		total += size
		if attr == fileSizeDuplicate {
			duplicates++
		}
	}
	if total != want || duplicates != 2 {
		t.Fatalf("got %d bytes and %d duplicates, want %d bytes and 2 duplicates", total, duplicates, want)
	}
}
