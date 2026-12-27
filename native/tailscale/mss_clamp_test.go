// Copyright (c) ServerBox Contributors
// SPDX-License-Identifier: AGPL-3.0-or-later

package main

import (
	"bytes"
	"encoding/binary"
	"net/netip"
	"testing"

	"tailscale.com/net/packet"
	"tailscale.com/net/tstun"
	"tailscale.com/types/ipproto"
	"tailscale.com/types/logger"
	"tailscale.com/util/eventbus"
	"tailscale.com/util/usermetric"
	"tailscale.com/wgengine/filter"
)

func buildIPv4TCPPacket(src, dst [4]byte, srcPort, dstPort uint16, flags byte, ipOpts, tcpOpts, payload []byte) []byte {
	ipHdrLen := ip4MinHeaderLen + len(ipOpts)
	tcpHdrLen := tcpMinHeaderLen + len(tcpOpts)
	totalLen := ipHdrLen + tcpHdrLen + len(payload)

	pkt := make([]byte, totalLen)
	pkt[0] = byte(4<<4 | (ipHdrLen / 4))
	binary.BigEndian.PutUint16(pkt[2:4], uint16(totalLen))
	pkt[8] = 64
	pkt[9] = byte(ipproto.TCP)
	copy(pkt[12:16], src[:])
	copy(pkt[16:20], dst[:])
	copy(pkt[20:ipHdrLen], ipOpts)
	binary.BigEndian.PutUint16(pkt[10:12], ipChecksum(pkt[:ipHdrLen]))

	tr := pkt[ipHdrLen:]
	binary.BigEndian.PutUint16(tr[0:2], srcPort)
	binary.BigEndian.PutUint16(tr[2:4], dstPort)
	binary.BigEndian.PutUint32(tr[4:8], 0x01020304)
	binary.BigEndian.PutUint32(tr[8:12], 0x05060708)
	tr[12] = byte((tcpHdrLen / 4) << 4)
	tr[13] = flags
	binary.BigEndian.PutUint16(tr[14:16], 65535)
	copy(tr[tcpMinHeaderLen:tcpHdrLen], tcpOpts)
	copy(tr[tcpHdrLen:], payload)
	binary.BigEndian.PutUint16(tr[16:18], tcpChecksumV4(src, dst, tr))
	return pkt
}

func buildIPv6TCPPacket(src, dst [16]byte, srcPort, dstPort uint16, flags byte, tcpOpts, payload []byte) []byte {
	tcpHdrLen := tcpMinHeaderLen + len(tcpOpts)
	tcpLen := tcpHdrLen + len(payload)
	pkt := make([]byte, ip6HeaderLen+tcpLen)

	pkt[0] = 6 << 4
	binary.BigEndian.PutUint16(pkt[4:6], uint16(tcpLen))
	pkt[6] = byte(ipproto.TCP)
	pkt[7] = 64
	copy(pkt[8:24], src[:])
	copy(pkt[24:40], dst[:])

	tr := pkt[ip6HeaderLen:]
	binary.BigEndian.PutUint16(tr[0:2], srcPort)
	binary.BigEndian.PutUint16(tr[2:4], dstPort)
	binary.BigEndian.PutUint32(tr[4:8], 0x11223344)
	binary.BigEndian.PutUint32(tr[8:12], 0x55667788)
	tr[12] = byte((tcpHdrLen / 4) << 4)
	tr[13] = flags
	binary.BigEndian.PutUint16(tr[14:16], 65535)
	copy(tr[tcpMinHeaderLen:tcpHdrLen], tcpOpts)
	copy(tr[tcpHdrLen:], payload)
	binary.BigEndian.PutUint16(tr[16:18], tcpChecksumV6(src, dst, tr))
	return pkt
}

func ipChecksum(hdr []byte) uint16 {
	var sum uint32
	for i := 0; i+1 < len(hdr); i += 2 {
		sum += uint32(binary.BigEndian.Uint16(hdr[i : i+2]))
	}
	if len(hdr)%2 == 1 {
		sum += uint32(hdr[len(hdr)-1]) << 8
	}
	for sum>>16 != 0 {
		sum = (sum & 0xFFFF) + (sum >> 16)
	}
	return ^uint16(sum)
}

func tcpChecksumV4(src, dst [4]byte, tcpSeg []byte) uint16 {
	var sum uint32
	sum += uint32(binary.BigEndian.Uint16(src[0:2]))
	sum += uint32(binary.BigEndian.Uint16(src[2:4]))
	sum += uint32(binary.BigEndian.Uint16(dst[0:2]))
	sum += uint32(binary.BigEndian.Uint16(dst[2:4]))
	sum += uint32(ipproto.TCP)
	sum += uint32(len(tcpSeg))
	return finishTCPChecksum(sum, tcpSeg)
}

func tcpChecksumV6(src, dst [16]byte, tcpSeg []byte) uint16 {
	var sum uint32
	for i := 0; i < 16; i += 2 {
		sum += uint32(binary.BigEndian.Uint16(src[i : i+2]))
		sum += uint32(binary.BigEndian.Uint16(dst[i : i+2]))
	}
	sum += uint32(len(tcpSeg)) >> 16
	sum += uint32(len(tcpSeg)) & 0xFFFF
	sum += uint32(ipproto.TCP)
	return finishTCPChecksum(sum, tcpSeg)
}

func finishTCPChecksum(pseudoSum uint32, tcpSeg []byte) uint16 {
	sum := pseudoSum
	for i := 0; i+1 < len(tcpSeg); i += 2 {
		if i == tcpChecksumOffset {
			continue
		}
		sum += uint32(binary.BigEndian.Uint16(tcpSeg[i : i+2]))
	}
	if len(tcpSeg)%2 == 1 {
		sum += uint32(tcpSeg[len(tcpSeg)-1]) << 8
	}
	for sum>>16 != 0 {
		sum = (sum & 0xFFFF) + (sum >> 16)
	}
	return ^uint16(sum)
}

func readMSSOption(tr []byte) (uint16, bool) {
	hdrLen := int(tr[12]>>4) * 4
	for i := tcpMinHeaderLen; i < hdrLen; {
		switch tr[i] {
		case tcpOptEOL:
			return 0, false
		case tcpOptNOP:
			i++
		default:
			if i+1 >= hdrLen {
				return 0, false
			}
			optLen := int(tr[i+1])
			if optLen < 2 || i+optLen > hdrLen {
				return 0, false
			}
			if tr[i] == tcpOptMSS && optLen == tcpOptMSSLen {
				return binary.BigEndian.Uint16(tr[i+2 : i+4]), true
			}
			i += optLen
		}
	}
	return 0, false
}

func TestClampTCPMSS_IPv4(t *testing.T) {
	src := [4]byte{100, 64, 0, 2}
	dst := [4]byte{100, 64, 0, 1}

	tests := []struct {
		name      string
		flags     byte
		ipOpts    []byte
		tcpOpts   []byte
		wantMod   bool
		wantMSS   uint16
		hasMSSOpt bool
	}{
		{
			name:      "SYN even-aligned MSS 1240 clamped to 1160",
			flags:     byte(packet.TCPSyn),
			tcpOpts:   []byte{2, 4, 0x04, 0xd8, 4, 2, 8, 10, 0, 0, 0, 1, 0, 0, 0, 0, 1, 3, 3, 7},
			wantMod:   true,
			wantMSS:   maxTCPMSSv4,
			hasMSSOpt: true,
		},
		{
			name:      "SYN-ACK odd-aligned MSS 1460 after NOP clamped to 1160",
			flags:     byte(packet.TCPSynAck),
			tcpOpts:   []byte{1, 2, 4, 0x05, 0xb4, 1, 1, 1},
			wantMod:   true,
			wantMSS:   maxTCPMSSv4,
			hasMSSOpt: true,
		},
		{
			name:      "SYN with IPv4 options (IHL=24) clamped",
			flags:     byte(packet.TCPSyn),
			ipOpts:    []byte{1, 1, 1, 1},
			tcpOpts:   []byte{2, 4, 0x05, 0x00},
			wantMod:   true,
			wantMSS:   maxTCPMSSv4,
			hasMSSOpt: true,
		},
		{
			name:      "SYN MSS already equal to 1160 untouched",
			flags:     byte(packet.TCPSyn),
			tcpOpts:   []byte{2, 4, byte(maxTCPMSSv4 >> 8), byte(maxTCPMSSv4 & 0xff)},
			wantMod:   false,
			wantMSS:   maxTCPMSSv4,
			hasMSSOpt: true,
		},
		{
			name:      "SYN smaller MSS 536 untouched",
			flags:     byte(packet.TCPSyn),
			tcpOpts:   []byte{2, 4, 0x02, 0x18},
			wantMod:   false,
			wantMSS:   536,
			hasMSSOpt: true,
		},
		{
			name:      "ACK (non-SYN) with MSS option untouched",
			flags:     byte(packet.TCPAck),
			tcpOpts:   []byte{2, 4, 0x05, 0xb4},
			wantMod:   false,
			wantMSS:   1460,
			hasMSSOpt: true,
		},
		{
			name:      "SYN odd-aligned MSS flush at hdrLen end (valOff+3 == hdrLen)",
			flags:     byte(packet.TCPSyn),
			tcpOpts:   []byte{1, 1, 1, 2, 4, 0x05, 0xb4, 0},
			wantMod:   true,
			wantMSS:   maxTCPMSSv4,
			hasMSSOpt: true,
		},
		{
			name:      "SYN with no MSS option untouched",
			flags:     byte(packet.TCPSyn),
			tcpOpts:   []byte{1, 3, 3, 7},
			wantMod:   false,
			hasMSSOpt: false,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			raw := buildIPv4TCPPacket(src, dst, 40000, 22, tc.flags, tc.ipOpts, tc.tcpOpts, nil)
			orig := append([]byte(nil), raw...)

			var p packet.Parsed
			p.Decode(raw)

			gotMod := clampTCPMSS(&p)
			if gotMod != tc.wantMod {
				t.Fatalf("clampTCPMSS() = %v, want %v", gotMod, tc.wantMod)
			}
			if !tc.wantMod && !bytes.Equal(raw, orig) {
				t.Fatalf("packet mutated when no modification expected")
			}

			tr := p.Transport()
			if tc.hasMSSOpt {
				gotMSS, ok := readMSSOption(tr)
				if !ok {
					t.Fatalf("expected MSS option in header")
				}
				if gotMSS != tc.wantMSS {
					t.Fatalf("MSS = %d, want %d", gotMSS, tc.wantMSS)
				}
			}

			gotCsum := binary.BigEndian.Uint16(tr[16:18])
			wantCsum := tcpChecksumV4(src, dst, tr)
			if gotCsum != wantCsum {
				t.Fatalf("TCP checksum = 0x%04x, want 0x%04x", gotCsum, wantCsum)
			}
		})
	}
}

func TestClampTCPMSS_IPv6(t *testing.T) {
	src := netip.MustParseAddr("fd7a:115c:a1e0::1").As16()
	dst := netip.MustParseAddr("fd7a:115c:a1e0::2").As16()

	tests := []struct {
		name    string
		flags   byte
		tcpOpts []byte
		wantMod bool
		wantMSS uint16
	}{
		{
			name:    "SYN even-aligned MSS 1220 clamped to 1140",
			flags:   byte(packet.TCPSyn),
			tcpOpts: []byte{2, 4, 0x04, 0xc4, 4, 2, 1, 1},
			wantMod: true,
			wantMSS: maxTCPMSSv6,
		},
		{
			name:    "SYN-ACK odd-aligned MSS 1440 after NOP clamped to 1140",
			flags:   byte(packet.TCPSynAck),
			tcpOpts: []byte{1, 2, 4, 0x05, 0xa0, 3, 3, 7},
			wantMod: true,
			wantMSS: maxTCPMSSv6,
		},
		{
			name:    "SYN smaller MSS 1100 untouched",
			flags:   byte(packet.TCPSyn),
			tcpOpts: []byte{2, 4, 0x04, 0x4c},
			wantMod: false,
			wantMSS: 1100,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			raw := buildIPv6TCPPacket(src, dst, 50000, 22, tc.flags, tc.tcpOpts, nil)
			var p packet.Parsed
			p.Decode(raw)

			gotMod := clampTCPMSS(&p)
			if gotMod != tc.wantMod {
				t.Fatalf("clampTCPMSS() = %v, want %v", gotMod, tc.wantMod)
			}
			tr := p.Transport()
			gotMSS, ok := readMSSOption(tr)
			if !ok || gotMSS != tc.wantMSS {
				t.Fatalf("MSS = (%d, %v), want (%d, true)", gotMSS, ok, tc.wantMSS)
			}
			gotCsum := binary.BigEndian.Uint16(tr[16:18])
			wantCsum := tcpChecksumV6(src, dst, tr)
			if gotCsum != wantCsum {
				t.Fatalf("TCP checksum = 0x%04x, want 0x%04x", gotCsum, wantCsum)
			}
		})
	}
}

func TestClampTCPMSS_TCPFastOpenPayloads(t *testing.T) {
	src4 := [4]byte{100, 64, 0, 2}
	dst4 := [4]byte{100, 64, 0, 1}
	for _, payload := range [][]byte{[]byte("hello"), []byte("hello!")} {
		raw := buildIPv4TCPPacket(src4, dst4, 40000, 22, byte(packet.TCPSyn), nil, []byte{1, 2, 4, 0x05, 0xb4, 1, 1, 1}, payload)
		var p packet.Parsed
		p.Decode(raw)
		if !clampTCPMSS(&p) {
			t.Fatalf("payload len=%d: expected clamp", len(payload))
		}
		tr := p.Transport()
		if got, want := binary.BigEndian.Uint16(tr[16:18]), tcpChecksumV4(src4, dst4, tr); got != want {
			t.Fatalf("payload len=%d: checksum = 0x%04x, want 0x%04x", len(payload), got, want)
		}
	}
}

func TestClampTCPMSS_IPv6FragmentHeader(t *testing.T) {
	src := netip.MustParseAddr("fd7a:115c:a1e0::1").As16()
	dst := netip.MustParseAddr("fd7a:115c:a1e0::2").As16()

	buildFrag := func(fragOffsetFlags uint16) []byte {
		tcpOpts := []byte{2, 4, 0x04, 0xc4}
		tcpLen := tcpMinHeaderLen + len(tcpOpts)
		const fragHdrLen = 8
		pkt := make([]byte, ip6HeaderLen+fragHdrLen+tcpLen)
		pkt[0] = 6 << 4
		binary.BigEndian.PutUint16(pkt[4:6], uint16(fragHdrLen+tcpLen))
		pkt[6] = 44 // IPv6 Fragment extension header
		pkt[7] = 64
		copy(pkt[8:24], src[:])
		copy(pkt[24:40], dst[:])
		// Fragment header: NextHdr=TCP, Reserved=0, FragOff+Flags, ID
		pkt[40] = byte(ipproto.TCP)
		binary.BigEndian.PutUint16(pkt[42:44], fragOffsetFlags)
		binary.BigEndian.PutUint32(pkt[44:48], 0xdeadbeef)

		tr := pkt[ip6HeaderLen+fragHdrLen:]
		binary.BigEndian.PutUint16(tr[0:2], 50000)
		binary.BigEndian.PutUint16(tr[2:4], 22)
		tr[12] = byte((tcpLen / 4) << 4)
		tr[13] = byte(packet.TCPSyn)
		binary.BigEndian.PutUint16(tr[14:16], 65535)
		copy(tr[tcpMinHeaderLen:], tcpOpts)
		binary.BigEndian.PutUint16(tr[16:18], tcpChecksumV6(src, dst, tr))
		return pkt
	}

	t.Run("first fragment (offset 0) clamped with valid checksum", func(t *testing.T) {
		raw := buildFrag(0x0001) // offset=0, M=1
		var p packet.Parsed
		p.Decode(raw)
		if !clampTCPMSS(&p) {
			t.Fatal("expected first IPv6 fragment SYN to be clamped")
		}
		tr := p.Transport()
		if mss, ok := readMSSOption(tr); !ok || mss != maxTCPMSSv6 {
			t.Fatalf("MSS = (%d, %v), want (%d, true)", mss, ok, maxTCPMSSv6)
		}
		if got, want := binary.BigEndian.Uint16(tr[16:18]), tcpChecksumV6(src, dst, tr); got != want {
			t.Fatalf("checksum = 0x%04x, want 0x%04x", got, want)
		}
	})

	t.Run("non-first fragment untouched", func(t *testing.T) {
		raw := buildFrag(0x0008) // offset=1 (8 bytes), M=0
		orig := append([]byte(nil), raw...)
		var p packet.Parsed
		p.Decode(raw)
		if clampTCPMSS(&p) {
			t.Fatal("expected non-first IPv6 fragment to be untouched")
		}
		if !bytes.Equal(raw, orig) {
			t.Fatal("non-first IPv6 fragment was mutated")
		}
	})
}

func TestClampTCPMSS_ChecksumCornerCases(t *testing.T) {
	// Exercise RFC 1624 corner cases for both post-clamp and pre-clamp
	// checksums of 0x0000 (and non-canonical 0xFFFF peer input), ensuring we
	// never emit -0 (0xFFFF) instead of 0x0000.
	src := [4]byte{100, 64, 0, 2}
	dst := [4]byte{100, 64, 0, 1}

	tuneWindow := func(raw []byte, desired uint16) {
		tr := raw[ip4MinHeaderLen:]
		cur := tcpChecksumV4(src, dst, tr)
		win := binary.BigEndian.Uint16(tr[14:16])
		newWin := uint32(win) + uint32(^desired) + uint32(cur)
		for newWin>>16 != 0 {
			newWin = (newWin & 0xFFFF) + (newWin >> 16)
		}
		binary.BigEndian.PutUint16(tr[14:16], uint16(newWin))
		binary.BigEndian.PutUint16(tr[16:18], tcpChecksumV4(src, dst, tr))
	}

	for _, odd := range []bool{false, true} {
		var opts []byte
		if odd {
			opts = []byte{1, 2, 4, 0x04, 0xd8, 1, 1, 1}
		} else {
			opts = []byte{2, 4, 0x04, 0xd8}
		}

		// Post-clamp checksum landing on 0x0000 (RFC 1624 -0 trap), 0x0001, 0xFFFE.
		for _, targetPost := range []uint16{0x0000, 0x0001, 0xFFFE} {
			raw := buildIPv4TCPPacket(src, dst, 12345, 22, byte(packet.TCPSyn), nil, opts, nil)
			probe := append([]byte(nil), raw...)
			if odd {
				binary.BigEndian.PutUint16(probe[ip4MinHeaderLen+tcpMinHeaderLen+3:], maxTCPMSSv4)
			} else {
				binary.BigEndian.PutUint16(probe[ip4MinHeaderLen+tcpMinHeaderLen+2:], maxTCPMSSv4)
			}
			tuneWindow(probe, targetPost)
			copy(raw[ip4MinHeaderLen+14:ip4MinHeaderLen+16], probe[ip4MinHeaderLen+14:ip4MinHeaderLen+16])
			tr := raw[ip4MinHeaderLen:]
			binary.BigEndian.PutUint16(tr[16:18], tcpChecksumV4(src, dst, tr))

			var p packet.Parsed
			p.Decode(raw)
			if !clampTCPMSS(&p) {
				t.Fatalf("post-clamp target=0x%04x odd=%v: expected clamp", targetPost, odd)
			}
			got := binary.BigEndian.Uint16(tr[16:18])
			want := tcpChecksumV4(src, dst, tr)
			if got != want || got != targetPost || got == 0xFFFF {
				t.Fatalf("post-clamp target=0x%04x odd=%v: got 0x%04x, want 0x%04x", targetPost, odd, got, want)
			}
		}

		// Pre-clamp checksum equal to 0x0000 (canonical) and 0xFFFF (non-canonical peer input).
		for _, preCsum := range []uint16{0x0000, 0xFFFF} {
			raw := buildIPv4TCPPacket(src, dst, 12345, 22, byte(packet.TCPSyn), nil, opts, nil)
			tuneWindow(raw, 0x0000)
			tr := raw[ip4MinHeaderLen:]
			if gotPre := binary.BigEndian.Uint16(tr[16:18]); gotPre != 0x0000 {
				t.Fatalf("failed to construct 0x0000 pre-clamp checksum, got 0x%04x", gotPre)
			}
			binary.BigEndian.PutUint16(tr[16:18], preCsum)

			var p packet.Parsed
			p.Decode(raw)
			if !clampTCPMSS(&p) {
				t.Fatalf("pre-clamp=0x%04x odd=%v: expected clamp", preCsum, odd)
			}
			got := binary.BigEndian.Uint16(tr[16:18])
			want := tcpChecksumV4(src, dst, tr)
			if got != want || got == 0xFFFF {
				t.Fatalf("pre-clamp=0x%04x odd=%v: got 0x%04x, want 0x%04x", preCsum, odd, got, want)
			}
		}
	}
}

func TestClampTCPMSS_MalformedAndEdgeCases(t *testing.T) {
	src := [4]byte{100, 64, 0, 2}
	dst := [4]byte{100, 64, 0, 1}

	if clampTCPMSS(nil) {
		t.Fatal("nil packet should return false")
	}

	t.Run("trailing padding past IP total length ignored", func(t *testing.T) {
		raw := buildIPv4TCPPacket(src, dst, 40000, 22, byte(packet.TCPSyn), nil, []byte{2, 4, 0x05, 0x00}, nil)
		padded := append(append([]byte(nil), raw...), 0xaa, 0xbb, 0xcc, 0xdd)
		var p packet.Parsed
		p.Decode(padded)
		if !clampTCPMSS(&p) {
			t.Fatal("expected clamp to succeed with trailing buffer bytes")
		}
		tr := padded[ip4MinHeaderLen:len(raw)]
		gotCsum := binary.BigEndian.Uint16(tr[16:18])
		wantCsum := tcpChecksumV4(src, dst, tr)
		if gotCsum != wantCsum {
			t.Fatalf("checksum = 0x%04x, want 0x%04x", gotCsum, wantCsum)
		}
	})

	t.Run("malformed option length zero does not loop", func(t *testing.T) {
		raw := buildIPv4TCPPacket(src, dst, 40000, 22, byte(packet.TCPSyn), nil, []byte{3, 0, 2, 4, 0x05, 0x00, 0, 0}, nil)
		var p packet.Parsed
		p.Decode(raw)
		if clampTCPMSS(&p) {
			t.Fatal("expected malformed optLen=0 to stop parsing safely")
		}
	})

	t.Run("malformed option length 1 does not loop", func(t *testing.T) {
		raw := buildIPv4TCPPacket(src, dst, 40000, 22, byte(packet.TCPSyn), nil, []byte{3, 1, 2, 4, 0x05, 0x00, 0, 0}, nil)
		var p packet.Parsed
		p.Decode(raw)
		if clampTCPMSS(&p) {
			t.Fatal("expected malformed optLen=1 to stop parsing safely")
		}
	})

	t.Run("MSS option with wrong length ignored", func(t *testing.T) {
		raw := buildIPv4TCPPacket(src, dst, 40000, 22, byte(packet.TCPSyn), nil, []byte{2, 3, 0x05, 0x00}, nil)
		var p packet.Parsed
		p.Decode(raw)
		if clampTCPMSS(&p) {
			t.Fatal("expected MSS option with optLen=3 to be ignored")
		}
	})

	t.Run("EOL stops option parsing before MSS", func(t *testing.T) {
		raw := buildIPv4TCPPacket(src, dst, 40000, 22, byte(packet.TCPSyn), nil, []byte{0, 2, 4, 0x05, 0x00, 0, 0, 0}, nil)
		var p packet.Parsed
		p.Decode(raw)
		if clampTCPMSS(&p) {
			t.Fatal("expected EOL to stop parsing")
		}
	})

	t.Run("multiple MSS options all clamped with valid checksum", func(t *testing.T) {
		raw := buildIPv4TCPPacket(src, dst, 40000, 22, byte(packet.TCPSyn), nil, []byte{2, 4, 0x05, 0x00, 1, 2, 4, 0x05, 0xb4, 1, 1, 1}, nil)
		var p packet.Parsed
		p.Decode(raw)
		if !clampTCPMSS(&p) {
			t.Fatal("expected multiple MSS options to be clamped")
		}
		tr := p.Transport()
		if got := binary.BigEndian.Uint16(tr[22:24]); got != maxTCPMSSv4 {
			t.Fatalf("first MSS = %d, want %d", got, maxTCPMSSv4)
		}
		if got := binary.BigEndian.Uint16(tr[27:29]); got != maxTCPMSSv4 {
			t.Fatalf("second MSS = %d, want %d", got, maxTCPMSSv4)
		}
		gotCsum := binary.BigEndian.Uint16(tr[16:18])
		wantCsum := tcpChecksumV4(src, dst, tr)
		if gotCsum != wantCsum {
			t.Fatalf("checksum = 0x%04x, want 0x%04x", gotCsum, wantCsum)
		}
	})

	t.Run("malformed IPv4 IHL < 5 rejected without mutating IP header", func(t *testing.T) {
		pkt := make([]byte, 44)
		pkt[0] = 0x40 // IPv4, IHL=0 (< 5)
		binary.BigEndian.PutUint16(pkt[2:4], 44)
		pkt[9] = byte(ipproto.TCP)
		pkt[12] = 0x64 // looks like TCP dataOffset=6 (24B) if overlapping IP header
		pkt[13] = byte(packet.TCPSyn)
		copy(pkt[20:24], []byte{2, 4, 0x05, 0xb4})
		orig := append([]byte(nil), pkt...)

		var p packet.Parsed
		p.Decode(pkt)
		if clampTCPMSS(&p) {
			t.Fatal("expected IPv4 packet with IHL < 5 to be rejected")
		}
		if !bytes.Equal(pkt, orig) {
			t.Fatal("malformed IPv4 IHL < 5 packet was mutated")
		}
	})

	t.Run("truncated TCP dataOffset < 5 or exceeding IP length rejected", func(t *testing.T) {
		raw := buildIPv4TCPPacket(src, dst, 40000, 22, byte(packet.TCPSyn), nil, []byte{2, 4, 0x05, 0x00}, nil)
		// dataOffset = 4 (16B < 20B)
		badSmall := append([]byte(nil), raw...)
		badSmall[ip4MinHeaderLen+12] = 4 << 4
		var p1 packet.Parsed
		p1.Decode(badSmall)
		if clampTCPMSS(&p1) {
			t.Fatal("expected dataOffset < 5 to return false")
		}

		// dataOffset = 15 (60B > 24B TCP length)
		badLarge := append([]byte(nil), raw...)
		badLarge[ip4MinHeaderLen+12] = 15 << 4
		var p2 packet.Parsed
		p2.Decode(badLarge)
		if clampTCPMSS(&p2) {
			t.Fatal("expected dataOffset > IP payload length to return false")
		}
	})

	t.Run("UDP packet untouched", func(t *testing.T) {
		pkt := make([]byte, 28)
		pkt[0] = 0x45
		binary.BigEndian.PutUint16(pkt[2:4], 28)
		pkt[9] = byte(ipproto.UDP)
		var p packet.Parsed
		p.Decode(pkt)
		if clampTCPMSS(&p) {
			t.Fatal("UDP packet should not be modified")
		}
	})
}

func TestInstallTCPMSSClampOnTunChainsExistingHooks(t *testing.T) {
	bus := eventbus.New()
	defer bus.Close()
	tunWrap := tstun.Wrap(logger.Discard, tstun.NewFake(), new(usermetric.Registry), bus)
	defer tunWrap.Close()

	var outCalled, inCalled int
	var dropNext bool
	tunWrap.PreFilterPacketOutboundToWireGuardAppConnectorIntercept.Store(func(p *packet.Parsed, _ *tstun.Wrapper) filter.Response {
		outCalled++
		if dropNext {
			return filter.Drop
		}
		return filter.Accept
	})
	tunWrap.PostFilterPacketInboundFromWireGuardAppConnector.Store(func(p *packet.Parsed, _ *tstun.Wrapper) filter.Response {
		inCalled++
		if dropNext {
			return filter.Drop
		}
		return filter.Accept
	})

	installTCPMSSClampOnTun(tunWrap)

	src := [4]byte{100, 64, 0, 2}
	dst := [4]byte{100, 64, 0, 1}

	// Outbound Accept: prevOut runs and MSS is clamped.
	rawOut := buildIPv4TCPPacket(src, dst, 40000, 22, byte(packet.TCPSyn), nil, []byte{2, 4, 0x04, 0xd8}, nil)
	var pOut packet.Parsed
	pOut.Decode(rawOut)
	outHook := tunWrap.PreFilterPacketOutboundToWireGuardAppConnectorIntercept.Load()
	if res := outHook(&pOut, tunWrap); res != filter.Accept {
		t.Fatalf("outbound hook returned %v, want Accept", res)
	}
	if outCalled != 1 {
		t.Fatalf("prevOut called %d times, want 1", outCalled)
	}
	if mss, ok := readMSSOption(pOut.Transport()); !ok || mss != maxTCPMSSv4 {
		t.Fatalf("outbound MSS = (%d, %v), want (%d, true)", mss, ok, maxTCPMSSv4)
	}

	// Inbound Accept: prevIn runs and MSS is clamped.
	rawIn := buildIPv4TCPPacket(dst, src, 22, 40000, byte(packet.TCPSynAck), nil, []byte{2, 4, 0x05, 0xb4}, nil)
	var pIn packet.Parsed
	pIn.Decode(rawIn)
	inHook := tunWrap.PostFilterPacketInboundFromWireGuardAppConnector.Load()
	if res := inHook(&pIn, tunWrap); res != filter.Accept {
		t.Fatalf("inbound hook returned %v, want Accept", res)
	}
	if inCalled != 1 {
		t.Fatalf("prevIn called %d times, want 1", inCalled)
	}
	if mss, ok := readMSSOption(pIn.Transport()); !ok || mss != maxTCPMSSv4 {
		t.Fatalf("inbound MSS = (%d, %v), want (%d, true)", mss, ok, maxTCPMSSv4)
	}

	// Drop propagation: when previous hooks drop, packets are not clamped and Drop is returned.
	dropNext = true
	rawDropOut := buildIPv4TCPPacket(src, dst, 40001, 22, byte(packet.TCPSyn), nil, []byte{2, 4, 0x05, 0xb4}, nil)
	var pDropOut packet.Parsed
	pDropOut.Decode(rawDropOut)
	if res := outHook(&pDropOut, tunWrap); !res.IsDrop() {
		t.Fatalf("outbound hook returned %v, want Drop", res)
	}
	if mss, ok := readMSSOption(pDropOut.Transport()); !ok || mss != 1460 {
		t.Fatalf("dropped outbound packet MSS = (%d, %v), want untouched (1460, true)", mss, ok)
	}

	rawDropIn := buildIPv4TCPPacket(dst, src, 22, 40001, byte(packet.TCPSynAck), nil, []byte{2, 4, 0x05, 0xb4}, nil)
	var pDropIn packet.Parsed
	pDropIn.Decode(rawDropIn)
	if res := inHook(&pDropIn, tunWrap); !res.IsDrop() {
		t.Fatalf("inbound hook returned %v, want Drop", res)
	}
	if mss, ok := readMSSOption(pDropIn.Transport()); !ok || mss != 1460 {
		t.Fatalf("dropped inbound packet MSS = (%d, %v), want untouched (1460, true)", mss, ok)
	}
}

func TestManagedNodeStartInstallsTCPMSSClamp(t *testing.T) {
	for _, k := range ambientAuthEnvVars {
		t.Setenv(k, "")
	}

	h, code, msg := openNode(NodeConfig{
		AccountID:  "acct-mss-clamp-e2e",
		StateDir:   t.TempDir(),
		Hostname:   "test-mss-clamp",
		ControlURL: "http://127.0.0.1:1",
	})
	if code != CodeOK {
		t.Fatalf("openNode failed: code=%d msg=%s", code, msg)
	}
	defer closeNode(h)

	n := getNode(h)
	if n == nil {
		t.Fatal("expected managedNode")
	}
	if code := n.start(); code != CodeOK {
		t.Fatalf("start failed: code=%d", code)
	}

	tunWrap, ok := n.srv.Sys().Tun.GetOK()
	if !ok || tunWrap == nil {
		t.Fatal("expected tstun.Wrapper to be initialized after start")
	}
	outHook := tunWrap.PreFilterPacketOutboundToWireGuardAppConnectorIntercept.Load()
	inHook := tunWrap.PostFilterPacketInboundFromWireGuardAppConnector.Load()
	if outHook == nil || inHook == nil {
		t.Fatalf("expected both outbound and inbound MSS clamp hooks installed, got out=%v in=%v", outHook != nil, inHook != nil)
	}

	src4 := [4]byte{100, 64, 0, 2}
	dst4 := [4]byte{100, 64, 0, 1}
	syn4 := buildIPv4TCPPacket(src4, dst4, 41000, 22, byte(packet.TCPSyn), nil, []byte{2, 4, 0x04, 0xd8}, nil)
	var p4 packet.Parsed
	p4.Decode(syn4)
	if res := outHook(&p4, tunWrap); res != filter.Accept {
		t.Fatalf("outbound IPv4 hook returned %v, want Accept", res)
	}
	tr4 := p4.Transport()
	if mss, ok := readMSSOption(tr4); !ok || mss != maxTCPMSSv4 {
		t.Fatalf("outbound IPv4 MSS = (%d, %v), want (%d, true)", mss, ok, maxTCPMSSv4)
	}
	if got, want := binary.BigEndian.Uint16(tr4[16:18]), tcpChecksumV4(src4, dst4, tr4); got != want {
		t.Fatalf("outbound IPv4 checksum = 0x%04x, want 0x%04x", got, want)
	}

	src6 := netip.MustParseAddr("fd7a:115c:a1e0::1").As16()
	dst6 := netip.MustParseAddr("fd7a:115c:a1e0::2").As16()
	synAck6 := buildIPv6TCPPacket(src6, dst6, 22, 41000, byte(packet.TCPSynAck), []byte{2, 4, 0x04, 0xc4}, nil)
	var p6 packet.Parsed
	p6.Decode(synAck6)
	if res := inHook(&p6, tunWrap); res != filter.Accept {
		t.Fatalf("inbound IPv6 hook returned %v, want Accept", res)
	}
	tr6 := p6.Transport()
	if mss, ok := readMSSOption(tr6); !ok || mss != maxTCPMSSv6 {
		t.Fatalf("inbound IPv6 MSS = (%d, %v), want (%d, true)", mss, ok, maxTCPMSSv6)
	}
	if got, want := binary.BigEndian.Uint16(tr6[16:18]), tcpChecksumV6(src6, dst6, tr6); got != want {
		t.Fatalf("inbound IPv6 checksum = 0x%04x, want 0x%04x", got, want)
	}
}
