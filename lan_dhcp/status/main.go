package main

import (
	"bufio"
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

const (
	supervisorIP = "172.30.32.2"
	ingressHost  = "172.30.32.1" // Supervisor connects to its bridge gateway for host-network apps.
)

//go:embed status.html
var statusHTML string
var statusPage = template.Must(template.New("status").Funcs(template.FuncMap{
	"utc":      formatUTC,
	"duration": formatDuration,
}).Parse(statusHTML))

var errUnsupportedSupervisor = errors.New("the lease page requires Supervisor 2026.10.2 or newer")

func main() {
	if len(os.Args) == 2 && os.Args[1] == "ingress-port" {
		port, err := supervisorPort()
		if err != nil {
			log.Fatalf("LAN DHCP status: %v", err)
		}
		fmt.Println(port)
		return
	}
	if len(os.Args) == 3 && os.Args[1] == "watch-servers" {
		watchServers(os.Args[2], os.Stdout)
	}
	if len(os.Args) == 3 && os.Args[1] == "dhcp-servers" {
		servers, err := discoverServers(os.Args[2], discoverWait)
		if err != nil {
			log.Fatalf("LAN DHCP status: %v", err)
		}
		// The entrypoint can't capture this output: a stop request must be able to interrupt its wait.
		if len(servers) == 0 {
			fmt.Printf("lan-dhcp: no other DHCP server answered on %s\n", os.Args[2])
		}
		for _, server := range servers {
			fmt.Printf("lan-dhcp: WARNING: another DHCP server answers on this network: %s; turn one of them off\n", server)
		}
		return
	}
	if len(os.Args) != 3 {
		log.Fatal("usage: lan-dhcp-status <port> <interface>")
	}

	// The entrypoint opens the active lease file after merging any seed. dnsmasq
	// updates that inode in place. The status process only receives a read descriptor.
	leases := os.NewFile(3, "dnsmasq.leases")
	info, err := leases.Stat()
	if err != nil || !info.Mode().IsRegular() {
		log.Fatal("LAN DHCP status: missing lease file descriptor")
	}
	var latestCheck atomic.Pointer[serverCheck]
	go followChecks(os.Stdin, &latestCheck)
	server := &http.Server{
		Handler:           leaseHandler(os.Args[2], leases, &latestCheck),
		ReadHeaderTimeout: 5 * time.Second,
		WriteTimeout:      10 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    16 << 10,
	}
	listener, err := net.Listen("tcp4", net.JoinHostPort(ingressHost, os.Args[1]))
	if err != nil {
		log.Fatalf("LAN DHCP status: %v", err)
	}
	log.Fatal(server.Serve(listener))
}

type lease struct {
	Address  netip.Addr
	MAC      string
	Hostname string
	Expires  time.Time // zero for a lease that never expires
}

// leaseFile is what the lease file holds at one moment.
type leaseFile struct {
	Leases     []lease // active IPv4 leases, by address
	Unreadable int     // lines that are not a lease or another dnsmasq record
	Changed    time.Time
}

func parseLeases(reader io.Reader, now time.Time) (leaseFile, error) {
	var file leaseFile
	scanner := bufio.NewScanner(reader)
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) == 0 || slices.Contains([]string{"duid", "vendorclass", "agent-info"}, fields[0]) {
			continue
		}
		if len(fields) != 5 {
			file.Unreadable++
			continue
		}
		expires, expiresErr := strconv.ParseInt(fields[0], 10, 64)
		ip, ipErr := netip.ParseAddr(fields[2])
		if expiresErr != nil || ipErr != nil {
			file.Unreadable++
			continue
		}
		if !ip.Is4() || (expires != 0 && expires <= now.Unix()) {
			continue
		}
		item := lease{Address: ip, MAC: fields[1], Hostname: fields[3]}
		if item.Hostname == "*" {
			item.Hostname = ""
		}
		if expires != 0 {
			item.Expires = time.Unix(expires, 0)
		}
		file.Leases = append(file.Leases, item)
	}
	// dnsmasq writes its newest lease first, and reverses the whole order on every restart.
	slices.SortFunc(file.Leases, func(a, b lease) int { return a.Address.Compare(b.Address) })
	return file, scanner.Err()
}

// The page has no script to show local time, so it pairs each UTC time with a duration.
func formatUTC(t time.Time) string {
	return t.UTC().Format("2006-01-02 15:04 UTC")
}

func formatDuration(d time.Duration) string {
	minutes := int(d.Minutes())
	switch {
	case minutes < 1:
		return "less than 1 min"
	case minutes < 60:
		return fmt.Sprintf("%d min", minutes)
	case minutes < 48*60:
		return fmt.Sprintf("%d h %d min", minutes/60, minutes%60)
	default:
		return fmt.Sprintf("%d days %d h", minutes/(24*60), minutes/60%24)
	}
}

func leaseHandler(iface string, file *os.File, latestCheck *atomic.Pointer[serverCheck]) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host, _, err := net.SplitHostPort(r.RemoteAddr)
		if err != nil || host != supervisorIP {
			http.Error(w, "Forbidden", http.StatusForbidden)
			return
		}
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			w.Header().Set("Allow", "GET, HEAD")
			http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
			return
		}

		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'self'; form-action 'none'")
		w.Header().Set("X-Content-Type-Options", "nosniff")

		now := time.Now()
		leases, err := readCurrentLeases(file, now)
		if err != nil {
			log.Printf("LAN DHCP status: read leases: %v", err)
			http.Error(w, "Could not read the lease file. The app log has the reason.", http.StatusServiceUnavailable)
			return
		}
		var page bytes.Buffer
		if err := statusPage.Execute(&page, struct {
			Interface string
			Now       time.Time
			Check     *serverCheck // nil until the first check ends
			leaseFile
		}{iface, now, latestCheck.Load(), leases}); err != nil {
			log.Printf("LAN DHCP status: render leases: %v", err)
			http.Error(w, "Could not display leases", http.StatusInternalServerError)
			return
		}
		if r.Method == http.MethodGet {
			_, _ = page.WriteTo(w)
		}
	})
}

func readCurrentLeases(file *os.File, now time.Time) (leaseFile, error) {
	before, err := file.Stat()
	if err != nil {
		return leaseFile{}, err
	}
	// A SectionReader gives concurrent requests independent offsets.
	leases, err := parseLeases(io.NewSectionReader(file, 0, 4<<20), now)
	if err != nil {
		return leaseFile{}, err
	}
	after, err := file.Stat()
	if err != nil {
		return leaseFile{}, err
	}
	// dnsmasq truncates and rewrites the lease file in place.
	if before.Size() != after.Size() || !before.ModTime().Equal(after.ModTime()) {
		leases, err = parseLeases(io.NewSectionReader(file, 0, 4<<20), now)
	}
	leases.Changed = after.ModTime()
	return leases, err
}

func supervisorPort() (int, error) {
	transport := &http.Transport{}
	token := os.Getenv("SUPERVISOR_TOKEN")
	if socket := os.Getenv("SUPERVISOR_SOCKET"); socket != "" {
		transport.DialContext = func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", socket)
		}
		token = "" // Supervisor authenticates callers on the per-app socket.
	}
	client := &http.Client{
		Transport:     transport,
		Timeout:       2 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	port, err := discoverIngressPort(client, "http://"+supervisorIP, token)
	for _, delay := range []time.Duration{250 * time.Millisecond, 500 * time.Millisecond} {
		if err == nil || errors.Is(err, errUnsupportedSupervisor) {
			break
		}
		time.Sleep(delay)
		port, err = discoverIngressPort(client, "http://"+supervisorIP, token)
	}
	return port, err
}

func discoverIngressPort(client *http.Client, baseURL, token string) (int, error) {
	system, err := readSupervisorInfo(client, baseURL+"/info", token)
	if err != nil {
		return 0, err
	}
	if !supportsAdminIngress(system.Version) {
		return 0, errUnsupportedSupervisor
	}
	app, err := readSupervisorInfo(client, baseURL+"/addons/self/info", token)
	if err != nil {
		return 0, err
	}
	if app.Port < 1 || app.Port > 65535 {
		return 0, fmt.Errorf("Supervisor did not assign an ingress port")
	}
	return app.Port, nil
}

func supportsAdminIngress(version string) bool {
	// Supervisor 2026.10.2 began enforcing panel_admin on sessions.
	var year, month, patch int
	if _, err := fmt.Sscanf(version, "%d.%d.%d", &year, &month, &patch); err != nil {
		return false
	}
	return year > 2026 || year == 2026 && (month > 10 || month == 10 && (patch > 2 || patch == 2 && version == "2026.10.2"))
}

type supervisorInfo struct {
	Version string `json:"supervisor"`
	Port    int    `json:"ingress_port"`
}

func readSupervisorInfo(client *http.Client, endpoint, token string) (supervisorInfo, error) {
	req, err := http.NewRequest(http.MethodGet, endpoint, nil)
	if err != nil {
		return supervisorInfo{}, err
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := client.Do(req)
	if err != nil {
		return supervisorInfo{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return supervisorInfo{}, fmt.Errorf("Supervisor %s returned HTTP %d", req.URL.Path, resp.StatusCode)
	}
	var info struct {
		Result string
		Data   supervisorInfo
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&info); err != nil {
		return supervisorInfo{}, fmt.Errorf("read Supervisor %s: %w", req.URL.Path, err)
	}
	if info.Result != "ok" {
		return supervisorInfo{}, fmt.Errorf("Supervisor %s returned %q", req.URL.Path, info.Result)
	}
	return info.Data, nil
}
