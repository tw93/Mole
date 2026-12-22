//go:build darwin

package main

import "testing"

func TestLargeFilterMatchesDisplayedParentOnly(t *testing.T) {
	t.Setenv("HOME", "/Users/sam/")
	const target = "/Users/sam/Projects/build/image.iso"
	m := model{largeFilesAll: []fileEntry{
		{Name: "image.iso", Path: "/Users/samuel/Projects/build/image.iso"},
		{Name: "image.iso", Path: target},
		{Name: "image.iso", Path: "/Users/sam/Other/image.iso"},
	}}
	for _, tc := range []struct{ query, want string }{
		{"~/PROJECTS/", target},
		{"/users/sam/", ""},
		{"/users/samuel/", "/Users/samuel/Projects/build/image.iso"},
	} {
		m.largeFilter = tc.query
		m.applyLargeFilter()
		if tc.want == "" && len(m.largeFiles) == 0 {
			continue
		}
		if tc.want == "" || len(m.largeFiles) != 1 || m.largeFiles[0].Path != tc.want {
			t.Errorf("query %q got %v, want path %q", tc.query, m.largeFiles, tc.want)
		}
	}
}
