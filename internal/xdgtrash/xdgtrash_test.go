//go:build linux

package xdgtrash

import (
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func testEnv(t *testing.T) (*Env, string) {
	t.Helper()
	home := t.TempDir()
	return &Env{
		Home: home,
		UID:  os.Getuid(),
		Now:  func() time.Time { return time.Date(2026, 11, 1, 9, 30, 5, 0, time.Local) },
	}, home
}

func TestMoveWritesInfoThenMovesItem(t *testing.T) {
	env, home := testEnv(t)
	src := filepath.Join(home, "a b%c.txt")
	if err := os.WriteFile(src, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	res, err := env.Move(src)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(src); !os.IsNotExist(err) {
		t.Fatalf("source still present: %v", err)
	}
	if res.TrashFile != filepath.Join(home, ".local/share/Trash/files/a b%c.txt") {
		t.Fatalf("unexpected trash file %s", res.TrashFile)
	}
	info, _ := os.ReadFile(res.TrashInfo)
	want := "[Trash Info]\nPath=" + EncodePath(src) + "\nDeletionDate=2026-11-01T09:30:05\n"
	if string(info) != want {
		t.Fatalf("info = %q, want %q", info, want)
	}
	if !strings.Contains(string(info), "a%20b%25c.txt") {
		t.Fatalf("path not percent-encoded: %q", info)
	}
}

func TestMoveNeverReusesAName(t *testing.T) {
	env, home := testEnv(t)
	for i := 0; i < 3; i++ {
		p := filepath.Join(home, "same")
		if err := os.WriteFile(p, []byte{byte(i)}, 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := env.Move(p); err != nil {
			t.Fatal(err)
		}
	}
	for _, n := range []string{"same", "same.2", "same.3"} {
		if _, err := os.Stat(filepath.Join(env.HomeTrash(), "files", n)); err != nil {
			t.Fatalf("missing %s: %v", n, err)
		}
		if _, err := os.Stat(filepath.Join(env.HomeTrash(), "info", n+".trashinfo")); err != nil {
			t.Fatalf("missing info for %s: %v", n, err)
		}
	}
}

func TestMoveShortensNamesTooLongForTheirInfo(t *testing.T) {
	cases := map[string]struct {
		name string
		want []string // stored name of the first, second, … item moved
	}{
		"longest name kept whole": {
			name: strings.Repeat("a", 241) + ".txt",
			want: []string{strings.Repeat("a", 241) + ".txt", strings.Repeat("a", 239) + ".txt.2"},
		},
		"longest file name": {
			name: strings.Repeat("a", 251) + ".txt",
			want: []string{strings.Repeat("a", 241) + ".txt", strings.Repeat("a", 239) + ".txt.2"},
		},
		"whole characters": {
			name: strings.Repeat("文", 82) + ".txt",
			want: []string{strings.Repeat("文", 80) + ".txt", strings.Repeat("文", 79) + ".txt.2"},
		},
		"invalid UTF-8": {
			name: strings.Repeat("\xff", 255),
			want: []string{strings.Repeat("\xff", 245), strings.Repeat("\xff", 243) + ".2"},
		},
	}
	for label, tc := range cases {
		t.Run(label, func(t *testing.T) {
			env, home := testEnv(t)
			src := filepath.Join(home, tc.name)
			for i, want := range tc.want {
				if err := os.WriteFile(src, []byte{byte(i)}, 0o600); err != nil {
					t.Fatal(err)
				}
				res, err := env.Move(src)
				if err != nil {
					t.Fatal(err)
				}
				if got := filepath.Base(res.TrashFile); got != want {
					t.Fatalf("item %d stored as %q, want %q", i+1, got, want)
				}
				if got := filepath.Base(res.TrashInfo); got != want+".trashinfo" {
					t.Fatalf("item %d info stored as %q", i+1, got)
				}
				if data, err := os.ReadFile(res.TrashFile); err != nil || string(data) != string([]byte{byte(i)}) {
					t.Fatalf("item %d content = %q, %v", i+1, data, err)
				}
				info, err := os.ReadFile(res.TrashInfo)
				if err != nil || !strings.Contains(string(info), "\nPath="+EncodePath(src)+"\n") {
					t.Fatalf("item %d info lost the original path: %q, %v", i+1, info, err)
				}
			}
		})
	}
}

func TestMoveTrashesSymlinkNotTarget(t *testing.T) {
	env, home := testEnv(t)
	target := filepath.Join(home, "keep")
	if err := os.WriteFile(target, []byte("k"), 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(home, "link")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	if _, err := env.Move(link); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(target); err != nil {
		t.Fatalf("symlink target was touched: %v", err)
	}
}

func TestMoveRefusesHomeRootAndTrash(t *testing.T) {
	env, home := testEnv(t)
	if err := os.MkdirAll(filepath.Join(env.HomeTrash(), "files"), 0o700); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{"/", home, env.HomeTrash(), filepath.Join(home, ".local"), filepath.Join(env.HomeTrash(), "files")} {
		if _, err := env.Move(p); err == nil {
			t.Fatalf("Move(%s) succeeded", p)
		}
	}
}

func TestFailedMoveRemovesReservedInfo(t *testing.T) {
	env, home := testEnv(t)
	if _, err := env.Move(filepath.Join(home, "missing")); err == nil {
		t.Fatal("expected error")
	}
	entries, _ := os.ReadDir(filepath.Join(env.HomeTrash(), "info"))
	if len(entries) != 0 {
		t.Fatalf("left %d info files", len(entries))
	}
}

func TestRefusesForeignWritableTrash(t *testing.T) {
	env, home := testEnv(t)
	trash := env.HomeTrash()
	if err := os.MkdirAll(trash, 0o777); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(trash, 0o777); err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(home, "f")
	_ = os.WriteFile(p, nil, 0o600)
	if _, err := env.Move(p); err == nil {
		t.Fatal("expected refusal of a world-writable Trash")
	}
	if _, err := os.Stat(p); err != nil {
		t.Fatal("item moved despite refusal")
	}
}

func TestEncodePath(t *testing.T) {
	cases := map[string]string{
		"/home/u/a b":  "/home/u/a%20b",
		"/home/u/中":    "/home/u/%E4%B8%AD",
		"rel/x~y_z.-q": "rel/x~y_z.-q",
		"/a%b":         "/a%25b",
	}
	for in, want := range cases {
		if got := EncodePath(in); got != want {
			t.Errorf("EncodePath(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestStrayTrashItemDoesNotBlockItsName(t *testing.T) {
	env, home := testEnv(t)
	files := filepath.Join(home, ".local/share/Trash/files")
	if err := os.MkdirAll(files, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(files, "note"), []byte("stray"), 0o600); err != nil {
		t.Fatal(err)
	}
	src := filepath.Join(home, "note")
	if err := os.WriteFile(src, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	res, err := env.Move(src)
	if err != nil {
		t.Fatal(err)
	}
	if res.TrashFile != filepath.Join(files, "note.2") {
		t.Fatalf("trash file = %s, want note.2", res.TrashFile)
	}
}

func FuzzEncodePath(f *testing.F) {
	for _, seed := range []string{
		"",
		"/",
		"/home/user/plain.txt",
		"/home/user/my file [1].txt",
		"/home/user/中文/测试.png",
		"/home/user/a%25b%0A\n\r\x00",
		"relative/with spaces & % + =",
	} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, in string) {
		got := EncodePath(in)
		for i := 0; i < len(got); i++ {
			c := got[i]
			if c == '\n' || c == '\r' || c == 0 {
				t.Fatalf("EncodePath(%q) emitted raw control byte %#x in %q", in, c, got)
			}
			if c == '%' {
				if i+2 >= len(got) {
					t.Fatalf("EncodePath(%q) emitted truncated percent escape in %q", in, got)
				}
			}
		}
		decoded, err := url.PathUnescape(got)
		if err != nil {
			t.Fatalf("EncodePath(%q) = %q failed PathUnescape: %v", in, got, err)
		}
		if decoded != in {
			t.Fatalf("EncodePath(%q) round-trip mismatch: got %q", in, decoded)
		}
	})
}
