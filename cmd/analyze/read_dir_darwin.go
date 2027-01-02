//go:build darwin

package main

import (
	"encoding/binary"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

const (
	vtypeReg  uint32 = 1
	vtypeDir  uint32 = 2
	vtypeBlk  uint32 = 3
	vtypeChr  uint32 = 4
	vtypeLnk  uint32 = 5
	vtypeSock uint32 = 6
	vtypeFifo uint32 = 7

	attrCmnName        uint32 = 0x00000001
	attrCmnDevID       uint32 = 0x00000002
	attrCmnObjType     uint32 = 0x00000008
	attrCmnAccTime     uint32 = 0x00001000
	attrCmnFileID      uint32 = 0x02000000
	attrCmnError       uint32 = 0x20000000
	attrCmnReturned    uint32 = 0x80000000
	attrDirMountStatus uint32 = 0x00000004
	attrFileLinkCount  uint32 = 0x00000001
	attrFileTotalSize  uint32 = 0x00000002
	attrFileAllocSize  uint32 = 0x00000004

	dirMntStatusMntPoint uint32 = 0x00000001
	dirMntStatusTrigger  uint32 = 0x00000002

	bulkReadBufSize = 64 * 1024
)

var bulkReadBufPool = sync.Pool{
	New: func() any {
		buf := make([]byte, bulkReadBufSize)
		return &buf
	},
}

// scanDirEntry carries one directory entry and, when read via getattrlistbulk,
// its stat and APFS clone attributes so regular files avoid per-entry Lstat and
// getattrlist syscalls.
type scanDirEntry struct {
	name            string
	typ             fs.FileMode
	dirEntry        fs.DirEntry
	allocBytes      int64
	ino             uint64
	size            int64
	atime           syscall.Timespec
	cloneID         uint64
	err             error
	dev             int32
	nlink           uint16
	bulkOK          bool
	hasAccTime      bool
	mountPoint      bool
	cloneKnown      bool
	sharesAllBlocks bool
}

func (e *scanDirEntry) Name() string      { return e.name }
func (e *scanDirEntry) Size() int64       { return e.size }
func (e *scanDirEntry) Mode() fs.FileMode { return e.typ }
func (e *scanDirEntry) Type() fs.FileMode { return e.typ }
func (e *scanDirEntry) IsDir() bool       { return e.typ.IsDir() }
func (e *scanDirEntry) Sys() any {
	return &syscall.Stat_t{
		Dev:       e.dev,
		Ino:       e.ino,
		Nlink:     e.nlink,
		Size:      e.size,
		Blocks:    e.allocBytes / 512,
		Atimespec: e.atime,
	}
}
func (e *scanDirEntry) ModTime() time.Time {
	return time.Unix(0, 0)
}

func (e *scanDirEntry) fileInfo(fullPath string) (fs.FileInfo, error) {
	if e.err != nil {
		return nil, e.err
	}
	if e.dirEntry != nil {
		return e.dirEntry.Info()
	}
	if e.bulkOK && !e.mountPoint {
		return e, nil
	}
	return os.Lstat(fullPath)
}

func (e *scanDirEntry) bulkAccessTime() time.Time {
	if !e.hasAccTime {
		return time.Time{}
	}
	return time.Unix(e.atime.Sec, e.atime.Nsec)
}

func (e *scanDirEntry) actualSize(fullPath string) (int64, time.Time, error) {
	if e.err != nil {
		return 0, time.Time{}, e.err
	}
	if e.bulkOK {
		return min(e.allocBytes, e.size), e.bulkAccessTime(), nil
	}
	info, err := e.fileInfo(fullPath)
	if err != nil {
		return 0, time.Time{}, err
	}
	return getActualFileSize(fullPath, info), getLastAccessTimeFromInfo(info), nil
}

func (e *scanDirEntry) countableSize(fullPath string, seen *sync.Map) (int64, fileSizeAttribution, time.Time, error) {
	if e.err != nil {
		return 0, fileSizeIndependent, time.Time{}, e.err
	}
	if !e.bulkOK {
		info, err := e.fileInfo(fullPath)
		if err != nil {
			return 0, fileSizeIndependent, time.Time{}, err
		}
		size, attr := countableFileSize(fullPath, info, seen)
		return size, attr, getLastAccessTimeFromInfo(info), nil
	}

	size := min(e.allocBytes, e.size)
	lastAccess := e.bulkAccessTime()
	if seen == nil {
		return size, fileSizeIndependent, lastAccess, nil
	}

	attribution := fileSizeIndependent
	if e.nlink > 1 {
		key := [2]uint64{uint64(uint32(e.dev)), e.ino}
		if _, loaded := seen.LoadOrStore(key, struct{}{}); loaded {
			return 0, fileSizeDuplicate, lastAccess, nil
		}
		attribution = fileSizeShared
	}
	if size > 0 && e.cloneKnown && e.sharesAllBlocks {
		if _, loaded := seen.LoadOrStore(cloneKey{uint32(e.dev), e.cloneID}, struct{}{}); loaded {
			return 0, fileSizeDuplicate, lastAccess, nil
		}
		attribution = fileSizeShared
	}
	return size, attribution, lastAccess, nil
}

func (d scanDevice) isScanEntryMountPoint(path string, entry *scanDirEntry) bool {
	if !d.ok {
		return false
	}
	info, err := entry.fileInfo(path)
	if err != nil {
		return false
	}
	return d.isOtherDevice(path, info)
}

func vtypeToFileMode(objType uint32) (fs.FileMode, bool) {
	switch objType {
	case vtypeReg:
		return 0, true
	case vtypeDir:
		return fs.ModeDir, true
	case vtypeBlk:
		return fs.ModeDevice, true
	case vtypeChr:
		return fs.ModeDevice | fs.ModeCharDevice, true
	case vtypeLnk:
		return fs.ModeSymlink, true
	case vtypeSock:
		return fs.ModeSocket, true
	case vtypeFifo:
		return fs.ModeNamedPipe, true
	default:
		return 0, false
	}
}

func readScanDirStdlib(root string) ([]scanDirEntry, error) {
	if currentConsentGate().isBlocked(root) {
		return nil, &os.PathError{Op: "open", Path: root, Err: fs.ErrPermission}
	}
	children, err := os.ReadDir(root)
	if err != nil {
		return nil, err
	}
	entries := make([]scanDirEntry, len(children))
	for i, child := range children {
		entries[i] = scanDirEntry{
			name:     child.Name(),
			typ:      child.Type(),
			dirEntry: child,
		}
	}
	return entries, nil
}

// openDirFn is unix.Open; tests replace it to inject EINTR.
var openDirFn = unix.Open

// openRetryingEINTR opens path with flags, retrying EINTR as os.Open does:
// the Go runtime's preemption signals interrupt slow opens (TCC checks,
// iCloud folders, SMB). Unretried, EINTR dropped a whole subtree from a scan
// and made the tmp socket check answer "no socket" for a folder holding one.
func openRetryingEINTR(path string, flags int) (int, error) {
	for {
		fd, err := openDirFn(path, flags, 0)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		return fd, err
	}
}

func openScanDir(root string) (int, error) {
	return openRetryingEINTR(root, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC)
}

// readScanDir reads directory entries and their file/clone attributes in bulk
// via getattrlistbulk(2), falling back to os.ReadDir when the filesystem does
// not support bulk attribute reads.
func readScanDir(root string) ([]scanDirEntry, error) {
	return readScanDirWithBulk(root, true, getScanDirBulk)
}

// Folded directories have no child listing to sort.
func readFoldedDir(root string) ([]scanDirEntry, error) {
	return readScanDirWithBulk(root, false, getScanDirBulk)
}

func getScanDirBulk(fd int, list attrList, buf []byte, options uintptr) (uintptr, unix.Errno) {
	count, _, errno := unix.Syscall6(unix.SYS_GETATTRLISTBULK, //nolint:gosec,staticcheck // x/sys has no getattrlistbulk wrapper; KeepAlive pins buffers below
		uintptr(fd), uintptr(unsafe.Pointer(&list)), //nolint:gosec // see above
		uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), //nolint:gosec // see above
		options, 0)
	runtime.KeepAlive(&list)
	runtime.KeepAlive(buf)

	return count, errno
}

func readScanDirWithBulk(root string, sortByName bool, readBulk func(int, attrList, []byte, uintptr) (uintptr, unix.Errno)) ([]scanDirEntry, error) {
	if currentConsentGate().isBlocked(root) {
		return nil, &os.PathError{Op: "open", Path: root, Err: fs.ErrPermission}
	}
	fd, err := openScanDir(root)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: root, Err: err}
	}
	defer func() { _ = unix.Close(fd) }()

	bufPtr := bulkReadBufPool.Get().(*[]byte)
	buf := *bufPtr
	defer bulkReadBufPool.Put(bufPtr)

	list := attrList{
		bitmapCount: unix.ATTR_BIT_MAP_COUNT,
		commonAttr:  attrCmnReturned | attrCmnError | attrCmnName | attrCmnDevID | attrCmnObjType | attrCmnAccTime | attrCmnFileID,
		dirAttr:     attrDirMountStatus,
		fileAttr:    attrFileLinkCount | attrFileTotalSize | attrFileAllocSize,
		forkAttr:    attrCmnextCloneID | attrCmnextExtFlags,
	}
	options := uintptr(unix.FSOPT_ATTR_CMN_EXTENDED)

	var entries []scanDirEntry
	for {
		count, errno := readBulk(fd, list, buf, options)

		if errno == unix.EINTR {
			continue
		}
		if errno == unix.EINVAL && options != 0 {
			// Filesystems without extended common attributes (e.g. SMB, ExFAT)
			// may reject FSOPT_ATTR_CMN_EXTENDED; retry with plain attributes.
			options = 0
			list.forkAttr = 0
			continue
		}
		if errno != 0 {
			if len(entries) == 0 && (errno == unix.ENOTSUP || errno == unix.EOPNOTSUPP || errno == unix.EINVAL) {
				return readScanDirStdlib(root)
			}
			return nil, &os.PathError{Op: "getattrlistbulk", Path: root, Err: errno}
		}
		if count == 0 {
			break
		}

		if entries == nil && count > 0 {
			entries = make([]scanDirEntry, 0, int(count))
		}
		pos := 0
		for range int(count) {
			if pos+4 > len(buf) {
				break
			}
			recLen := int(binary.LittleEndian.Uint32(buf[pos : pos+4]))
			if recLen < 24 || pos+recLen > len(buf) {
				break
			}
			rec := buf[pos : pos+recLen]
			pos += recLen

			entry, ok := decodeBulkScanEntry(root, rec)
			if ok {
				entries = append(entries, entry)
			}
		}
	}

	if sortByName {
		slices.SortFunc(entries, func(a, b scanDirEntry) int {
			return strings.Compare(a.name, b.name)
		})
	}
	return entries, nil
}

// decodeBulkScanEntry unpacks one getattrlistbulk record guided by its
// returned attribute_set_t bitmask. Fields pack in ascending bit order within
// each group, except ATTR_CMN_ERROR which immediately follows returned_attrs.
func decodeBulkScanEntry(root string, rec []byte) (scanDirEntry, bool) {
	if len(rec) < 24 {
		return scanDirEntry{}, false
	}
	common := binary.LittleEndian.Uint32(rec[4:8])
	dirg := binary.LittleEndian.Uint32(rec[12:16])
	fileg := binary.LittleEndian.Uint32(rec[16:20])
	forkg := binary.LittleEndian.Uint32(rec[20:24])
	off := 24

	var entryErr uint32
	if common&attrCmnError != 0 {
		field := rec[off:]
		if len(field) < 4 {
			return scanDirEntry{}, false
		}
		entryErr = binary.LittleEndian.Uint32(field)
		off += 4
	}

	var name string
	if common&attrCmnName != 0 {
		if off+8 > len(rec) {
			return scanDirEntry{}, false
		}
		dataOff := int(int32(binary.LittleEndian.Uint32(rec[off : off+4])))
		dataLen := int(binary.LittleEndian.Uint32(rec[off+4 : off+8]))
		if dataOff >= 0 && dataLen > 0 && off+dataOff+dataLen <= len(rec) {
			raw := rec[off+dataOff : off+dataOff+dataLen]
			for len(raw) > 0 && raw[len(raw)-1] == 0 {
				raw = raw[:len(raw)-1]
			}
			name = string(raw)
		}
		off += 8
	}
	if name == "" || name == "." || name == ".." {
		return scanDirEntry{}, false
	}
	if entryErr != 0 {
		return scanDirEntry{
			name: name,
			err:  &os.PathError{Op: "getattrlistbulk", Path: filepath.Join(root, name), Err: unix.Errno(entryErr)},
		}, true
	}

	var dev int32
	hasDev := false
	if common&attrCmnDevID != 0 {
		if off+4 > len(rec) {
			return scanDirEntry{}, false
		}
		dev = int32(binary.LittleEndian.Uint32(rec[off : off+4]))
		hasDev = true
		off += 4
	}

	var objType uint32
	hasObjType := false
	if common&attrCmnObjType != 0 {
		if off+4 > len(rec) {
			return scanDirEntry{}, false
		}
		objType = binary.LittleEndian.Uint32(rec[off : off+4])
		hasObjType = true
		off += 4
	}

	var atime syscall.Timespec
	hasAccTime := false
	if common&attrCmnAccTime != 0 {
		if off+16 > len(rec) {
			return scanDirEntry{}, false
		}
		atime.Sec = int64(binary.LittleEndian.Uint64(rec[off : off+8]))
		atime.Nsec = int64(binary.LittleEndian.Uint64(rec[off+8 : off+16]))
		hasAccTime = true
		off += 16
	}

	var ino uint64
	hasIno := false
	if common&attrCmnFileID != 0 {
		if off+8 > len(rec) {
			return scanDirEntry{}, false
		}
		ino = binary.LittleEndian.Uint64(rec[off : off+8])
		hasIno = true
		off += 8
	}

	mountPoint := false
	hasMountStatus := false
	if dirg&attrDirMountStatus != 0 {
		if off+4 > len(rec) {
			return scanDirEntry{}, false
		}
		mntFlags := binary.LittleEndian.Uint32(rec[off : off+4])
		mountPoint = mntFlags&(dirMntStatusMntPoint|dirMntStatusTrigger) != 0
		hasMountStatus = true
		off += 4
	}

	var nlink uint16 = 1
	hasLink := false
	if fileg&attrFileLinkCount != 0 {
		if off+4 > len(rec) {
			return scanDirEntry{}, false
		}
		lc := binary.LittleEndian.Uint32(rec[off : off+4])
		if lc > 0xFFFF {
			nlink = 0xFFFF
		} else {
			nlink = uint16(lc)
		}
		hasLink = true
		off += 4
	}

	var totalSize int64
	hasTotalSize := false
	if fileg&attrFileTotalSize != 0 {
		if off+8 > len(rec) {
			return scanDirEntry{}, false
		}
		totalSize = int64(binary.LittleEndian.Uint64(rec[off : off+8]))
		hasTotalSize = true
		off += 8
	}

	var allocSize int64
	hasAllocSize := false
	if fileg&attrFileAllocSize != 0 {
		if off+8 > len(rec) {
			return scanDirEntry{}, false
		}
		allocSize = int64(binary.LittleEndian.Uint64(rec[off : off+8]))
		hasAllocSize = true
		off += 8
	}

	var cloneID uint64
	hasCloneID := false
	if forkg&attrCmnextCloneID != 0 {
		if off+8 > len(rec) {
			return scanDirEntry{}, false
		}
		cloneID = binary.LittleEndian.Uint64(rec[off : off+8])
		hasCloneID = true
		off += 8
	}

	var extFlags uint64
	hasExtFlags := false
	if forkg&attrCmnextExtFlags != 0 {
		if off+8 > len(rec) {
			return scanDirEntry{}, false
		}
		extFlags = binary.LittleEndian.Uint64(rec[off : off+8])
		hasExtFlags = true
	}

	typ, typeKnown := vtypeToFileMode(objType)
	bulkOK := false
	if hasObjType && typeKnown {
		switch objType {
		case vtypeReg:
			bulkOK = hasDev && hasIno && hasLink && hasTotalSize && hasAllocSize
		case vtypeDir:
			bulkOK = hasDev && hasMountStatus && !mountPoint
		}
	}

	return scanDirEntry{
		name:            name,
		typ:             typ,
		bulkOK:          bulkOK,
		hasAccTime:      hasAccTime,
		mountPoint:      mountPoint,
		allocBytes:      allocSize,
		dev:             dev,
		ino:             ino,
		nlink:           nlink,
		size:            totalSize,
		atime:           atime,
		cloneKnown:      hasCloneID && hasExtFlags,
		cloneID:         cloneID,
		sharesAllBlocks: extFlags&efSharesAllBlocks != 0,
	}, true
}
