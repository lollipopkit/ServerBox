package main

import (
	"net"
	"net/netip"
	"testing"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/types/key"
)

// peerAddrInStatus is what keeps a peer-only dial inside the netmap: it must
// name a peer IP or a MagicDNS name and nothing a resolver could answer.
func TestPeerAddrInStatus(t *testing.T) {
	v4 := netip.MustParseAddr("100.64.0.10")
	v6 := netip.MustParseAddr("fd7a:115c:a1e0::10")
	var peerKey key.NodePublic
	st := &ipnstate.Status{
		CurrentTailnet: &ipnstate.TailnetStatus{MagicDNSEnabled: true},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			peerKey: {
				DNSName:      "box.lab.ts.net.",
				TailscaleIPs: []netip.Addr{v6, v4},
			},
		},
	}

	for _, tc := range []struct {
		host string
		want netip.Addr
	}{
		{"100.64.0.10", v4},
		{"[100.64.0.10]", v4},
		{"fd7a:115c:a1e0::10", v6},
		{"[fd7a:115c:a1e0::10]", v6},
		{"box.lab.ts.net", v4},
		{"BOX.LAB.TS.NET.", v4},
	} {
		got, why := peerAddrInStatus(st, tc.host)
		if got != tc.want {
			t.Errorf("peerAddrInStatus(%q) = %v (%s), want %v", tc.host, got, why, tc.want)
		}
	}

	for _, host := range []string{
		// A trailing dot or a zone id makes an IP literal a name: tsnet parses
		// neither as that address, so a check that stripped them would pass a
		// dial that lands elsewhere.
		"100.64.0.10.",
		"fd7a:115c:a1e0::10%en0",
		"100.64.0.10%en0",
		// Not a peer, a bare host name, or a name outside the tailnet.
		"100.64.0.11",
		"box",
		"box.example.com",
		"",
	} {
		if got, why := peerAddrInStatus(st, host); got.IsValid() {
			t.Errorf("peerAddrInStatus(%q) = %v (%s), want no peer", host, got, why)
		}
	}

	// A MagicDNS name proves nothing while MagicDNS is off, and a peer IP
	// still does.
	st.CurrentTailnet.MagicDNSEnabled = false
	if got, _ := peerAddrInStatus(st, "box.lab.ts.net"); got.IsValid() {
		t.Errorf("MagicDNS name accepted with MagicDNS off: %v", got)
	}
	if got, _ := peerAddrInStatus(st, "100.64.0.10"); got != v4 {
		t.Errorf("peer IP rejected with MagicDNS off: %v", got)
	}

	if got, _ := peerAddrInStatus(nil, "100.64.0.10"); got.IsValid() {
		t.Errorf("peer IP accepted without a status: %v", got)
	}
}

// addrIsOwnTailnet is the post-dial half of the peer-only promise: a peer that
// left the netmap would be dialed over the host network, where the local
// address is no longer one of this node's tailnet IPs.
func TestAddrIsOwnTailnet(t *testing.T) {
	v4 := netip.MustParseAddr("100.64.0.2")
	v6 := netip.MustParseAddr("fd7a:115c:a1e0::2")
	tcp := func(ip string) net.Addr {
		return &net.TCPAddr{IP: net.ParseIP(ip), Port: 3770}
	}
	for _, tc := range []struct {
		name string
		addr net.Addr
		want bool
	}{
		{"own v4", tcp("100.64.0.2"), true},
		{"own v6", tcp("fd7a:115c:a1e0::2"), true},
		{"another peer", tcp("100.64.0.3"), false},
		{"host network", tcp("192.168.1.5"), false},
		{"zoned v6", &net.TCPAddr{IP: net.ParseIP("fe80::1"), Zone: "en0", Port: 3770}, false},
		{"no port", addrString("100.64.0.2"), false},
		{"nil", nil, false},
	} {
		if got := addrIsOwnTailnet(tc.addr, v4, v6); got != tc.want {
			t.Errorf("%s: addrIsOwnTailnet(%v) = %v, want %v", tc.name, tc.addr, got, tc.want)
		}
	}
}

type addrString string

func (a addrString) Network() string { return "tcp" }
func (a addrString) String() string  { return string(a) }
