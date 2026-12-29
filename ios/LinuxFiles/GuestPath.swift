import Foundation

/// Paths inside a Linux rootfs, resolved the way the guest resolves them.
///
/// The iOS twin of Android's `GuestPath.kt`. A rootfs is full of links written
/// for the guest — `/bin -> usr/bin`, `/etc/alternatives/awk -> /usr/bin/mawk`
/// — and opened as host paths an absolute target lands on the device's own
/// `/`. Every path here is resolved one component at a time against the
/// rootfs instead, so what comes out holds no link but, when asked for, the
/// last component, and never leaves the rootfs.
enum GuestPath {
    /// The most links one lookup follows, as Linux's `MAXSYMLINKS`.
    static let maxLinks = 40

    /// [path] made absolute and free of `.`, `..` and repeated separators.
    static func normalize(_ path: String) -> String {
        "/" + segments(path).joined(separator: "/")
    }

    static func parent(_ path: String) -> String {
        let parts = segments(path)
        return parts.isEmpty ? "/" : "/" + parts.dropLast().joined(separator: "/")
    }

    static func child(_ parent: String, _ name: String) -> String {
        normalize(parent.hasSuffix("/") ? parent + name : parent + "/" + name)
    }

    static func name(_ path: String) -> String {
        segments(path).last ?? ""
    }

    /// The host path [guest] names under [root], or nil for a lookup that
    /// loops. [readLink] answers a host path's link target, nil for anything
    /// that is not a link. [followLast] follows a link in the final component
    /// too: reading does, deleting and renaming act on the link itself.
    static func resolve(
        root: String,
        guest: String,
        followLast: Bool,
        readLink: (String) throws -> String?
    ) rethrows -> String? {
        var pending = segments(guest, clamp: false)
        var done: [String] = []
        var links = 0
        while !pending.isEmpty {
            let part = pending.removeFirst()
            if part == "." { continue }
            // Never above the rootfs: the guest's `/..` is its `/`.
            if part == ".." {
                if !done.isEmpty { done.removeLast() }
                continue
            }
            let host = join(root, done + [part])
            let target = pending.isEmpty && !followLast ? nil : try readLink(host)
            guard let target else {
                done.append(part)
                continue
            }
            links += 1
            if links > maxLinks { return nil }
            if target.hasPrefix("/") { done.removeAll() }
            pending.insert(contentsOf: segments(target, clamp: false), at: 0)
        }
        return join(root, done)
    }

    private static func join(_ root: String, _ parts: [String]) -> String {
        guard !parts.isEmpty else { return root }
        var base = root
        while base.hasSuffix("/") { base.removeLast() }
        return base + "/" + parts.joined(separator: "/")
    }

    /// The non-empty components of [path]. With [clamp], `.` is dropped and
    /// `..` taken back lexically; without it both are kept for [resolve].
    private static func segments(_ path: String, clamp: Bool = true) -> [String] {
        var out: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            let p = String(part)
            if !clamp {
                out.append(p)
                continue
            }
            switch p {
            case ".": break
            case "..": if !out.isEmpty { out.removeLast() }
            default: out.append(p)
            }
        }
        return out
    }
}

/// Platform-independent identifier encoding, decoding, and host-path mapping
/// for the unified `ServerBox` File Provider (`Files/` and `Linux/`).
///
/// Identifier layout:
/// - `files:<path>` — local files root (`files:/`) and its descendants
/// - `linux:` — the `Linux/` container listing installed rootfs instances
/// - `linux:<system>:<path>` — an entry inside an installed Linux system
enum ProviderRoute: Equatable {
    static let filesPrefix = "files:"
    static let linuxPrefix = "linux:"
    static let filesRootRaw = "files:/"
    static let linuxSectionRaw = "linux:"

    case files(path: String)
    case linuxSection
    case linux(system: String, path: String)

    var rawIdentifier: String {
        switch self {
        case .files(let path):
            return "\(Self.filesPrefix)\(GuestPath.normalize(path))"
        case .linuxSection:
            return Self.linuxSectionRaw
        case .linux(let system, let path):
            return "\(Self.linuxPrefix)\(system):\(GuestPath.normalize(path))"
        }
    }

    static func parse(_ raw: String) -> ProviderRoute? {
        if raw == linuxSectionRaw {
            return .linuxSection
        }
        if raw.hasPrefix(linuxPrefix) {
            let rest = raw.dropFirst(linuxPrefix.count)
            guard let at = rest.firstIndex(of: ":"), at != rest.startIndex else {
                return nil
            }
            let system = String(rest[..<at])
            let path = String(rest[rest.index(after: at)...])
            guard path.hasPrefix("/") else { return nil }
            return .linux(system: system, path: GuestPath.normalize(path))
        }
        if raw.hasPrefix(filesPrefix) {
            let rest = String(raw.dropFirst(filesPrefix.count))
            guard rest.hasPrefix("/") else { return nil }
            return .files(path: GuestPath.normalize(rest))
        }
        return nil
    }

    /// Parses canonical identifiers and also accepts previously issued legacy
    /// `<system>:<path>` Linux identifiers (e.g. `alpine:/etc/hosts`) so
    /// persistent identifiers cached by iOS before the unified root remain
    /// resolvable.
    static func parseCompatible(_ raw: String) -> (route: ProviderRoute, isLegacy: Bool)? {
        if let canonical = parse(raw) {
            return (canonical, false)
        }
        guard !raw.hasPrefix(filesPrefix), !raw.hasPrefix(linuxPrefix) else {
            return nil
        }
        guard let at = raw.firstIndex(of: ":"), at != raw.startIndex else {
            return nil
        }
        let system = String(raw[..<at])
        let path = String(raw[raw.index(after: at)...])
        guard path.hasPrefix("/") else { return nil }
        return (.linux(system: system, path: GuestPath.normalize(path)), true)
    }

    /// Maps a host filesystem path under `File Provider Storage/{files,linux}`
    /// back to its provider route, or `nil` when outside both roots or
    /// targeting a Linux system's `.installed` marker.
    static func fromHostPath(
        _ hostPath: String,
        filesRoot: String,
        linuxRoot: String,
        linuxMarker: String = ".installed",
        isSystem: (String) -> Bool
    ) -> ProviderRoute? {
        let path = canonical(hostPath)
        let filesBase = canonical(filesRoot)
        if path == filesBase {
            return .files(path: "/")
        }
        if path.hasPrefix(filesBase + "/") {
            let rel = String(path.dropFirst(filesBase.count))
            return .files(path: GuestPath.normalize(rel))
        }

        let linuxBase = canonical(linuxRoot)
        if path == linuxBase {
            return .linuxSection
        }
        if path.hasPrefix(linuxBase + "/") {
            let rest = path.dropFirst(linuxBase.count + 1)
            let system = String(rest.prefix { $0 != "/" })
            guard isSystem(system) else { return nil }
            let inner = GuestPath.normalize(String(rest.dropFirst(system.count)))
            if inner == "/\(linuxMarker)" { return nil }
            return .linux(system: system, path: inner)
        }
        return nil
    }

    /// Collapses `.`/`..`/repeated separators and strips `/private`
    /// (macOS/iOS `/private/var` == `/var`).
    static func canonical(_ rawPath: String) -> String {
        let normalized = GuestPath.normalize(rawPath)
        return normalized.hasPrefix("/private/")
            ? String(normalized.dropFirst("/private".count))
            : normalized
    }
}
