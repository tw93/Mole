package main

import (
	"strings"
	"testing"
)

func TestMalformedProxyNeverEchoesCredentials(t *testing.T) {
	for _, raw := range []string{"http://user:secret%ZZ@host:80", "http://user:secret@bad host:80"} {
		got := collectProxyFromEnv(func(key string) string {
			if key == "https_proxy" {
				return raw
			}
			return ""
		})
		if strings.Contains(got.Host, "secret") || strings.Contains(got.Host, "user") {
			t.Fatalf("credentials leaked: %+v", got)
		}
	}
	got := collectProxyFromEnv(func(key string) string {
		if key == "https_proxy" {
			return "http://user:secret@host:80"
		}
		return ""
	})
	if got.Host != "host:80" || !got.Enabled {
		t.Fatalf("valid proxy changed: %+v", got)
	}
}

func TestWindowsProxySettingsNeverEchoCredentials(t *testing.T) {
	for _, raw := range []string{"user:secret@host:80", "http=user:secret@host:80", "https=http://user:secret%ZZ@host:80"} {
		got := proxyFromInternetSettings(true, raw, "")
		if strings.Contains(got.Host, "secret") || strings.Contains(got.Host, "user") {
			t.Fatalf("credentials leaked: %+v", got)
		}
	}
}

func TestProxyHostNamedOnlyWhenPasswordCannotEndAuthority(t *testing.T) {
	for _, raw := range []string{
		"http://alice:sec#ret@proxy.corp.local:8080",
		"http://alice:sec/ret@proxy.corp.local:8080",
		"http://alice:12/ret@proxy.corp.local:8080",
		"http://alice:12?ret@proxy.corp.local:8080",
		"alice:12#ret@proxy.corp.local:8080",
	} {
		env := collectProxyFromEnv(func(key string) string {
			if key == "https_proxy" {
				return raw
			}
			return ""
		})
		system := proxyFromInternetSettings(true, raw, "")
		for _, got := range []ProxyStatus{env, system} {
			if got.Host != "Unknown" {
				t.Errorf("%q: host = %q, want %q", raw, got.Host, "Unknown")
			}
		}
	}
}
