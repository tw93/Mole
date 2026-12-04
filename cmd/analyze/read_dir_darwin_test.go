//go:build darwin

package main

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"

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
