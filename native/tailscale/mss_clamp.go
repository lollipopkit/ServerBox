// Copyright (c) ServerBox Contributors
// SPDX-License-Identifier: AGPL-3.0-or-later

package main

import (
	"encoding/binary"

	"tailscale.com/net/packet"
	"tailscale.com/net/tstun"
	"tailscale.com/tsnet"
	"tailscale.com/types/ipproto"
	"tailscale.com/wgengine/filter"
)

// nestedTunnelInnerMTU is the largest inner IP packet size that still fits
// inside a 1280-byte outer tunnel (such as a system Tailscale exit node or
// IPv6 VPN) after inner WireGuard encapsulation:
//
//	1280 (outer MTU) - 40 (IPv6) - 8 (UDP) - 32 (WireGuard header + Poly1305) = 1200.
//
// Because 1200 is a multiple of 16, WireGuard adds zero padding bytes: outer
// wire packets are at most 1260 bytes over IPv4 and 1280 bytes over IPv6.
//
// We clamp TCP MSS instead of lowering the gVisor link MTU below 1280 because
// RFC 8200 / gVisor IPv6 rejects link MTUs smaller than 1280.
const (
	nestedTunnelInnerMTU = 1200
	ip4MinHeaderLen      = 20
	ip6HeaderLen         = 40
	tcpMinHeaderLen      = 20

	maxTCPMSSv4 = nestedTunnelInnerMTU - ip4MinHeaderLen - tcpMinHeaderLen // 1160
	maxTCPMSSv6 = nestedTunnelInnerMTU - ip6HeaderLen - tcpMinHeaderLen    // 1140

	tcpChecksumOffset = 16
	tcpOptEOL         = 0
	tcpOptNOP         = 1
	tcpOptMSS         = 2
	tcpOptMSSLen      = 4
)

// installTCPMSSClamp hooks both outbound and inbound packet paths on srv's
// tstun.Wrapper to clamp TCP MSS options on SYN and SYN-ACK packets.
// Must be called after srv.Start() succeeds.
func installTCPMSSClamp(srv *tsnet.Server) {
	if srv == nil {
		return
	}
	sys := srv.Sys()
	if sys == nil {
		return
	}
	tunWrap, ok := sys.Tun.GetOK()
	if !ok || tunWrap == nil {
		return
	}
	installTCPMSSClampOnTun(tunWrap)
}

func installTCPMSSClampOnTun(tunWrap *tstun.Wrapper) {
	if tunWrap == nil {
		return
	}
	prevOut := tunWrap.PreFilterPacketOutboundToWireGuardAppConnectorIntercept.Load()
	tunWrap.PreFilterPacketOutboundToWireGuardAppConnectorIntercept.Store(
		func(p *packet.Parsed, t *tstun.Wrapper) filter.Response {
			if prevOut != nil {
				if res := prevOut(p, t); res.IsDrop() {
					return res
				}
			}
			clampTCPMSS(p)
			return filter.Accept
		},
	)

	prevIn := tunWrap.PostFilterPacketInboundFromWireGuardAppConnector.Load()
	tunWrap.PostFilterPacketInboundFromWireGuardAppConnector.Store(
		func(p *packet.Parsed, t *tstun.Wrapper) filter.Response {
			if prevIn != nil {
				if res := prevIn(p, t); res.IsDrop() {
					return res
				}
			}
			clampTCPMSS(p)
			return filter.Accept
		},
	)
}

// clampTCPMSS clamps TCP MSS options on IPv4/IPv6 SYN and SYN-ACK packets in
// place and updates the TCP checksum incrementally (RFC 1624). It reports
// whether any MSS option was modified.
//
// Outbound SYN/SYN-ACK packets from gVisor netstack are emitted via sendSynTCP
// with stack.GSO{} (NeedsCsum=false) and carry a complete TCP checksum, as do
// inbound packets from WireGuard, so RFC 1624 incremental updates are exact.
func clampTCPMSS(p *packet.Parsed) bool {
	if p == nil || p.IPProto != ipproto.TCP || (p.TCPFlags&packet.TCPSyn) == 0 {
		return false
	}

	buf := p.Buffer()
	tr := p.Transport()
	if len(buf) == 0 || len(tr) < tcpMinHeaderLen || len(tr) > len(buf) {
		return false
	}

	var maxMSS uint16
	var minIPHdrLen, ipEnd int
	switch p.IPVersion {
	case 4:
		if len(buf) < ip4MinHeaderLen {
			return false
		}
		minIPHdrLen = ip4MinHeaderLen
		ipEnd = int(binary.BigEndian.Uint16(buf[2:4]))
		maxMSS = maxTCPMSSv4
	case 6:
		if len(buf) < ip6HeaderLen {
			return false
		}
		minIPHdrLen = ip6HeaderLen
		ipEnd = ip6HeaderLen + int(binary.BigEndian.Uint16(buf[4:6]))
		maxMSS = maxTCPMSSv6
	default:
		return false
	}

	subofs := len(buf) - len(tr)
	if subofs < minIPHdrLen || ipEnd > len(buf) || ipEnd < subofs+tcpMinHeaderLen {
		return false
	}
	tr = tr[:ipEnd-subofs]

	hdrLen := int(tr[12]>>4) * 4
	if hdrLen <= tcpMinHeaderLen || hdrLen > len(tr) {
		return false
	}

	modified := false
	for i := tcpMinHeaderLen; i < hdrLen; {
		kind := tr[i]
		if kind == tcpOptEOL {
			break
		}
		if kind == tcpOptNOP {
			i++
			continue
		}
		if i+1 >= hdrLen {
			break
		}
		optLen := int(tr[i+1])
		if optLen < 2 || i+optLen > hdrLen {
			break
		}
		if kind == tcpOptMSS && optLen == tcpOptMSSLen {
			valOff := i + 2
			oldMSS := binary.BigEndian.Uint16(tr[valOff : valOff+2])
			if oldMSS > maxMSS {
				updateTCPHeaderWord(tr, valOff, maxMSS)
				modified = true
			}
		}
		i += optLen
	}
	return modified
}

// updateTCPHeaderWord writes big-endian newVal at tr[valOff:valOff+2] and
// incrementally updates the TCP checksum at tr[16:18] per RFC 1624.
// Callers must guarantee 20 <= valOff and valOff+2 <= hdrLen <= len(tr) where
// hdrLen is a multiple of 4 (so valOff+3 <= hdrLen whenever valOff is odd).
func updateTCPHeaderWord(tr []byte, valOff int, newVal uint16) {
	if valOff%2 == 0 {
		oldWord := binary.BigEndian.Uint16(tr[valOff : valOff+2])
		binary.BigEndian.PutUint16(tr[valOff:valOff+2], newVal)
		updateChecksumUint16(tr[tcpChecksumOffset:tcpChecksumOffset+2], oldWord, newVal)
		return
	}
	oldWord0 := binary.BigEndian.Uint16(tr[valOff-1 : valOff+1])
	oldWord1 := binary.BigEndian.Uint16(tr[valOff+1 : valOff+3])
	binary.BigEndian.PutUint16(tr[valOff:valOff+2], newVal)
	newWord0 := binary.BigEndian.Uint16(tr[valOff-1 : valOff+1])
	newWord1 := binary.BigEndian.Uint16(tr[valOff+1 : valOff+3])
	updateChecksumUint16(tr[tcpChecksumOffset:tcpChecksumOffset+2], oldWord0, newWord0)
	updateChecksumUint16(tr[tcpChecksumOffset:tcpChecksumOffset+2], oldWord1, newWord1)
}

// updateChecksumUint16 updates a 16-bit big-endian one's-complement checksum
// in sumField for a single 16-bit aligned word change (oldWord -> newWord)
// using RFC 1624 equation 3: HC' = ~(~HC + ~m + m').
func updateChecksumUint16(sumField []byte, oldWord, newWord uint16) {
	if oldWord == newWord {
		return
	}
	hc := binary.BigEndian.Uint16(sumField)
	sum := uint32(^hc) + uint32(^oldWord) + uint32(newWord)
	sum = (sum & 0xFFFF) + (sum >> 16)
	sum = (sum & 0xFFFF) + (sum >> 16)
	binary.BigEndian.PutUint16(sumField, ^uint16(sum))
}
