//
//  MonitorClient.swift
//  WatchEnd Watch App
//
//  Reads one server's `/api/v1/metrics` and `/api/v1/metrics/history` with the scoped,
//  read-only token the phone obtained from the agent.
//
//  The watch fetches for itself rather than being fed by the phone, so a watch
//  on Wi-Fi away from its phone still updates.
//

import Darwin
import Foundation

/// `sbm_parser::protocol::PROTOCOL`, named in `X-SBM-Protocol`;
/// `crates/sbm_parser/tests/protocol_clients.rs` keeps it equal.
private let sbmProtocol = "5"

enum MonitorError: LocalizedError {
    case badUrl(String)
    case http(Int, String)
    case decoding(String)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .badUrl(let s): return s
        case .http(let code, let msg): return msg.isEmpty ? "HTTP \(code)" : msg
        case .decoding(let s): return s
        case .transport(let s): return s
        }
    }
}

/// A reading of one server, already reduced to what a 45mm screen can show.
struct MonitorReading {
    let name: String
    let cpu: Double?
    let mem: Double?
    let disk: Double?
    let memText: String
    let diskText: String
    let netText: String
    let uptime: String?
}

final class MonitorClient: NSObject {
    /// One client per server, so its URLSession connection pool outlives a
    /// single refresh.
    private static var cache: [String: (server: WatchServer, client: MonitorClient)] = [:]
    private static let cacheLock = NSLock()

    static func shared(for server: WatchServer) -> MonitorClient {
        cacheLock.lock()
        defer { cacheLock.unlock() }

        // Keyed by id but compared by value: an address or certificate setting
        // the phone changed must not keep talking to the old endpoint.
        if let entry = cache[server.id], entry.server == server {
            return entry.client
        }
        let client = MonitorClient(server: server)
        cache[server.id] = (server, client)
        return client
    }

    let server: WatchServer

    private struct MissingTokenError: Error {}
    private struct PlaintextRefusedError: Error {}

    private struct Target: Equatable {
        let base: String
        let tokenAccount: WatchStore.TokenAccount
        /// True only for the first endpoint and its recognized legacy
        /// `fallbackAddr` sibling so independent Monitor nodes never read a
        /// server's bare compatibility token.
        let allowsLegacyFallback: Bool
        let certSha256: String?
        let allowInsecure: Bool
    }

    private final class PinnedSessionDelegate: NSObject, URLSessionTaskDelegate {
        let pin: String?

        init(pin: String?) {
            self.pin = pin
        }

        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust,
                  !SecTrustEvaluateWithError(trust, nil)
            else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            if certPinAccepts(trust, pin: pin) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Refused, as the app and the widget refuse them: a 3xx would
            // otherwise take the bearer token to plaintext HTTP or another host.
            completionHandler(nil)
        }
    }

    private var sessions: [String: URLSession] = [:]
    private let sessionsLock = NSLock()

    init(server: WatchServer) {
        self.server = server
        super.init()
    }

    deinit {
        sessionsLock.lock()
        let active = Array(sessions.values)
        sessions.removeAll()
        sessionsLock.unlock()
        for session in active {
            session.invalidateAndCancel()
        }
    }

    private func session(for pin: String?) -> URLSession {
        let key = pin ?? ""
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        if let existing = sessions[key] {
            return existing
        }
        let delegate = PinnedSessionDelegate(pin: pin)
        // Nothing kept on disk (responses, cookies), and the TLS 1.2 floor ATS
        // normally enforces, which plaintext servers' arbitrary loads lift.
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let created = URLSession(
            configuration: config,
            delegate: delegate,
            delegateQueue: nil
        )
        sessions[key] = created
        return created
    }

    /// Whether a bearer token may go to this URL.
    ///
    /// The same question the phone asks before every request, and the home
    /// widget after it. Loopback counts as secure without TLS — the reverse
    /// proxy on the same host really is encrypted — and everything else in
    /// plaintext needs the endpoint's own opt-in.
    private static func isSendable(_ url: URL, allowInsecure: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty
        else { return false }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        if allowInsecure { return true }
        return isSecurePlaintextHost(host)
    }

    /// Loopback, or the literal name `localhost`.
    ///
    /// The watch and the widget have no Tailscale of their own: a
    /// `100.64.0.0/10` peer or a `*.ts.net` name reaches them only over
    /// whatever VPN the system runs, which this process cannot tell from any
    /// other network. The app's built-in tailnet never carries their requests,
    /// so such addresses still need the server's own opt-in.
    private static func isSecurePlaintextHost(_ raw: String) -> Bool {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasPrefix("["), name.hasSuffix("]"), name.count > 2 {
            name = String(name.dropFirst().dropLast())
        }
        if name.hasSuffix(".") { name.removeLast() }
        if name.isEmpty { return false }
        if name == "localhost" { return true }
        return isLoopbackHost(raw)
    }

    /// `127.0.0.0/8`, `::1`, or an IPv4-mapped loopback address.
    ///
    /// Read as written: `127.0.0.1.` and `::1%en0` are names to the resolver
    /// and to a tailnet dial, so they are not loopback either.
    private static func isLoopbackHost(_ raw: String) -> Bool {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 {
            host = String(host.dropFirst().dropLast())
        }
        if host.isEmpty || host.hasSuffix(".") || host.contains("%") { return false }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let bytes = withUnsafeBytes(of: &v4) { Array($0) }
            return bytes[0] == 127
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0) }
            if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 {
                return true
            }
            if bytes[0..<10].allSatisfy({ $0 == 0 }),
               bytes[10] == 0xff, bytes[11] == 0xff {
                return bytes[12] == 127
            }
        }
        return false
    }

    private static func normalizeBase(_ raw: String) -> String {
        let addr = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return addr.hasSuffix("/") ? String(addr.dropLast()) : addr
    }

    /// Ordered endpoint targets keeping each endpoint's address, scoped token
    /// account, certificate pin, and plaintext opt-in paired together. Falls
    /// back to top-level `addr` / `fallbackAddr` for older payloads.
    private var targets: [Target] {
        var out: [Target] = []
        if !server.endpoints.isEmpty {
            for ep in server.endpoints {
                let base = Self.normalizeBase(ep.addr)
                guard !base.isEmpty else { continue }
                let target = Target(
                    base: base,
                    tokenAccount: .endpoint(serverId: server.id, nodeId: ep.nodeId),
                    allowsLegacyFallback: out.isEmpty,
                    certSha256: ep.certSha256,
                    allowInsecure: ep.allowInsecure
                )
                if !out.contains(target) { out.append(target) }
            }
            if let fallback = server.fallbackAddr {
                let base = Self.normalizeBase(fallback)
                if !base.isEmpty, let primary = out.first,
                   !out.contains(where: { $0.base == base })
                {
                    out.append(
                        Target(
                            base: base,
                            tokenAccount: primary.tokenAccount,
                            allowsLegacyFallback: primary.allowsLegacyFallback,
                            certSha256: primary.certSha256,
                            allowInsecure: primary.allowInsecure
                        )
                    )
                }
            }
            if !out.isEmpty { return out }
        }
        for raw in [server.addr, server.fallbackAddr ?? ""] {
            let base = Self.normalizeBase(raw)
            guard !base.isEmpty else { continue }
            let target = Target(
                base: base,
                tokenAccount: .legacy(serverId: server.id),
                allowsLegacyFallback: false,
                certSha256: server.certSha256,
                allowInsecure: server.allowInsecure
            )
            if !out.contains(target) { out.append(target) }
        }
        return out
    }

    /// The target that answered last, tried first: the watch moves between
    /// the phone's network and its own, and this client lives across both.
    private var answered: Target?
    private let answeredLock = NSLock()

    // MARK: - Public

    /// Current values plus whatever history the agent has stored.
    ///
    /// History failing is not fatal: an agent that has just started has none,
    /// and a page with live numbers and no chart is better than an error.
    /// History is always fetched from the exact target that supplied metrics so
    /// independent agents never get mixed into one reading + chart pair.
    func load() async throws -> (MonitorReading, [HistoryPoint]) {
        let (reading, target) = try await loadMetrics()
        let history = (try? await loadHistory(on: target)) ?? []
        return (reading, history)
    }

    // MARK: - monitor /api/v1

    private static func percent(used: UInt64, of total: UInt64) -> Double {
        guard total > 0 else { return 0 }
        return Double(used) / Double(total) * 100
    }

    private func loadMetrics() async throws -> (MonitorReading, Target) {
        let (metrics, target): (Metrics, Target) = try await getWithTarget("/api/v1/metrics")
        let reading = MonitorReading(
            name: metrics.server_name,
            // A field the agent did not send must not cost the whole reading.
            // Every one of these was required here while the home widget's
            // copy of the same struct had them optional, so one absent number
            // failed the decode and the watch showed nothing at all — where
            // the widget on the same phone, reading the same agent, drew the
            // rest. A percentage the agent omitted is recomputed from the two
            // byte counts beside it, which is what it is.
            cpu: metrics.cpu_usage ?? 0,
            mem: metrics.memory.usage_percent
                ?? Self.percent(used: metrics.memory.used, of: metrics.memory.total),
            disk: metrics.disk.usage_percent
                ?? Self.percent(used: metrics.disk.used, of: metrics.disk.total),
            memText: "\(formatBytes(Double(metrics.memory.used))) / \(formatBytes(Double(metrics.memory.total)))",
            diskText: "\(formatBytes(Double(metrics.disk.used))) / \(formatBytes(Double(metrics.disk.total)))",
            netText: "\(formatBytes(Double(metrics.network.rx_bytes))) / \(formatBytes(Double(metrics.network.tx_bytes)))",
            uptime: metrics.uptime
        )
        return (reading, target)
    }

    /// The window, thinned by the agent to what a watch-sized chart can draw.
    ///
    /// `max_points` is what makes the window mean what it says: without it the
    /// agent answers with 300 buckets regardless, and the tail taken from them
    /// covers the newest fifth of the hour rather than the hour. An agent too
    /// old to know the parameter still answers with 300, so the tail is taken
    /// either way.
    private func loadHistory(minutes: Int = 60, on target: Target) async throws -> [HistoryPoint] {
        let maxPoints = WatchSnapshot.maxSeriesPoints
        return try await get(
            "/api/v1/metrics/history?minutes=\(minutes)&max_points=\(maxPoints)",
            at: target
        )
    }

    /// [path] from the first of the server's targets that can be connected to,
    /// returning both the decoded value and the exact target that answered.
    /// Only a connection that never opened moves on: an answer, even a refusal,
    /// came from the agent, and each endpoint keeps its own token and TLS pin.
    private func getWithTarget<T: Decodable>(_ path: String) async throws -> (T, Target) {
        var ordered = targets
        answeredLock.lock()
        let last = answered
        answeredLock.unlock()
        if let last, let i = ordered.firstIndex(of: last) {
            ordered.insert(ordered.remove(at: i), at: 0)
        }
        var unreachable: Error?
        var missingToken = false
        var plaintextRefused = false
        for target in ordered {
            do {
                let value: T = try await get(path, at: target)
                answeredLock.lock()
                answered = target
                answeredLock.unlock()
                return (value, target)
            } catch let error as URLError where Self.isUnreachable(error) {
                unreachable = error
            } catch is MissingTokenError {
                missingToken = true
            } catch is PlaintextRefusedError {
                plaintextRefused = true
            }
        }
        if let unreachable {
            throw MonitorError.transport(unreachable.localizedDescription)
        }
        if missingToken {
            throw MonitorError.http(401, "No read-only watch token")
        }
        if plaintextRefused {
            throw MonitorError.transport("HTTPS required")
        }
        throw MonitorError.transport("")
    }

    private static func isUnreachable(_ error: URLError) -> Bool {
        switch error.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .timedOut, .networkConnectionLost, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    private func get<T: Decodable>(_ path: String, at target: Target) async throws -> T {
        guard let url = URL(string: target.base + path) else {
            throw MonitorError.badUrl(target.base + path)
        }
        var req = URLRequest(url: url)
        guard Self.isSendable(url, allowInsecure: target.allowInsecure) else {
            throw PlaintextRefusedError()
        }
        let usedAccount: WatchStore.TokenAccount
        let token: String
        if let scoped = WatchStore.token(for: target.tokenAccount, address: target.base),
           !scoped.isEmpty
        {
            usedAccount = target.tokenAccount
            token = scoped
        } else if target.allowsLegacyFallback,
                  let legacy = WatchStore.token(
                      for: .legacy(serverId: server.id),
                      address: target.base
                  ),
                  !legacy.isEmpty
        {
            usedAccount = .legacy(serverId: server.id)
            token = legacy
        } else {
            throw MissingTokenError()
        }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(sbmProtocol, forHTTPHeaderField: "X-SBM-Protocol")
        let data = try await send(
            req,
            for: target,
            tokenAccount: usedAccount,
            usedToken: token
        )
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw MonitorError.decoding("\(error)")
        }
    }

    // MARK: - Transport

    private func send(
        _ req: URLRequest,
        for target: Target,
        tokenAccount: WatchStore.TokenAccount,
        usedToken: String
    ) async throws -> Data {
        var req = req
        req.timeoutInterval = 10

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session(for: target.certSha256).data(for: req)
        } catch let error as URLError where Self.isUnreachable(error) {
            throw error
        } catch {
            throw MonitorError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else { return data }
        // The agent refuses a token with a 401. A 403 is a proxy's, or a
        // policy's: the token works again on another network.
        if http.statusCode == 401 {
            // Drop only if this exact rejected credential is still stored,
            // preserving any renewal persisted while this request was in flight.
            WatchStore.deleteTokenIfMatches(usedToken, for: tokenAccount)
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            // The agent answers errors as `{"error": "..."}`; anything else is
            // shown as the bare status code.
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            throw MonitorError.http(http.statusCode, obj?["error"] as? String ?? "")
        }
        return data
    }
}

// MARK: - Wire types

/// Mirrors monitor's `SystemMetrics`, narrowed to the fields the watch shows.
/// Decoding ignores everything else, so agent-side additions are harmless.
private struct Metrics: Decodable {
    struct Memory: Decodable {
        let total: UInt64
        let used: UInt64
        let usage_percent: Double?
    }

    struct Disk: Decodable {
        let total: UInt64
        let used: UInt64
        let usage_percent: Double?
    }

    struct Network: Decodable {
        let rx_bytes: UInt64
        let tx_bytes: UInt64
    }

    let server_name: String
    let cpu_usage: Double?
    let memory: Memory
    let disk: Disk
    let network: Network
    let uptime: String?
}

/// One bucket of monitor's `/api/v1/metrics/history`, oldest first.
struct HistoryPoint: Decodable {
    let cpu: Double
    let memory: Double
    let disk: Double
    let net_rx_speed: Double
    let net_tx_speed: Double
}
