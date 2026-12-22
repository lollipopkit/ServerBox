//! Outbound HTTP SSRF boundary and `manifest.httpAllow` policy shared by
//! Flutter App (`sbm_ffi`) and ServerBox Monitor (`monitor`).
//!
//! Default policy for plugins holding `network` without an explicit `httpAllow`:
//! - Only `http://` and `https://` URLs with a non-empty host and no `userinfo`.
//! - Publicly routable IPs only: blocks loopback (`127.0.0.0/8`, `::1`, `localhost`),
//!   private/RFC1918/ULA/CGNAT/reserved ranges, and cloud metadata/link-local
//!   (`169.254.0.0/16`, `fe80::/10`, `0.0.0.0/8`, `::`, multicast/broadcast).
//! - DNS resolution checks every returned address (including IPv4-mapped IPv6
//!   `::ffff:x.x.x.x`) so DNS rebinding or multi-A responses cannot slip past.
//!
//! When `httpAllow` is declared, each target must match at least one allowlisted
//! entry (`"public"`, `"loopback"`, `"private"`, exact host/IP, or `*.domain.tld`,
//! optionally with `:port`). Always-blocked ranges (unspecified, link-local /
//! IMDS `169.254.0.0/16`, `fe80::/10`, multicast, broadcast) can never be
//! allowlisted.

use std::collections::BTreeSet;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use url::{Host, Url};

pub const MAX_HTTP_ALLOW_ENTRIES: usize = 32;
const MAX_HTTP_ALLOW_ENTRY_BYTES: usize = 253;

const ALLOWED_METHODS: &[&str] = &["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"];

const FORBIDDEN_REQUEST_HEADERS: &[&str] = &[
    "host",
    "proxy-authorization",
    "proxy-connection",
    "connection",
    "keep-alive",
    "transfer-encoding",
    "te",
    "trailer",
    "upgrade",
    "content-length",
    "expect",
];

#[derive(Debug, Clone, PartialEq, Eq)]
enum AllowRule {
    Public,
    Loopback,
    Private,
    Host { host: String, port: Option<u16> },
    WildcardDomain { suffix: String, port: Option<u16> },
    Ip { ip: IpAddr, port: Option<u16> },
}

/// Validates an HTTP request method against the allowlisted set.
pub fn validate_http_method(method: &str) -> Result<&'static str, String> {
    let upper = method.trim().to_ascii_uppercase();
    ALLOWED_METHODS
        .iter()
        .copied()
        .find(|m| *m == upper)
        .ok_or_else(|| format!("unsupported HTTP method `{method}`"))
}

/// Returns true when a request header name is reserved or unsafe for plugins
/// to spoof (e.g. `Host`, `Proxy-Authorization`, hop-by-hop framing headers).
pub fn is_forbidden_request_header(name: &str) -> bool {
    FORBIDDEN_REQUEST_HEADERS.contains(&name.trim().to_ascii_lowercase().as_str())
}

/// Validates request headers for CR/LF/NUL/control injection and forbidden header names.
pub fn validate_request_headers(headers: &[(String, String)]) -> Result<(), String> {
    for (k, v) in headers {
        if k.is_empty()
            || !k
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b))
        {
            return Err("invalid HTTP header name".into());
        }
        if is_forbidden_request_header(k) {
            return Err(format!("header `{k}` is forbidden for plugin HTTP requests"));
        }
        if v.bytes().any(|b| (b < 0x20 && b != b'\t') || b == 0x7f) {
            return Err(format!("header `{k}` contains invalid control characters"));
        }
    }
    Ok(())
}

/// Unwraps IPv6 representations that embed an IPv4 address (`::ffff:a.b.c.d`,
/// NAT64 well-known `64:ff9b::/96`, SIIT `::ffff:0:0/96`, and deprecated
/// IPv4-compatible `0000::/96` except `::` and `::1`) into their IPv4 address.
fn canonical_ip(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return IpAddr::V4(v4);
            }
            let segs = v6.segments();
            // NAT64 well-known prefix 64:ff9b::/96 (RFC 6052)
            if segs[0] == 0x0064
                && segs[1] == 0xff9b
                && segs[2] == 0
                && segs[3] == 0
                && segs[4] == 0
                && segs[5] == 0
            {
                return IpAddr::V4(Ipv4Addr::from(
                    ((u32::from(segs[6])) << 16) | u32::from(segs[7]),
                ));
            }
            // SIIT IPv4-translated ::ffff:0:0/96 (RFC 2765)
            if segs[0] == 0
                && segs[1] == 0
                && segs[2] == 0
                && segs[3] == 0
                && segs[4] == 0xffff
                && segs[5] == 0
            {
                return IpAddr::V4(Ipv4Addr::from(
                    ((u32::from(segs[6])) << 16) | u32::from(segs[7]),
                ));
            }
            // Deprecated IPv4-compatible 0000::/96 (except :: and ::1)
            if !v6.is_unspecified()
                && !v6.is_loopback()
                && segs[0] == 0
                && segs[1] == 0
                && segs[2] == 0
                && segs[3] == 0
                && segs[4] == 0
                && segs[5] == 0
            {
                return IpAddr::V4(Ipv4Addr::from(
                    ((u32::from(segs[6])) << 16) | u32::from(segs[7]),
                ));
            }
            IpAddr::V6(v6)
        }
        v4 => v4,
    }
}

/// Addresses that are unconditionally blocked for plugin HTTP egress regardless
/// of `httpAllow` (cloud IMDS/link-local, unspecified, multicast, broadcast,
/// IPv6 transition/tunnel prefixes, and documentation/reserved ranges).
pub fn is_always_blocked_ip(ip: IpAddr) -> bool {
    match canonical_ip(ip) {
        IpAddr::V4(v4) => {
            let [a, b, c, d] = v4.octets();
            v4.is_unspecified()
                || a == 0 // 0.0.0.0/8 ("this network")
                || (a == 169 && b == 254) // 169.254.0.0/16 link-local & cloud IMDS
                || (a == 100 && b == 100 && c == 100 && d == 200) // Alibaba Cloud IMDS
                || (a == 192 && b == 0 && c == 0) // 192.0.0.0/24 IETF protocol assignments
                || (a == 192 && b == 0 && c == 2) // 192.0.2.0/24 TEST-NET-1
                || (a == 192 && b == 88 && c == 99) // 192.88.99.0/24 6to4 relay anycast
                || (a == 198 && (18..=19).contains(&b)) // 198.18.0.0/15 benchmarking
                || (a == 198 && b == 51 && c == 100) // 198.51.100.0/24 TEST-NET-2
                || (a == 203 && b == 0 && c == 113) // 203.0.113.0/24 TEST-NET-3
                || a >= 240 // 240.0.0.0/4 reserved & broadcast
                || v4.is_multicast()
                || v4.is_broadcast()
        }
        IpAddr::V6(v6) => {
            let segs = v6.segments();
            let is_aws_imds_v6 = segs == [0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254];
            v6.is_unspecified()
                || v6.is_multicast()
                || is_aws_imds_v6
                || (segs[0] & 0xffc0) == 0xfe80 // fe80::/10 link-local
                || (segs[0] & 0xffc0) == 0xfec0 // fec0::/10 deprecated site-local
                || (segs[0] == 0x0064 && segs[1] == 0xff9b && segs[2] == 0x0001) // 64:ff9b:1::/48 NAT64 local-use
                || segs[0] == 0x2002 // 2002::/16 6to4
                || (segs[0] == 0x2001 && segs[1] == 0x0000) // 2001::/32 Teredo
                || (segs[0] == 0x2001 && segs[1] == 0x0db8) // 2001:db8::/32 documentation
                || (segs[0] == 0x0100 && segs[1] == 0 && segs[2] == 0 && segs[3] == 0) // 100::/64 discard
        }
    }
}

/// Loopback addresses (`127.0.0.0/8`, `::1`, or IPv4-mapped `::ffff:127.x.x.x`).
pub fn is_loopback_ip(ip: IpAddr) -> bool {
    match canonical_ip(ip) {
        IpAddr::V4(v4) => v4.is_loopback(),
        IpAddr::V6(v6) => v6.is_loopback(),
    }
}

/// Private / internal network ranges eligible for `httpAllow: ["private"]`
/// (RFC 1918, CGNAT/Tailscale `100.64.0.0/10` excluding Alibaba IMDS, and IPv6
/// ULA `fc00::/7` excluding AWS IMDS). Always-blocked ranges must be checked
/// first via [`is_always_blocked_ip`].
pub fn is_private_or_special_ip(ip: IpAddr) -> bool {
    match canonical_ip(ip) {
        IpAddr::V4(v4) => is_private_v4(v4),
        IpAddr::V6(v6) => is_private_v6(v6),
    }
}

fn is_private_v4(v4: Ipv4Addr) -> bool {
    let [a, b, _, _] = v4.octets();
    v4.is_private() // 10/8, 172.16/12, 192.168/16
        || (a == 100 && (64..=127).contains(&b)) // 100.64.0.0/10 CGNAT / Tailscale
}

fn is_private_v6(v6: Ipv6Addr) -> bool {
    (v6.segments()[0] & 0xfe00) == 0xfc00 // fc00::/7 ULA
}

fn is_localhost_name(host: &str) -> bool {
    let h = host.trim_end_matches('.').to_ascii_lowercase();
    h == "localhost" || h.ends_with(".localhost")
}

fn parse_allow_rule(raw: &str) -> Result<AllowRule, String> {
    if raw.is_empty() || raw.len() > MAX_HTTP_ALLOW_ENTRY_BYTES {
        return Err("invalid httpAllow entry length".into());
    }
    if raw.bytes().any(|b| b <= 0x20 || b == 0x7f) {
        return Err("httpAllow entry contains whitespace or control character".into());
    }
    if raw.contains('/') || raw.contains('\\') || raw.contains('?') || raw.contains('#') || raw.contains('@') {
        return Err(format!("httpAllow entry `{raw}` must be a host, IP, or keyword without path/userinfo"));
    }

    let lower = raw.to_ascii_lowercase();
    match lower.as_str() {
        "public" => return Ok(AllowRule::Public),
        "loopback" => return Ok(AllowRule::Loopback),
        "private" => return Ok(AllowRule::Private),
        _ => {}
    }

    // Split optional `[ipv6]:port` or `host:port`.
    let (host_part, port) = if let Some(rest) = lower.strip_prefix('[') {
        let Some((ip_str, tail)) = rest.split_once(']') else {
            return Err(format!("invalid IPv6 httpAllow entry `{raw}`"));
        };
        let port = if tail.is_empty() {
            None
        } else if let Some(p) = tail.strip_prefix(':') {
            let parsed = p
                .parse::<u16>()
                .ok()
                .filter(|&n| n > 0)
                .ok_or_else(|| format!("invalid port in httpAllow entry `{raw}`"))?;
            Some(parsed)
        } else {
            return Err(format!("invalid IPv6 httpAllow entry `{raw}`"));
        };
        let ip: Ipv6Addr = ip_str
            .parse()
            .map_err(|_| format!("invalid IPv6 address in httpAllow entry `{raw}`"))?;
        let ip = IpAddr::V6(ip);
        if is_always_blocked_ip(ip) {
            return Err(format!("httpAllow entry `{raw}` targets a forbidden address"));
        }
        return Ok(AllowRule::Ip { ip: canonical_ip(ip), port });
    } else if let Ok(ip) = lower.parse::<IpAddr>() {
        if is_always_blocked_ip(ip) {
            return Err(format!("httpAllow entry `{raw}` targets a forbidden address"));
        }
        return Ok(AllowRule::Ip { ip: canonical_ip(ip), port: None });
    } else if let Some((h, p)) = lower.rsplit_once(':') {
        if h.contains(':') {
            return Err(format!("IPv6 httpAllow entry with port must use brackets: `{raw}`"));
        }
        let parsed = p
            .parse::<u16>()
            .ok()
            .filter(|&n| n > 0)
            .ok_or_else(|| format!("invalid port in httpAllow entry `{raw}`"))?;
        (h, Some(parsed))
    } else {
        (lower.as_str(), None)
    };

    if let Ok(ip) = host_part.parse::<IpAddr>() {
        if is_always_blocked_ip(ip) {
            return Err(format!("httpAllow entry `{raw}` targets a forbidden address"));
        }
        return Ok(AllowRule::Ip { ip: canonical_ip(ip), port });
    }

    if let Some(suffix) = host_part.strip_prefix("*.") {
        // Require at least two labels after `*.` (e.g. `*.example.com`) so a
        // wildcard cannot match an entire TLD or `*`.
        if !is_valid_domain(suffix) || !suffix.contains('.') || suffix.starts_with("169.254.") {
            return Err(format!("invalid wildcard domain in httpAllow entry `{raw}`"));
        }
        return Ok(AllowRule::WildcardDomain { suffix: suffix.to_string(), port });
    }

    if host_part.contains('*') || !is_valid_domain(host_part) {
        return Err(format!("invalid host in httpAllow entry `{raw}`"));
    }
    Ok(AllowRule::Host { host: host_part.to_string(), port })
}

fn is_valid_domain(host: &str) -> bool {
    if host.is_empty() || host.len() > 253 || host.starts_with('.') || host.ends_with('.') {
        return false;
    }
    host.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    })
}

/// Validates a single `manifest.httpAllow` entry.
pub fn validate_http_allow_entry(entry: &str) -> Result<(), String> {
    parse_allow_rule(entry).map(|_| ())
}

/// Validates the optional `httpAllow` list declared in `manifest.json`.
pub fn validate_http_allow(allow: &[String]) -> Result<(), String> {
    if allow.len() > MAX_HTTP_ALLOW_ENTRIES {
        return Err("too many httpAllow entries".into());
    }
    let mut seen = BTreeSet::new();
    for entry in allow {
        validate_http_allow_entry(entry)?;
        let norm = entry.to_ascii_lowercase();
        if !seen.insert(norm) {
            return Err(format!("duplicate httpAllow entry `{entry}`"));
        }
    }
    Ok(())
}

/// Failure returned by [`HttpPolicy::check_request`] / [`HttpPolicy::check_url`],
/// distinguishing malformed input (`InvalidArgument`) from SSRF or `httpAllow`
/// policy rejections (`PermissionDenied`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HttpPolicyError {
    InvalidArgument(String),
    PermissionDenied(String),
}

impl std::fmt::Display for HttpPolicyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidArgument(msg) | Self::PermissionDenied(msg) => f.write_str(msg),
        }
    }
}

impl std::error::Error for HttpPolicyError {}

impl From<HttpPolicyError> for crate::runtime::AppError {
    fn from(err: HttpPolicyError) -> Self {
        match err {
            HttpPolicyError::InvalidArgument(msg) => Self::InvalidArgument(msg),
            HttpPolicyError::PermissionDenied(msg) => Self::PermissionDenied(msg),
        }
    }
}

/// Outbound HTTP policy enforced on every plugin request and redirect hop.
#[derive(Debug, Clone)]
pub struct HttpPolicy {
    rules: Vec<AllowRule>,
    has_allowlist: bool,
    allow_loopback_implicit: bool,
}

impl HttpPolicy {
    /// Builds a policy from manifest `httpAllow` entries. Invalid entries are
    /// ignored (fail-closed: a non-empty `allow` with no valid rules denies
    /// all targets rather than falling back to unrestricted public access).
    pub fn new(allow: &[String], allow_loopback_implicit: bool) -> Self {
        let rules = allow
            .iter()
            .filter_map(|e| parse_allow_rule(e).ok())
            .collect();
        Self {
            rules,
            has_allowlist: !allow.is_empty(),
            allow_loopback_implicit,
        }
    }

    /// Validates HTTP method, headers, and URL syntax + pre-DNS SSRF/allowlist rules.
    pub fn check_request(
        &self,
        method: &str,
        raw_url: &str,
        headers: &[(String, String)],
    ) -> Result<Url, HttpPolicyError> {
        validate_http_method(method).map_err(HttpPolicyError::InvalidArgument)?;
        validate_request_headers(headers).map_err(HttpPolicyError::InvalidArgument)?;
        self.check_url(raw_url)
    }

    /// Validates URL syntax, scheme, absence of `userinfo`, and pre-DNS host rules.
    pub fn check_url(&self, raw_url: &str) -> Result<Url, HttpPolicyError> {
        let url = Url::parse(raw_url)
            .map_err(|_| HttpPolicyError::InvalidArgument("invalid HTTP(S) URL".to_string()))?;
        if !matches!(url.scheme(), "http" | "https") {
            return Err(HttpPolicyError::InvalidArgument(
                "only http and https URLs are allowed".into(),
            ));
        }
        if !url.username().is_empty() || url.password().is_some() {
            return Err(HttpPolicyError::InvalidArgument(
                "URLs with embedded credentials are forbidden".into(),
            ));
        }
        let Some(host) = url.host() else {
            return Err(HttpPolicyError::InvalidArgument("URL is missing a host".into()));
        };
        let Some(port) = url.port_or_known_default().filter(|&p| p > 0) else {
            return Err(HttpPolicyError::InvalidArgument("URL is missing a valid port".into()));
        };
        match host {
            Host::Ipv4(v4) => {
                let ip = IpAddr::V4(v4);
                self.check_resolved_ip(&v4.to_string(), port, ip)
                    .map_err(HttpPolicyError::PermissionDenied)?;
            }
            Host::Ipv6(v6) => {
                let ip = IpAddr::V6(v6);
                self.check_resolved_ip(&v6.to_string(), port, ip)
                    .map_err(HttpPolicyError::PermissionDenied)?;
            }
            Host::Domain(domain) => {
                let norm = domain.trim_end_matches('.').to_ascii_lowercase();
                if norm.is_empty() {
                    return Err(HttpPolicyError::InvalidArgument("URL is missing a host".into()));
                }
                if is_localhost_name(&norm) && !self.allows_loopback_target(&norm, port) {
                    return Err(HttpPolicyError::PermissionDenied(format!(
                        "loopback host `{norm}` is blocked by SSRF policy"
                    )));
                }
                if self.has_allowlist && !self.domain_could_match_rules(&norm, port) {
                    return Err(HttpPolicyError::PermissionDenied(format!(
                        "host `{norm}` is not in manifest httpAllow"
                    )));
                }
            }
        }
        Ok(url)
    }

    fn allows_loopback_target(&self, host: &str, port: u16) -> bool {
        if self.allow_loopback_implicit {
            return true;
        }
        self.rules.iter().any(|r| match r {
            AllowRule::Loopback => true,
            AllowRule::Host { host: h, port: p } => h == host && p.is_none_or(|rp| rp == port),
            AllowRule::Ip { ip, port: p } => {
                is_loopback_ip(*ip)
                    && p.is_none_or(|rp| rp == port)
                    && (is_localhost_name(host)
                        || host.parse::<IpAddr>().ok().map(canonical_ip) == Some(*ip))
            }
            _ => false,
        })
    }

    fn domain_could_match_rules(&self, norm_domain: &str, port: u16) -> bool {
        self.rules.iter().any(|r| match r {
            AllowRule::Public | AllowRule::Private | AllowRule::Loopback => true,
            AllowRule::Host { host, port: p } => host == norm_domain && p.is_none_or(|rp| rp == port),
            AllowRule::WildcardDomain { suffix, port: p } => {
                norm_domain.len() > suffix.len() + 1
                    && norm_domain.ends_with(suffix)
                    && norm_domain.as_bytes()[norm_domain.len() - suffix.len() - 1] == b'.'
                    && p.is_none_or(|rp| rp == port)
            }
            AllowRule::Ip { port: p, .. } => p.is_none_or(|rp| rp == port),
        })
    }

    fn ip_explicitly_matches(&self, port: u16, ip: IpAddr) -> bool {
        let canon = canonical_ip(ip);
        self.rules.iter().any(|r| match r {
            AllowRule::Ip { ip: rule_ip, port: p } => {
                *rule_ip == canon && (port == 0 || p.is_none_or(|rp| rp == port))
            }
            _ => false,
        })
    }

    fn localhost_host_explicitly_matches(&self, norm_host: &str, port: u16) -> bool {
        if !is_localhost_name(norm_host) {
            return false;
        }
        self.rules.iter().any(|r| match r {
            AllowRule::Host { host, port: p } => {
                host == norm_host && (port == 0 || p.is_none_or(|rp| rp == port))
            }
            _ => false,
        })
    }

    fn host_explicitly_matches(&self, norm_host: &str, port: u16, ip: IpAddr) -> bool {
        let canon = canonical_ip(ip);
        self.rules.iter().any(|r| match r {
            AllowRule::Host { host, port: p } => {
                host == norm_host && (port == 0 || p.is_none_or(|rp| rp == port))
            }
            AllowRule::WildcardDomain { suffix, port: p } => {
                norm_host.len() > suffix.len() + 1
                    && norm_host.ends_with(suffix)
                    && norm_host.as_bytes()[norm_host.len() - suffix.len() - 1] == b'.'
                    && (port == 0 || p.is_none_or(|rp| rp == port))
            }
            AllowRule::Ip { ip: rule_ip, port: p } => {
                *rule_ip == canon && (port == 0 || p.is_none_or(|rp| rp == port))
            }
            AllowRule::Public | AllowRule::Loopback | AllowRule::Private => false,
        })
    }

    /// Enforces the SSRF IP boundary and `httpAllow` rules against a resolved IP.
    ///
    /// Domain / wildcard rules (`api.example.com`, `*.example.com`) only match
    /// publicly routable IPs: an attacker-controlled domain resolving to
    /// `127.0.0.1` or `10.0.0.1` is still blocked unless the manifest explicitly
    /// allows `loopback` / `private` or that literal IP.
    pub fn check_resolved_ip(&self, host: &str, port: u16, ip: IpAddr) -> Result<(), String> {
        let canon = canonical_ip(ip);
        if is_always_blocked_ip(canon) {
            return Err(format!("address `{canon}` is blocked by SSRF policy"));
        }
        let norm_host = host
            .trim_start_matches('[')
            .trim_end_matches(']')
            .trim_end_matches('.')
            .to_ascii_lowercase();

        if is_loopback_ip(canon) {
            let allowed = self.allow_loopback_implicit
                || self.rules.iter().any(|r| matches!(r, AllowRule::Loopback))
                || self.ip_explicitly_matches(port, canon)
                || self.localhost_host_explicitly_matches(&norm_host, port);
            if !allowed {
                return Err(format!("loopback address `{canon}` is blocked by SSRF policy"));
            }
            return Ok(());
        }

        if is_private_or_special_ip(canon) {
            let allowed = self.rules.iter().any(|r| matches!(r, AllowRule::Private))
                || self.ip_explicitly_matches(port, canon);
            if !allowed {
                return Err(format!("private/internal address `{canon}` is blocked by SSRF policy"));
            }
            return Ok(());
        }

        // Publicly routable address.
        if !self.has_allowlist {
            return Ok(());
        }
        let allowed = self.rules.iter().any(|r| matches!(r, AllowRule::Public))
            || self.host_explicitly_matches(&norm_host, port, canon);
        if !allowed {
            return Err(format!("host `{norm_host}` ({canon}) is not in manifest httpAllow"));
        }
        Ok(())
    }

    /// Resolves [url] via the system DNS resolver and checks every returned IP.
    pub async fn resolve_and_check(&self, url: &Url) -> Result<Vec<SocketAddr>, String> {
        let Some(host) = url.host() else {
            return Err("URL is missing a host".into());
        };
        let Some(port) = url.port_or_known_default() else {
            return Err("URL is missing a port".into());
        };
        match host {
            Host::Ipv4(v4) => {
                let ip = IpAddr::V4(v4);
                self.check_resolved_ip(&v4.to_string(), port, ip)?;
                Ok(vec![SocketAddr::new(ip, port)])
            }
            Host::Ipv6(v6) => {
                let ip = IpAddr::V6(v6);
                self.check_resolved_ip(&v6.to_string(), port, ip)?;
                Ok(vec![SocketAddr::new(ip, port)])
            }
            Host::Domain(domain) => {
                let addrs: Vec<SocketAddr> = tokio::net::lookup_host((domain, port))
                    .await
                    .map_err(|e| format!("DNS resolution failed for `{domain}`: {e}"))?
                    .collect();
                if addrs.is_empty() {
                    return Err(format!("DNS returned no addresses for `{domain}`"));
                }
                for addr in &addrs {
                    self.check_resolved_ip(domain, port, addr.ip())?;
                }
                Ok(addrs)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_policy_blocks_loopback_private_cgnat_imds_and_mapped_v6() {
        let policy = HttpPolicy::new(&[], false);
        assert!(policy.check_url("https://example.com/api").is_ok());
        assert!(matches!(
            policy.check_url("https://user:pass@example.com/"),
            Err(HttpPolicyError::InvalidArgument(_))
        ));
        assert!(matches!(
            policy.check_url("file:///etc/passwd"),
            Err(HttpPolicyError::InvalidArgument(_))
        ));
        assert!(matches!(
            policy.check_url("http://127.0.0.1:0/"),
            Err(HttpPolicyError::InvalidArgument(_))
        ));
        assert!(matches!(
            policy.check_url("http://localhost:8080/"),
            Err(HttpPolicyError::PermissionDenied(_))
        ));
        assert!(policy.check_url("http://foo.localhost/").is_err());
        assert!(policy.check_url("http://127.0.0.1:11434/").is_err());
        assert!(policy.check_url("http://[::1]:11434/").is_err());
        assert!(policy.check_url("http://0.0.0.0/").is_err());
        assert!(policy.check_url("http://[::]/").is_err());
        assert!(policy.check_url("http://169.254.169.254/latest/meta-data/").is_err());
        assert!(policy.check_url("http://[fe80::1]/").is_err());
        assert!(policy.check_url("http://10.0.0.1/").is_err());
        assert!(policy.check_url("http://172.16.0.1/").is_err());
        assert!(policy.check_url("http://192.168.1.1/").is_err());
        assert!(policy.check_url("http://100.64.0.1/").is_err());
        assert!(policy.check_url("http://[fc00::1]/").is_err());
        assert!(policy.check_url("http://[::ffff:127.0.0.1]/").is_err());
        assert!(policy.check_url("http://[::ffff:169.254.169.254]/").is_err());
        assert!(policy.check_url("http://[::ffff:10.0.0.1]/").is_err());

        // Public IP passes.
        assert!(policy.check_url("https://1.1.1.1/").is_ok());
        assert!(policy.check_resolved_ip("example.com", 443, "93.184.216.34".parse().unwrap()).is_ok());
        // DNS rebinding to internal/IMDS fails even for public domain names.
        assert!(policy.check_resolved_ip("evil.example", 80, "127.0.0.1".parse().unwrap()).is_err());
        assert!(policy.check_resolved_ip("evil.example", 80, "169.254.169.254".parse().unwrap()).is_err());
        assert!(policy.check_resolved_ip("evil.example", 80, "10.0.0.5".parse().unwrap()).is_err());
    }

    #[test]
    fn http_allow_enforces_explicit_hosts_wildcards_ports_and_keywords() {
        let allow = vec![
            "api.github.com".to_string(),
            "*.huggingface.co:443".to_string(),
            "127.0.0.1:11434".to_string(),
        ];
        assert!(validate_http_allow(&allow).is_ok());
        let policy = HttpPolicy::new(&allow, false);
        assert!(policy.check_url("https://api.github.com/repos").is_ok());
        assert!(policy.check_url("https://cdn.huggingface.co/model").is_ok());
        assert!(policy.check_url("http://cdn.huggingface.co/model").is_err()); // wrong port 80 != 443
        assert!(policy.check_url("https://huggingface.co/model").is_err()); // bare apex doesn't match *.
        assert!(policy.check_url("https://other.example.com/").is_err());
        assert!(policy.check_url("http://127.0.0.1:11434/api/tags").is_ok());
        assert!(policy.check_url("http://127.0.0.1:8080/").is_err());

        // Even with `private` or `loopback`, cloud IMDS, tunnel prefixes, and reserved ranges stay blocked.
        let priv_policy = HttpPolicy::new(&["loopback".into(), "private".into()], false);
        assert!(priv_policy.check_url("http://127.0.0.1:11434/").is_ok());
        assert!(priv_policy.check_url("http://192.168.1.20:8000/").is_ok());
        assert!(priv_policy.check_url("http://169.254.169.254/").is_err());
        assert!(priv_policy.check_url("http://[fd00:ec2::254]/").is_err());
        assert!(priv_policy.check_url("http://100.100.100.200/").is_err());
        assert!(priv_policy.check_url("http://[64:ff9b::169.254.169.254]/").is_err());
        assert!(priv_policy.check_url("http://[64:ff9b:1::a9fe:a9fe]/").is_err());
        assert!(priv_policy.check_url("http://[2002:a9fe:a9fe::1]/").is_err());
        assert!(priv_policy.check_url("http://[2001:0::1]/").is_err());
        assert!(priv_policy.check_url("http://192.88.99.1/").is_err());
        assert!(priv_policy.check_url("http://0.0.0.0/").is_err());
        assert!(priv_policy.check_url("https://1.1.1.1/").is_err()); // no `public`
        assert!(validate_http_allow_entry("[2002:a9fe:a9fe::1]").is_err());
        assert!(validate_http_allow_entry("[64:ff9b:1::1]").is_err());
        assert!(validate_http_allow_entry("[2001:0::1]").is_err());

        // Domain / wildcard allowlist entries must NEVER bypass loopback/private
        // SSRF protection when an attacker's DNS points to internal IPs.
        assert!(policy.check_resolved_ip("api.github.com", 443, "127.0.0.1".parse().unwrap()).is_err());
        assert!(policy.check_resolved_ip("api.github.com", 443, "10.0.0.1".parse().unwrap()).is_err());
        assert!(policy.check_resolved_ip("api.github.com", 443, "100.64.0.1".parse().unwrap()).is_err());
        assert!(policy.check_resolved_ip("cdn.huggingface.co", 443, "::1".parse().unwrap()).is_err());
        assert!(policy.check_resolved_ip("cdn.huggingface.co", 443, "64:ff9b::127.0.0.1".parse().unwrap()).is_err());
        assert!(policy.check_resolved_ip("cdn.huggingface.co", 443, "::127.0.0.1".parse().unwrap()).is_err());
        assert!(policy.check_resolved_ip("cdn.huggingface.co", 443, "2002:0a00:0001::1".parse().unwrap()).is_err());
        // Literal `localhost:11434` rule still works for localhost.
        let localhost_policy = HttpPolicy::new(&["localhost:11434".into()], false);
        assert!(localhost_policy.check_resolved_ip("localhost", 11434, "127.0.0.1".parse().unwrap()).is_ok());
        assert!(localhost_policy.check_resolved_ip("localhost", 8080, "127.0.0.1".parse().unwrap()).is_err());

        // Literal IP rules allow hostnames through pre-DNS check when port matches,
        // and enforce the exact resolved IP after DNS lookup.
        let ip_only = HttpPolicy::new(&["10.0.0.5:8080".into(), "127.0.0.1:11434".into()], false);
        assert!(ip_only.check_url("http://nas.internal:8080/").is_ok());
        assert!(ip_only.check_url("http://nas.internal:9090/").is_err());
        assert!(ip_only.check_resolved_ip("nas.internal", 8080, "10.0.0.5".parse().unwrap()).is_ok());
        assert!(ip_only.check_resolved_ip("nas.internal", 8080, "10.0.0.6".parse().unwrap()).is_err());
        assert!(ip_only.check_resolved_ip("nas.internal", 8080, "1.1.1.1".parse().unwrap()).is_err());
        assert!(ip_only.check_url("http://localhost:11434/api/tags").is_ok());
        assert!(ip_only.check_url("http://localhost:8080/").is_err());
        assert!(matches!(
            ip_only.check_url("http://127.0.0.1:0/"),
            Err(HttpPolicyError::InvalidArgument(_))
        ));
        assert!(ip_only.check_resolved_ip("localhost", 11434, "127.0.0.1".parse().unwrap()).is_ok());
        assert!(ip_only.check_resolved_ip("localhost", 11434, "::1".parse().unwrap()).is_err());

        // Non-empty httpAllow containing only invalid/unrecognized entries must
        // fail closed rather than falling back to unrestricted public access.
        let invalid_only = HttpPolicy::new(&["169.254.169.254".into()], false);
        assert!(matches!(
            invalid_only.check_url("https://example.com/"),
            Err(HttpPolicyError::PermissionDenied(_))
        ));
        assert!(invalid_only.check_resolved_ip("example.com", 443, "1.1.1.1".parse().unwrap()).is_err());
    }

    #[test]
    fn implicit_loopback_allows_localhost_but_still_blocks_imds_and_private() {
        let policy = HttpPolicy::new(&[], true);
        assert!(policy.check_url("http://127.0.0.1:11434/api/tags").is_ok());
        assert!(policy.check_url("http://localhost:11434/").is_ok());
        assert!(policy.check_url("https://github.com/").is_ok());
        assert!(policy.check_url("http://169.254.169.254/").is_err());
        assert!(policy.check_url("http://10.0.0.1/").is_err());
    }

    #[test]
    fn validates_http_allow_entries_and_request_headers() {
        for bad in [
            "",
            "*",
            "*.com",
            "https://example.com",
            "example.com/path",
            "user@example.com",
            "169.254.169.254",
            "0.0.0.0",
            "[::]",
            "[fe80::1]",
            "example.com:0",
            "example.com:99999",
            "bad host",
        ] {
            assert!(validate_http_allow_entry(bad).is_err(), "expected reject for {bad:?}");
        }
        assert!(validate_http_allow(&["api.example.com".into(), "API.EXAMPLE.COM".into()]).is_err());
        assert!(validate_http_method("get").is_ok());
        assert!(validate_http_method("CONNECT").is_err());
        assert!(validate_http_method("GET / HTTP/1.1").is_err());
        assert!(validate_request_headers(&[("Authorization".into(), "Bearer x".into())]).is_ok());
        assert!(validate_request_headers(&[(" Host".into(), "evil.com".into())]).is_err());
        assert!(validate_request_headers(&[("X-Space ".into(), "1".into())]).is_err());
        assert!(validate_request_headers(&[("Host".into(), "evil.com".into())]).is_err());
        assert!(validate_request_headers(&[("Proxy-Authorization".into(), "Basic x".into())]).is_err());
        assert!(validate_request_headers(&[("X-Test".into(), "a\r\nX-Inject: 1".into())]).is_err());
        assert!(validate_request_headers(&[("X-Ctrl".into(), "a\x07b".into())]).is_err());
    }
}
