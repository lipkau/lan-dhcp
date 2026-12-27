package main

import (
	"bytes"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
)

func TestWithoutOwn(t *testing.T) {
	router, stray, self := netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr("192.0.2.30"), netip.MustParseAddr("192.0.2.65")
	own := []net.Addr{
		&net.IPNet{IP: net.ParseIP("2001:db8::65"), Mask: net.CIDRMask(64, 128)},
		&net.IPNet{IP: net.IPv4(192, 0, 2, 65), Mask: net.CIDRMask(24, 32)},
	}
	if got := withoutOwn([]netip.Addr{stray, self, router}, own); !slices.Equal(got, []netip.Addr{router, stray}) {
		t.Errorf("withoutOwn() = %v, want the other servers by address", got)
	}
}

func TestLogServerChanges(t *testing.T) {
	var out bytes.Buffer
	log.SetOutput(&out)
	defer log.SetOutput(os.Stderr)
	gone, stays, appears := netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr("192.0.2.2"), netip.MustParseAddr("192.0.2.3")

	logServerChanges([]netip.Addr{gone, stays}, []netip.Addr{stays, appears})
	for _, want := range []string{"WARNING: another DHCP server answers on this network: 192.0.2.3;", "no longer answers: 192.0.2.1\n"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("log does not contain %q", want)
		}
	}
	if strings.Contains(out.String(), "192.0.2.2") {
		t.Error("log repeats a server that still answers")
	}
}

func TestLeasePageShowsServerCheck(t *testing.T) {
	path := filepath.Join(t.TempDir(), "leases")
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()

	const none = `{"Checked":"2026-01-01T10:00:00Z","Servers":[],"Failed":false}`
	const found = `{"Checked":"2026-01-01T11:00:00Z","Servers":["192.0.2.1"],"Failed":false}`
	const failed = `{"Checked":"2026-01-01T12:00:00Z","Servers":["192.0.2.1"],"Failed":true}`
	const warning = "Another DHCP server answers on this network"
	for name, tc := range map[string]struct {
		reports string
		want    []string
		reject  string
	}{
		"before the first result": {"", []string{"no result yet"}, warning},
		"no other server":         {none, []string{"none answered", "2026-01-01 10:00 UTC"}, warning},
		"server appears":          {none + "\n" + found, []string{warning, "<code>192.0.2.1</code>", "2026-01-01 11:00 UTC"}, "none answered"},
		"server disappears":       {found + "\n" + none, []string{"none answered"}, warning},
		"check fails":             {found + "\n" + failed, []string{"failed", warning, "2026-01-01 12:00 UTC"}, "none answered"},
	} {
		t.Run(name, func(t *testing.T) {
			var latest atomic.Pointer[serverCheck]
			followChecks(strings.NewReader(tc.reports), &latest)
			req := httptest.NewRequest(http.MethodGet, "/", nil)
			req.RemoteAddr = supervisorIP + ":1234"
			res := httptest.NewRecorder()
			leaseHandler("end0", file, &latest).ServeHTTP(res, req)
			body := res.Body.String()
			for _, want := range tc.want {
				if !strings.Contains(body, want) {
					t.Errorf("page does not contain %q", want)
				}
			}
			if strings.Contains(body, tc.reject) {
				t.Errorf("page contains %q", tc.reject)
			}
		})
	}
}
