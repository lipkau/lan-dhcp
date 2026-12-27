package main

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestParseLeases(t *testing.T) {
	now := time.Unix(1800000000, 0)
	contents := `1800003600 02:00:00:00:00:01 192.0.2.100 tablet *
0 02:00:00:00:00:02 192.0.2.20 * *
1799999999 02:00:00:00:00:03 192.0.2.102 expired *
vendorclass 192.0.2.100 61:62
agent-info 192.0.2.100 01:02
duid 00:00
1800003600 1234 2001:db8::100 ipv6 *

1800003600 02:00:00:00:00:05 192.0.2.105 incomplete
soon 02:00:00:00:00:06 192.0.2.106 bad-expiry *
1800003600 02:00:00:00:00:07 192.0.2.300 bad-address *`
	file, err := parseLeases(strings.NewReader(contents), now)
	if err != nil || len(file.Leases) != 2 {
		t.Fatalf("parseLeases() = %#v, %v", file, err)
	}
	if first := file.Leases[0]; first.Address.String() != "192.0.2.20" || first.Hostname != "" || !first.Expires.IsZero() {
		t.Errorf("indefinite lease on the lowest address = %#v", first)
	}
	if second := file.Leases[1]; second.Address.String() != "192.0.2.100" || second.Hostname != "tablet" ||
		!second.Expires.Equal(now.Add(time.Hour)) {
		t.Errorf("timed lease = %#v", second)
	}
	if file.Unreadable != 3 {
		t.Errorf("unreadable lines = %d, want 3", file.Unreadable)
	}
}

func TestFormatDuration(t *testing.T) {
	for d, want := range map[time.Duration]string{
		59 * time.Second:               "less than 1 min",
		59*time.Minute + time.Second:   "59 min",
		11*time.Hour + 20*time.Minute:  "11 h 20 min",
		48 * time.Hour:                 "2 days 0 h",
		7*24*time.Hour - 1*time.Minute: "6 days 23 h",
	} {
		if got := formatDuration(d); got != want {
			t.Errorf("formatDuration(%v) = %q, want %q", d, got, want)
		}
	}
}

func TestLeasePageStates(t *testing.T) {
	soon := time.Now().Add(90*time.Minute + 30*time.Second).Unix()
	cases := []struct {
		name     string
		contents string
		changed  time.Duration
		want     []string
		reject   []string
	}{
		{"empty file", "", -3*time.Hour - 30*time.Second,
			[]string{"No device has an active lease", "(3 h 0 min ago)"}, []string{"could not be read", "<table>"}},
		{"timed lease", fmt.Sprintf("%d 02:00:00:00:00:01 192.0.2.100 tablet *\n", soon), 0,
			[]string{"in 1 h 30 min", "(less than 1 min ago)"}, []string{"could not be read", "Never"}},
		{"damaged file", "0 02:00:00:00:00:01 192.0.2.100 tablet *\n0 02:00", 0,
			[]string{"192.0.2.100", "1 line of the lease file could not be read"}, nil},
		{"clock set back", "", time.Hour, []string{"last changed"}, []string{" ago)"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "leases")
			if err := os.WriteFile(path, []byte(tc.contents), 0o600); err != nil {
				t.Fatal(err)
			}
			changed := time.Now().Add(tc.changed)
			if err := os.Chtimes(path, changed, changed); err != nil {
				t.Fatal(err)
			}
			file, err := os.Open(path)
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()
			req := httptest.NewRequest(http.MethodGet, "/", nil)
			req.RemoteAddr = supervisorIP + ":1234"
			res := httptest.NewRecorder()
			leaseHandler("end0", file, new(atomic.Pointer[serverCheck])).ServeHTTP(res, req)
			body := res.Body.String()
			for _, want := range tc.want {
				if !strings.Contains(body, want) {
					t.Errorf("page does not contain %q", want)
				}
			}
			for _, reject := range tc.reject {
				if strings.Contains(body, reject) {
					t.Errorf("page contains %q", reject)
				}
			}
		})
	}
}

func TestLeasePage(t *testing.T) {
	leases, err := os.CreateTemp(t.TempDir(), "leases")
	if err != nil {
		t.Fatal(err)
	}
	defer leases.Close()
	if _, err := leases.WriteString("0 02:00:00:00:00:01 192.0.2.100 <unsafe> *\n"); err != nil {
		t.Fatal(err)
	}
	handler := leaseHandler("end0", leases, new(atomic.Pointer[serverCheck]))
	cases := []struct {
		name   string
		method string
		path   string
		peer   string
		want   int
	}{
		{"Supervisor GET", http.MethodGet, "/", supervisorIP, http.StatusOK},
		{"Supervisor HEAD", http.MethodHead, "/", supervisorIP, http.StatusOK},
		{"direct request", http.MethodGet, "/", "192.0.2.50", http.StatusForbidden},
		{"write request", http.MethodPost, "/", supervisorIP, http.StatusMethodNotAllowed},
		{"unknown path", http.MethodGet, "/data", supervisorIP, http.StatusNotFound},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(tc.method, tc.path, nil)
			req.RemoteAddr = tc.peer + ":1234"
			req.Header.Set("X-Forwarded-For", supervisorIP)
			res := httptest.NewRecorder()
			handler.ServeHTTP(res, req)
			if res.Code != tc.want {
				t.Fatalf("HTTP status = %d, want %d", res.Code, tc.want)
			}
			body := res.Body.String()
			if tc.want == http.StatusOK && tc.method == http.MethodGet {
				for _, want := range []string{"end0", "192.0.2.100", "&lt;unsafe&gt;"} {
					if !strings.Contains(body, want) {
						t.Errorf("page does not contain %q", want)
					}
				}
				if res.Header().Get("Cache-Control") != "no-store" {
					t.Error("lease page must not be cached")
				}
			} else if strings.Contains(body, "192.0.2.100") {
				t.Error("response exposed lease data")
			}
		})
	}
}

func TestDiscoverIngressPort(t *testing.T) {
	cases := []struct {
		version string
		body    string
		want    int
	}{
		{"2026.10.2", `{"result":"ok","data":{"ingress_port":8099}}`, 8099},
		{"2026.11.0", `{"result":"ok","data":{"ingress_port":0}}`, 0},
		{"2026.11.0", `{"result":"error","data":{"ingress_port":62042}}`, 0},
		{"2026.10.1", `{"result":"ok","data":{"ingress_port":62042}}`, 0},
		{"2026.10.2.dev1", `{"result":"ok","data":{"ingress_port":62042}}`, 0},
	}
	for _, tc := range cases {
		t.Run(tc.version+" "+tc.body, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Header.Get("Authorization") != "Bearer test-token" {
					t.Error("Supervisor request missing token")
				}
				switch r.URL.Path {
				case "/info":
					_, _ = fmt.Fprintf(w, `{"result":"ok","data":{"supervisor":%q}}`, tc.version)
				case "/addons/self/info":
					_, _ = io.WriteString(w, tc.body)
				default:
					t.Errorf("unexpected Supervisor request %s", r.URL.Path)
					w.WriteHeader(http.StatusNotFound)
				}
			}))
			defer server.Close()
			got, err := discoverIngressPort(server.Client(), server.URL, "test-token")
			if got != tc.want || (err == nil) != (tc.want != 0) {
				t.Errorf("discoverIngressPort() = %d, %v, want %d", got, err, tc.want)
			}
		})
	}
}
