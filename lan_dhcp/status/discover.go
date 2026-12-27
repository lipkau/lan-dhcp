package main

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"syscall"
	"time"
)

const (
	// dnsmasq pings an address for 3 seconds before it offers it, so a shorter wait would miss it.
	discoverWait   = 5 * time.Second
	discoverResend = time.Second

	soBindToDevice = 25 // syscall.SO_BINDTODEVICE, which other systems lack; the image runs on Linux only.

	dhcpServerPort     = 67
	dhcpClientPort     = 68
	bootReply          = 2
	optionMessageType  = 53
	optionServerID     = 54
	messageDiscover    = 1
	messageOffer       = 2
	dhcpOptionsOffset  = 240
	dhcpMinMessageSize = 300 // Some servers ignore shorter messages (RFC 1542, section 2.1).
)

var dhcpMagicCookie = []byte{99, 130, 83, 99}

// discoverServers broadcasts a DHCP discover on iface and returns every server that offers an
// address within wait. It never requests an offered address, so it takes no lease.
func discoverServers(iface string, wait time.Duration) ([]netip.Addr, error) {
	link, err := net.InterfaceByName(iface)
	if err != nil {
		return nil, err
	}
	// The interface's own MAC address keeps a made-up device out of the other server's lists.
	id := make([]byte, 4)
	rand.Read(id)
	message := discoverMessage(id, link.HardwareAddr)

	fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_DGRAM, 0)
	if err != nil {
		return nil, fmt.Errorf("open socket: %w", err)
	}
	defer syscall.Close(fd)
	poll := syscall.NsecToTimeval(int64(100 * time.Millisecond))
	if err := errors.Join(
		syscall.SetsockoptString(fd, syscall.SOL_SOCKET, soBindToDevice, iface),
		syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_BROADCAST, 1),
		// A DHCP client on this host may hold the port.
		syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1),
		syscall.SetsockoptTimeval(fd, syscall.SOL_SOCKET, syscall.SO_RCVTIMEO, &poll),
	); err != nil {
		return nil, fmt.Errorf("set up socket: %w", err)
	}
	if err := syscall.Bind(fd, &syscall.SockaddrInet4{Port: dhcpClientPort}); err != nil {
		return nil, fmt.Errorf("bind UDP port %d: %w", dhcpClientPort, err)
	}

	broadcast := &syscall.SockaddrInet4{Port: dhcpServerPort, Addr: [4]byte{255, 255, 255, 255}}
	var servers []netip.Addr
	buffer := make([]byte, 1500)
	start := time.Now()
	for sent := 0; time.Since(start) < wait; {
		// The first message can get lost while a switch port is still coming up.
		if sent < 2 && time.Since(start) >= time.Duration(sent)*discoverResend {
			if err := syscall.Sendto(fd, message, 0, broadcast); err != nil {
				return nil, fmt.Errorf("send discover: %w", err)
			}
			sent++
		}
		n, from, err := syscall.Recvfrom(fd, buffer, 0)
		if errors.Is(err, syscall.EAGAIN) || errors.Is(err, syscall.EINTR) {
			continue
		}
		if err != nil {
			return nil, fmt.Errorf("receive offer: %w", err)
		}
		source, ok := from.(*syscall.SockaddrInet4)
		if !ok {
			continue
		}
		server, ok := offeringServer(buffer[:n], id, netip.AddrFrom4(source.Addr))
		if ok && !slices.Contains(servers, server) {
			servers = append(servers, server)
		}
	}
	return servers, nil
}

// discoverMessage builds a DHCP discover (RFC 2131, section 2).
func discoverMessage(id []byte, mac net.HardwareAddr) []byte {
	message := make([]byte, dhcpMinMessageSize)
	message[0] = 1 // boot request
	message[1] = 1 // Ethernet
	message[2] = 6 // MAC address length
	copy(message[4:8], id)
	// Ask for a broadcast reply: this host does not own the offered address.
	binary.BigEndian.PutUint16(message[10:12], 0x8000)
	copy(message[28:34], mac)
	copy(message[236:], dhcpMagicCookie)
	copy(message[dhcpOptionsOffset:], []byte{optionMessageType, 1, messageDiscover, 255})
	return message
}

// offeringServer returns the server that sent packet, if it is an offer that answers message id.
func offeringServer(packet, id []byte, source netip.Addr) (netip.Addr, bool) {
	if len(packet) < dhcpOptionsOffset || packet[0] != bootReply || !bytes.Equal(packet[4:8], id) ||
		!bytes.Equal(packet[236:dhcpOptionsOffset], dhcpMagicCookie) {
		return netip.Addr{}, false
	}
	offer, server := false, source
	for options := packet[dhcpOptionsOffset:]; len(options) > 0 && options[0] != 255; {
		if options[0] == 0 { // padding has no length
			options = options[1:]
			continue
		}
		if len(options) < 2 || len(options) < 2+int(options[1]) {
			break
		}
		value := options[2 : 2+int(options[1])]
		switch {
		case options[0] == optionMessageType && len(value) == 1:
			offer = value[0] == messageOffer
		case options[0] == optionServerID && len(value) == 4:
			server = netip.AddrFrom4([4]byte(value))
		}
		options = options[2+len(value):]
	}
	return server, offer
}
