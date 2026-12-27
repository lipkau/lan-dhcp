package main

import (
	"encoding/json"
	"io"
	"log"
	"net"
	"net/netip"
	"os/signal"
	"slices"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	watchInterval = time.Hour
	// A dnsmasq that is still pinging an address for another device answers only after a second ping,
	// too late for discoverWait. Nothing waits for this check, so it can take longer.
	watchWait = 10 * time.Second
)

// serverCheck is one check for other DHCP servers. The watcher sends it to the lease page as JSON.
type serverCheck struct {
	Checked time.Time
	Servers []netip.Addr // after a failed check, the servers found before it
	Failed  bool
}

// watchServers looks for other DHCP servers on iface until the container stops. It logs each server
// that appears or disappears, and writes every result to reports.
func watchServers(iface string, reports io.Writer) {
	// Without this, Go exits on a write to a closed standard output. The log must keep its warnings
	// when the lease page is unavailable.
	signal.Ignore(syscall.SIGPIPE)
	log.SetFlags(log.LstdFlags | log.LUTC)

	var last serverCheck
	for ; ; time.Sleep(watchInterval) {
		found, err := discoverServers(iface, watchWait)
		var own []net.Addr
		if err == nil {
			own, err = net.InterfaceAddrs()
		}
		check := serverCheck{Checked: time.Now().UTC(), Servers: last.Servers, Failed: err != nil}
		if err != nil {
			log.Printf("lan-dhcp: WARNING: could not check for other DHCP servers: %v", err)
		} else {
			check.Servers = withoutOwn(found, own)
			logServerChanges(last.Servers, check.Servers)
		}
		_ = json.NewEncoder(reports).Encode(check)
		last = check
	}
}

// withoutOwn drops this host's addresses from servers: dnsmasq receives the check's broadcast too,
// and answers it.
func withoutOwn(servers []netip.Addr, own []net.Addr) []netip.Addr {
	others := slices.DeleteFunc(slices.Clone(servers), func(server netip.Addr) bool {
		return slices.ContainsFunc(own, func(addr net.Addr) bool {
			prefix, err := netip.ParsePrefix(addr.String())
			return err == nil && prefix.Addr() == server
		})
	})
	slices.SortFunc(others, netip.Addr.Compare)
	return others
}

func logServerChanges(before, now []netip.Addr) {
	for _, server := range now {
		if !slices.Contains(before, server) {
			log.Printf("lan-dhcp: WARNING: another DHCP server answers on this network: %s; turn one of them off", server)
		}
	}
	for _, server := range before {
		if !slices.Contains(now, server) {
			log.Printf("lan-dhcp: the other DHCP server no longer answers: %s", server)
		}
	}
}

// followChecks keeps the newest result from the watcher in latest until the watcher ends.
func followChecks(reports io.Reader, latest *atomic.Pointer[serverCheck]) {
	for decoder := json.NewDecoder(reports); ; {
		var check serverCheck
		if err := decoder.Decode(&check); err != nil {
			log.Printf("LAN DHCP status: no more checks for other DHCP servers: %v", err)
			return
		}
		latest.Store(&check)
	}
}
