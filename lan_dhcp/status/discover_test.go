package main

import (
	"net"
	"net/netip"
	"testing"
)

func TestOfferingServer(t *testing.T) {
	id := []byte{1, 2, 3, 4}
	source := netip.MustParseAddr("192.0.2.1")
	reply := func(options ...byte) []byte {
		packet := discoverMessage(id, net.HardwareAddr{2, 0, 0, 0, 0, 1})[:dhcpOptionsOffset]
		packet[0] = bootReply
		return append(packet, options...)
	}
	request := reply(53, 1, 2, 255)
	request[0] = 1
	otherID := reply(53, 1, 2, 255)
	otherID[4] = 9

	for name, tc := range map[string]struct {
		packet []byte
		want   string // empty when the packet is not an offer to us
	}{
		"offer":                {reply(53, 1, 2, 54, 4, 192, 0, 2, 9, 255), "192.0.2.9"},
		"padding, other order": {reply(0, 54, 4, 192, 0, 2, 9, 0, 53, 1, 2, 255), "192.0.2.9"},
		"no server identifier": {reply(53, 1, 2, 255), "192.0.2.1"},
		"cut short":            {reply(53, 1, 2, 54, 4, 192), "192.0.2.1"},
		"acknowledgement":      {reply(53, 1, 5, 54, 4, 192, 0, 2, 9, 255), ""},
		"no options":           {reply(), ""},
		"option without value": {reply(53), ""},
		"request":              {request, ""},
		"answer to another":    {otherID, ""},
		"too short":            {[]byte{bootReply}, ""},
	} {
		got, ok := offeringServer(tc.packet, id, source)
		if ok != (tc.want != "") || (ok && got.String() != tc.want) {
			t.Errorf("%s: offeringServer() = %v, %v, want %q", name, got, ok, tc.want)
		}
	}
}
