//! Canonical loopback and Tailscale peer checks, reverse-proxy trust list
//! (`[server] trusted_proxies`), and forwarded-scheme parsing.
//!
//! Why this exists:
//! - Dual-stack listeners (`::`) deliver local IPv4 peers as IPv4-mapped IPv6
//!   addresses (`::ffff:127.0.0.1`), for which `Ipv6Addr::is_loopback()` returns
//!   `false`. Always canonicalise before checking loopback, Tailscale or proxy
//!   CIDRs.
//! - Tailscale peers arrive from the tailnet address space (`100.64.0.0/10`
//!   or `fd7a:115c:a1e0::/48`), which is assumed to arrive through an
//!   encrypted tunnel, so those peers count as secure transport without TLS.
//!   That range is shared CGNAT space; a network of your own that uses it
//!   looks the same, so the docs say to use TLS there.
//! - Containerised or gateway reverse proxies (Docker bridge, 1Panel, NPM,
//!   Caddy, Traefik, cloudflared) connect from a non-loopback peer IP. Rather
//!   than trusting `X-Forwarded-Proto` from arbitrary peers or forcing users to
//!   disable transport checks globally with `allow_insecure`, operators may list
//!   their proxy IPs/CIDRs in `[server] trusted_proxies`.

use std::net::IpAddr;

use ntex::http::HeaderMap;

/// Whether [ip] is a loopback address, canonicalising IPv4-mapped IPv6
/// addresses (`::ffff:127.0.0.1`) so dual-stack listeners treat local IPv4
/// peers identically to `127.0.0.1`.
pub fn is_loopback_ip(ip: IpAddr) -> bool {
    ip.to_canonical().is_loopback()
}

/// Whether [ip] is in Tailscale's address space (`100.64.0.0/10` or
/// `fd7a:115c:a1e0::/48`), canonicalising IPv4-mapped IPv6 addresses
/// (`::ffff:100.64.0.10`) the same way as loopback checks.
pub fn is_tailnet_ip(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(v4) => {
            let octets = v4.octets();
            octets[0] == 100 && (octets[1] & 0xc0) == 64
        }
        IpAddr::V6(v6) => {
            let segments = v6.segments();
            segments[0] == 0xfd7a && segments[1] == 0x115c && segments[2] == 0xa1e0
        }
    }
}

/// One IP address or CIDR prefix in `[server] trusted_proxies`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum IpNet {
    V4 { network: u32, mask: u32 },
    V6 { network: u128, mask: u128 },
}

impl IpNet {
    fn parse(raw: &str) -> Result<Self, String> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err("empty entry".to_string());
        }

        let (addr_part, prefix_part) = match trimmed.split_once('/') {
            Some((addr, prefix)) => (addr.trim(), Some(prefix.trim())),
            None => (trimmed, None),
        };

        let bracketed = addr_part.starts_with('[') || addr_part.ends_with(']');
        let unbracketed = if bracketed {
            if !(addr_part.starts_with('[') && addr_part.ends_with(']') && addr_part.len() > 2) {
                return Err(format!("invalid bracketed IPv6 address {trimmed:?}"));
            }
            &addr_part[1..addr_part.len() - 1]
        } else {
            addr_part
        };

        let addr: IpAddr = unbracketed
            .parse()
            .map_err(|_| format!("invalid IP address {trimmed:?}"))?;
        if bracketed && !addr.is_ipv6() {
            return Err(format!("brackets are only valid around IPv6 addresses in {trimmed:?}"));
        }

        match prefix_part {
            None => Ok(match addr.to_canonical() {
                IpAddr::V4(v4) => Self::V4 { network: u32::from(v4), mask: !0u32 },
                IpAddr::V6(v6) => Self::V6 { network: u128::from(v6), mask: !0u128 },
            }),
            Some(prefix_str) => {
                if prefix_str.is_empty() || !prefix_str.bytes().all(|b| b.is_ascii_digit()) {
                    return Err(format!("invalid CIDR prefix in {trimmed:?}"));
                }
                let prefix: u8 = prefix_str
                    .parse()
                    .map_err(|_| format!("invalid CIDR prefix in {trimmed:?}"))?;
                if prefix == 0 {
                    return Err(format!(
                        "CIDR prefix in {trimmed:?} must be >= 1; refusing to trust all addresses as proxies"
                    ));
                }
                match addr {
                    IpAddr::V4(v4) => {
                        if prefix > 32 {
                            return Err(format!("IPv4 CIDR prefix must be <= 32 in {trimmed:?}"));
                        }
                        let mask = !0u32 << (32 - prefix);
                        Ok(Self::V4 { network: u32::from(v4) & mask, mask })
                    }
                    IpAddr::V6(v6) => {
                        if prefix > 128 {
                            return Err(format!("IPv6 CIDR prefix must be <= 128 in {trimmed:?}"));
                        }
                        if let Some(v4) = v6.to_ipv4_mapped() {
                            if prefix < 96 {
                                return Err(format!(
                                    "IPv4-mapped IPv6 CIDR {trimmed:?} requires prefix >= 97 (or use an IPv4 CIDR)"
                                ));
                            }
                            let v4_prefix = prefix - 96;
                            if v4_prefix == 0 {
                                return Err(format!(
                                    "CIDR {trimmed:?} matches all IPv4 addresses; refusing to trust all addresses as proxies"
                                ));
                            }
                            let mask = !0u32 << (32 - v4_prefix);
                            return Ok(Self::V4 { network: u32::from(v4) & mask, mask });
                        }
                        let mask = !0u128 << (128 - prefix);
                        Ok(Self::V6 { network: u128::from(v6) & mask, mask })
                    }
                }
            }
        }
    }

    fn contains(&self, canonical: IpAddr) -> bool {
        match (self, canonical) {
            (Self::V4 { network, mask }, IpAddr::V4(v4)) => (u32::from(v4) & *mask) == *network,
            (Self::V6 { network, mask }, IpAddr::V6(v6)) => (u128::from(v6) & *mask) == *network,
            _ => false,
        }
    }
}

/// Parsed list of reverse-proxy IPs / CIDRs from `[server] trusted_proxies`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TrustedProxies {
    nets: Vec<IpNet>,
}

impl TrustedProxies {
    pub fn parse(entries: &[String]) -> Result<Self, String> {
        let mut nets = Vec::with_capacity(entries.len());
        for entry in entries {
            nets.push(IpNet::parse(entry)?);
        }
        Ok(Self { nets })
    }

    /// Parses valid entries and logs a warning for any invalid ones (used only
    /// when constructing `AppState` directly in tests without `Config::validate`).
    pub fn parse_lossy(entries: &[String]) -> Self {
        let mut nets = Vec::with_capacity(entries.len());
        for entry in entries {
            match IpNet::parse(entry) {
                Ok(net) => nets.push(net),
                Err(e) => tracing::warn!("Ignoring invalid [server] trusted_proxies entry: {e}"),
            }
        }
        Self { nets }
    }

    pub fn is_empty(&self) -> bool {
        self.nets.is_empty()
    }

    pub fn contains(&self, ip: IpAddr) -> bool {
        if self.nets.is_empty() {
            return false;
        }
        let canonical = ip.to_canonical();
        self.nets.iter().any(|net| net.contains(canonical))
    }
}

/// The address of the client a request is from. [peer] is that, unless it is a
/// proxy ([proxies], or one on this machine), which has the same one for every
/// client: then what it says in `X-Forwarded-For` or RFC 7239 `Forwarded`.
///
/// Read from the right, past the hops that are proxies too: what a client sent
/// itself is to the left of what they added. What is no address ends it there.
/// If both `X-Forwarded-For` and `Forwarded` are present, both must resolve to
/// the same address — otherwise we fail closed to [peer], preventing a client
/// from spoofing whichever header the proxy does not overwrite.
pub fn client_ip(peer: Option<IpAddr>, headers: &HeaderMap, proxies: &TrustedProxies) -> Option<IpAddr> {
    let is_proxy = |ip: IpAddr| is_loopback_ip(ip) || proxies.contains(ip);
    let peer = peer?.to_canonical();
    if !is_proxy(peer) {
        return Some(peer);
    }
    let resolve = |hops: &[Option<IpAddr>]| {
        let mut client = peer;
        for hop in hops.iter().rev() {
            let Some(ip) = hop else { break };
            client = *ip;
            if !is_proxy(client) {
                break;
            }
        }
        client
    };
    match (x_forwarded_for_hops(headers), forwarded_for_hops(headers)) {
        (Some(xff), None) => Some(resolve(&xff)),
        (None, Some(fwd)) => Some(resolve(&fwd)),
        (Some(xff), Some(fwd)) => {
            let a = resolve(&xff);
            let b = resolve(&fwd);
            Some(if a == b { a } else { peer })
        }
        (None, None) => Some(peer),
    }
}

/// `None` if no `X-Forwarded-For` header is present; otherwise the list of
/// parsed hops (`None` for any empty/invalid/non-UTF-8 entry).
fn x_forwarded_for_hops(headers: &HeaderMap) -> Option<Vec<Option<IpAddr>>> {
    let mut present = false;
    let mut hops = Vec::new();
    for value in headers.get_all("x-forwarded-for") {
        present = true;
        match value.to_str() {
            Ok(list) => hops.extend(list.split(',').map(hop_ip)),
            Err(_) => hops.push(None),
        }
    }
    present.then_some(hops)
}

/// `None` if no `Forwarded` header declares a `for=` parameter (e.g. a proxy
/// that only sets `Forwarded: proto=https`); otherwise the list of parsed
/// `for=` hops (`None` for malformed quotes, duplicate `for=`, or non-IP values).
fn forwarded_for_hops(headers: &HeaderMap) -> Option<Vec<Option<IpAddr>>> {
    let mut saw_for_or_invalid = false;
    let mut hops = Vec::new();
    for value in headers.get_all("forwarded") {
        let Some(elements) = value.to_str().ok().and_then(|raw| split_unquoted(raw, ',')) else {
            saw_for_or_invalid = true;
            hops.push(None);
            continue;
        };
        for element in elements {
            match forwarded_element_for(element) {
                ForwardedFor::Absent => hops.push(None),
                ForwardedFor::Invalid => {
                    saw_for_or_invalid = true;
                    hops.push(None);
                }
                ForwardedFor::Ip(ip) => {
                    saw_for_or_invalid = true;
                    hops.push(Some(ip));
                }
            }
        }
    }
    saw_for_or_invalid.then_some(hops)
}

enum ForwardedFor {
    Absent,
    Invalid,
    Ip(IpAddr),
}

fn forwarded_element_for(element: &str) -> ForwardedFor {
    let Some(params) = split_unquoted(element.trim(), ';') else {
        return ForwardedFor::Invalid;
    };
    let mut found: Option<&str> = None;
    for param in params {
        let param = param.trim();
        if param.is_empty() {
            continue;
        }
        let Some((key, val)) = param.split_once('=') else {
            continue;
        };
        if key.trim().eq_ignore_ascii_case("for") {
            // Multiple `for` params in the same hop element are ambiguous: fail closed.
            if found.is_some() {
                return ForwardedFor::Invalid;
            }
            let val = val.trim();
            let parsed = if val.starts_with('"') {
                if val.len() < 2 || !val.ends_with('"') {
                    return ForwardedFor::Invalid;
                }
                let inner = &val[1..val.len() - 1];
                if inner.contains(['"', '\\']) {
                    return ForwardedFor::Invalid;
                }
                inner
            } else {
                if val.is_empty() || val.contains(['"', '\\']) || val.chars().any(char::is_whitespace) {
                    return ForwardedFor::Invalid;
                }
                val
            };
            found = Some(parsed);
        }
    }
    match found {
        None => ForwardedFor::Absent,
        Some(raw) => match hop_ip(raw) {
            Some(ip) => ForwardedFor::Ip(ip),
            None => ForwardedFor::Invalid,
        },
    }
}

/// `192.0.2.1`, `2001:db8::1`, `[2001:db8::1]`, each with a port or without.
fn hop_ip(raw: &str) -> Option<IpAddr> {
    let raw = raw.trim();
    let bare = raw.strip_prefix('[').and_then(|r| r.strip_suffix(']')).unwrap_or(raw);
    let ip = bare.parse::<IpAddr>().ok().or_else(|| raw.parse::<std::net::SocketAddr>().ok().map(|a| a.ip()))?;
    Some(ip.to_canonical())
}

/// Whether a trusted proxy indicated that the client-facing hop used HTTPS.
///
/// Spoofing defences:
/// - Both `X-Forwarded-Proto` and RFC 7239 `Forwarded` are inspected. If both
///   are present, **both** must agree on `https` so neither a proxy that only
///   sets `X-Forwarded-Proto` nor one that only sets `Forwarded` can be
///   bypassed by a spoofed peer header.
/// - Only the truly rightmost comma-separated hop of the last header is
///   trusted (trailing empty segments fail closed instead of falling back to
///   an earlier client-supplied hop).
/// - Unclosed quotes, dangling escapes, duplicate `proto` parameters, and
///   non-UTF-8 header values all fail closed (`false`).
pub fn forwarded_https(headers: &HeaderMap) -> bool {
    let xfp = parse_x_forwarded_proto(headers);
    let fwd = parse_forwarded_proto(headers);
    matches!(
        (xfp, fwd),
        (Some(true), None) | (None, Some(true)) | (Some(true), Some(true))
    )
}

/// `None` if absent; `Some(true)` if valid and rightmost hop is `https`;
/// `Some(false)` if malformed, non-UTF-8, trailing-empty, or non-https.
fn parse_x_forwarded_proto(headers: &HeaderMap) -> Option<bool> {
    let mut last: Option<&str> = None;
    for value in headers.get_all("x-forwarded-proto") {
        let Ok(s) = value.to_str() else {
            return Some(false);
        };
        last = Some(s);
    }
    let raw = last?;
    let rightmost = raw.rsplit(',').next().map(str::trim).unwrap_or("");
    Some(rightmost.eq_ignore_ascii_case("https"))
}

/// `None` if absent; `Some(true)` if valid and rightmost hop has `proto=https`;
/// `Some(false)` if malformed, unclosed quote, non-UTF-8, or non-https.
fn parse_forwarded_proto(headers: &HeaderMap) -> Option<bool> {
    let mut last: Option<&str> = None;
    for value in headers.get_all("forwarded") {
        let Ok(s) = value.to_str() else {
            return Some(false);
        };
        last = Some(s);
    }
    let raw = last?;
    Some(forwarded_element_is_https(raw))
}

fn forwarded_element_is_https(raw: &str) -> bool {
    let Some(elements) = split_unquoted(raw, ',') else {
        return false;
    };
    let Some(last) = elements.last().map(|s| s.trim()) else {
        return false;
    };
    if last.is_empty() {
        return false;
    }
    let Some(params) = split_unquoted(last, ';') else {
        return false;
    };

    let mut proto_value: Option<&str> = None;
    for param in params {
        let param = param.trim();
        if param.is_empty() {
            continue;
        }
        let Some((key, val)) = param.split_once('=') else {
            continue;
        };
        if key.trim().eq_ignore_ascii_case("proto") {
            // Multiple `proto` params in the same hop element are ambiguous: fail closed.
            if proto_value.is_some() {
                return false;
            }
            let val = val.trim();
            let parsed = if val.starts_with('"') {
                if val.len() < 2 || !val.ends_with('"') {
                    return false;
                }
                let inner = &val[1..val.len() - 1];
                if inner.contains(['"', '\\']) {
                    return false;
                }
                inner
            } else {
                if val.is_empty() || val.contains(['"', '\\']) || val.chars().any(char::is_whitespace) {
                    return false;
                }
                val
            };
            proto_value = Some(parsed);
        }
    }
    proto_value.is_some_and(|v| v.eq_ignore_ascii_case("https"))
}

/// Splits [input] on unquoted occurrences of [delim]. Returns `None` if a
/// quoted string or backslash escape is left unclosed at end of input.
fn split_unquoted(input: &str, delim: char) -> Option<Vec<&str>> {
    let mut parts = Vec::new();
    let mut start = 0;
    let mut in_quotes = false;
    let mut escaped = false;
    for (idx, ch) in input.char_indices() {
        if in_quotes {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_quotes = false;
            }
        } else if ch == '"' {
            in_quotes = true;
        } else if ch == delim {
            parts.push(&input[start..idx]);
            start = idx + ch.len_utf8();
        }
    }
    if in_quotes || escaped {
        return None;
    }
    parts.push(&input[start..]);
    Some(parts)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ntex::http::header::{HeaderName, HeaderValue};

    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap()
    }

    #[test]
    fn canonical_loopback_recognises_ipv4_ipv6_and_ipv4_mapped() {
        assert!(is_loopback_ip(ip("127.0.0.1")));
        assert!(is_loopback_ip(ip("127.0.1.5")));
        assert!(is_loopback_ip(ip("::1")));
        assert!(is_loopback_ip(ip("::ffff:127.0.0.1")));
        assert!(is_loopback_ip(ip("::ffff:127.255.255.254")));
        assert!(!is_loopback_ip(ip("192.168.1.10")));
        assert!(!is_loopback_ip(ip("::ffff:192.168.1.10")));
        assert!(!is_loopback_ip(ip("2001:db8::1")));
    }

    #[test]
    fn the_client_is_read_from_the_right_past_the_proxies() {
        let proxies = TrustedProxies::parse(&["172.17.0.0/16".to_string()]).unwrap();
        let client = |peer: &str, headers: &[(&'static str, &str)]| {
            let mut map = HeaderMap::new();
            for (name, value) in headers {
                map.append(HeaderName::from_static(name), HeaderValue::from_str(value).unwrap());
            }
            client_ip(Some(ip(peer)), &map, &proxies).unwrap().to_string()
        };
        // Not a proxy: its headers say nothing.
        assert_eq!(client("203.0.113.9", &[("x-forwarded-for", "198.51.100.1")]), "203.0.113.9");
        assert_eq!(client("::ffff:127.0.0.1", &[]), "127.0.0.1");
        // What the client made up is to the left.
        assert_eq!(client("127.0.0.1", &[("x-forwarded-for", "10.9.9.9, 198.51.100.1")]), "198.51.100.1");
        assert_eq!(client("127.0.0.1", &[("x-forwarded-for", "198.51.100.1:4711, 172.17.0.3")]), "198.51.100.1");
        assert_eq!(client("172.17.0.1", &[("x-forwarded-for", "10.9.9.9"), ("x-forwarded-for", "2001:db8::7")]), "2001:db8::7");
        assert_eq!(client("172.17.0.1", &[("x-forwarded-for", "198.51.100.1, unknown")]), "172.17.0.1");
        assert_eq!(client("127.0.0.1", &[("forwarded", "for=10.9.9.9, for=\"[2001:db8::7]:80\";proto=https")]), "2001:db8::7");
        // Empty X-Forwarded-For fails closed to peer instead of falling back.
        assert_eq!(client("127.0.0.1", &[("x-forwarded-for", ""), ("forwarded", "for=198.51.100.1")]), "127.0.0.1");
        // Cross-header disagreement fails closed to peer; agreement succeeds.
        assert_eq!(
            client("127.0.0.1", &[("x-forwarded-for", "198.51.100.1"), ("forwarded", "for=203.0.113.5")]),
            "127.0.0.1"
        );
        assert_eq!(
            client("127.0.0.1", &[("x-forwarded-for", "198.51.100.1"), ("forwarded", "for=198.51.100.1")]),
            "198.51.100.1"
        );
        // Duplicate `for=` in the same hop or malformed quotes fail closed.
        assert_eq!(client("127.0.0.1", &[("forwarded", "for=198.51.100.1;for=203.0.113.5")]), "127.0.0.1");
        assert_eq!(client("127.0.0.1", &[("forwarded", "for=\"198.51.100.1")]), "127.0.0.1");
        // A `Forwarded` header carrying only `proto=` does not conflict with `X-Forwarded-For`.
        assert_eq!(
            client("127.0.0.1", &[("x-forwarded-for", "198.51.100.1"), ("forwarded", "proto=https")]),
            "198.51.100.1"
        );
    }

    #[test]
    fn canonical_tailnet_recognises_ipv4_ipv6_and_ipv4_mapped() {
        assert!(is_tailnet_ip(ip("100.64.0.0")));
        assert!(is_tailnet_ip(ip("100.100.1.5")));
        assert!(is_tailnet_ip(ip("100.127.255.255")));
        assert!(is_tailnet_ip(ip("::ffff:100.64.0.10")));
        assert!(is_tailnet_ip(ip("fd7a:115c:a1e0::1")));
        assert!(is_tailnet_ip(ip("fd7a:115c:a1e0:ffff:ffff:ffff:ffff:ffff")));
        assert!(!is_tailnet_ip(ip("100.63.255.255")));
        assert!(!is_tailnet_ip(ip("100.128.0.0")));
        assert!(!is_tailnet_ip(ip("101.64.0.1")));
        assert!(!is_tailnet_ip(ip("::ffff:100.128.0.1")));
        assert!(!is_tailnet_ip(ip("fd7a:115c:a1e1::1")));
        assert!(!is_tailnet_ip(ip("fd00::1")));
        assert!(!is_tailnet_ip(ip("192.168.1.10")));
    }

    #[test]
    fn trusted_proxies_matches_single_ips_cidrs_and_ipv4_mapped() {
        let proxies = TrustedProxies::parse(&[
            "172.17.0.0/16".to_string(),
            "10.0.0.2".to_string(),
            "fd00:1::/64".to_string(),
            "[::ffff:192.168.50.10]".to_string(),
            "::ffff:10.99.0.0/112".to_string(),
        ])
        .unwrap();

        assert!(proxies.contains(ip("172.17.0.1")));
        assert!(proxies.contains(ip("::ffff:172.17.0.1")));
        assert!(!proxies.contains(ip("172.18.0.1")));
        assert!(proxies.contains(ip("10.0.0.2")));
        assert!(!proxies.contains(ip("10.0.0.3")));
        assert!(proxies.contains(ip("fd00:1::42")));
        assert!(!proxies.contains(ip("fd00:2::42")));
        assert!(proxies.contains(ip("192.168.50.10")));
        assert!(proxies.contains(ip("10.99.1.5")));
        assert!(!proxies.contains(ip("10.100.1.5")));
    }

    #[test]
    fn trusted_proxies_rejects_invalid_and_wildcard_entries() {
        for bad in [
            "",
            "not-an-ip",
            "172.17.0.0/33",
            "fd00::/129",
            "0.0.0.0/0",
            "::/0",
            "::ffff:0.0.0.0/96",
            "::ffff:172.17.0.0/16",
            "[127.0.0.1]",
            "[172.17.0.0]/16",
            "172.17.0.0/+16",
            "10.0.0.1/abc",
        ] {
            assert!(
                TrustedProxies::parse(&[bad.to_string()]).is_err(),
                "expected {bad:?} to be rejected"
            );
        }
    }

    #[test]
    fn forwarded_https_checks_rightmost_hop_and_blocks_spoofing() {
        let mut h = HeaderMap::new();
        assert!(!forwarded_https(&h));

        h.insert(
            HeaderName::from_static("x-forwarded-proto"),
            HeaderValue::from_static("https"),
        );
        assert!(forwarded_https(&h));

        // Client spoofed `https`, proxy appended `http` -> rightmost is `http`.
        h.insert(
            HeaderName::from_static("x-forwarded-proto"),
            HeaderValue::from_static("https, http"),
        );
        assert!(!forwarded_https(&h));

        // Trailing empty comma segment fails closed instead of falling back.
        h.insert(
            HeaderName::from_static("x-forwarded-proto"),
            HeaderValue::from_static("https, "),
        );
        assert!(!forwarded_https(&h));

        // Proxy appended a second header with `http` -> last header wins.
        h.clear();
        h.append(
            HeaderName::from_static("x-forwarded-proto"),
            HeaderValue::from_static("https"),
        );
        h.append(
            HeaderName::from_static("x-forwarded-proto"),
            HeaderValue::from_static("http"),
        );
        assert!(!forwarded_https(&h));

        // Cross-header spoof (direction 1): client sends Forwarded: https, proxy sets X-Forwarded-Proto: http.
        h.clear();
        h.insert(
            HeaderName::from_static("forwarded"),
            HeaderValue::from_static("for=1.2.3.4;proto=https"),
        );
        h.insert(
            HeaderName::from_static("x-forwarded-proto"),
            HeaderValue::from_static("http"),
        );
        assert!(!forwarded_https(&h));

        // Cross-header spoof (direction 2): client sends X-Forwarded-Proto: https, proxy sets Forwarded: http.
        h.clear();
        h.insert(
            HeaderName::from_static("x-forwarded-proto"),
            HeaderValue::from_static("https"),
        );
        h.insert(
            HeaderName::from_static("forwarded"),
            HeaderValue::from_static("for=1.2.3.4;proto=http"),
        );
        assert!(!forwarded_https(&h));

        // Both present and both agree on https -> accepted.
        h.insert(
            HeaderName::from_static("forwarded"),
            HeaderValue::from_static("for=1.2.3.4;proto=https"),
        );
        assert!(forwarded_https(&h));

        // Pure RFC 7239 Forwarded header without X-Forwarded-Proto.
        h.clear();
        h.insert(
            HeaderName::from_static("forwarded"),
            HeaderValue::from_static("for=1.2.3.4;proto=http, for=5.6.7.8;proto=\"HTTPS\";host=\"a,b\""),
        );
        assert!(forwarded_https(&h));

        // Unclosed quote injection before proxy's appended `, for=...;proto=http` -> fail closed.
        h.insert(
            HeaderName::from_static("forwarded"),
            HeaderValue::from_static("proto=https;x=\", for=1.2.3.4;proto=http"),
        );
        assert!(!forwarded_https(&h));

        // Trailing empty element in Forwarded -> fail closed.
        h.insert(
            HeaderName::from_static("forwarded"),
            HeaderValue::from_static("for=1.2.3.4;proto=https, "),
        );
        assert!(!forwarded_https(&h));

        // Rightmost element is http -> rejected.
        h.insert(
            HeaderName::from_static("forwarded"),
            HeaderValue::from_static("for=1.2.3.4;proto=https, for=5.6.7.8;proto=http"),
        );
        assert!(!forwarded_https(&h));

        // Duplicate proto in same hop -> fail closed.
        h.insert(
            HeaderName::from_static("forwarded"),
            HeaderValue::from_static("for=1.2.3.4;proto=http;proto=https"),
        );
        assert!(!forwarded_https(&h));
    }
}
