import FileProvider
import Foundation

/// Shared primitives for both roots served out of the App Group's
/// `File Provider Storage`: `files/` (local user files) and `linux/`
/// (installed Linux rootfs instances).
enum ProviderStorage {
    static let rootURL = NSFileProviderManager.default.documentStorageURL

    /// Where imports and cross-tree copies are built before atomic rename into
    /// their destination: beside `files/` and `linux/`, invisible to users and
    /// guests, and on the same volume so publishing is a single rename.
    /// Entries left behind by a terminated extension are swept after 24 hours.
    static func staging() throws -> DirHandle {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let name = ".staging"
        let top = try DirHandle.open(root: rootURL.path, path: rootURL.path)
        do { try top.makeDirectory(name) } catch let e as NSError where e.code == Int(EEXIST) {}
        let dir = try top.open(name)
        let stale = Date().addingTimeInterval(-86400)
        for entry in (try? dir.names()) ?? [] where (dir.modified(entry) ?? stale) < stale {
            try? dir.remove(entry)
        }
        return dir
    }

    /// Whether the host kernel, resolving every link, lands [host] in [root].
    static func within(_ root: String, _ host: String) -> Bool {
        guard let base = realpath(root), let real = realpath(host) else { return false }
        return real == base || real.hasPrefix(base + "/")
    }

    private static func realpath(_ path: String) -> String? {
        guard let p = Darwin.realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    /// The type bits of what is at [path], not following a link; nil when
    /// nothing is there.
    static func kind(_ path: String) -> mode_t? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st.st_mode & S_IFMT
    }

    /// [path]'s target, or nil when it is not a link. A link that cannot be
    /// read fails the lookup: passing it on as a plain path would let the
    /// kernel resolve it against the device's `/`.
    static func readLink(_ path: String) throws -> String? {
        guard kind(path) == S_IFLNK else { return nil }
        do {
            return try FileManager.default.destinationOfSymbolicLink(atPath: path)
        } catch {
            throw NSFileProviderError(.noSuchItem)
        }
    }

    static func checkName(_ name: String, trim: Bool = true) throws -> String {
        let candidate = trim ? name.trimmingCharacters(in: .whitespaces) : name
        guard !candidate.isEmpty, candidate != ".", candidate != "..",
              !candidate.contains("/"), !candidate.contains("\0")
        else { throw CocoaError(.fileWriteInvalidFileName) }
        return candidate
    }

    /// [name], or `name 2.ext` when that is taken in [dir], as the Files app
    /// names a copy.
    static func freeName(in dir: DirHandle, _ name: String) -> String {
        if dir.kind(name) == nil { return name }
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            if dir.kind(candidate) == nil { return candidate }
            n += 1
        }
    }
}

/// The app's user-visible local files root (`Paths.file`), served in place
/// from `<App Group>/File Provider Storage/files` as the top-level `Files/`
/// folder in the Files app.
enum FilesFS {
    static let container = ProviderStorage.rootURL
        .appendingPathComponent("files", isDirectory: true)

    static func ensureContainer() throws {
        if ProviderStorage.kind(container.path) == S_IFDIR { return }
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    }

    struct Doc {
        let path: String

        var isTop: Bool { path == "/" }

        var identifier: NSFileProviderItemIdentifier {
            NSFileProviderItemIdentifier(ProviderRoute.files(path: path).rawIdentifier)
        }

        var parent: NSFileProviderItemIdentifier {
            isTop ? .rootContainer : Doc(path: GuestPath.parent(path)).identifier
        }

        var root: String { FilesFS.container.path }

        init(path: String) {
            self.path = GuestPath.normalize(path)
        }

        func child(_ name: String) -> Doc {
            Doc(path: GuestPath.child(path, name))
        }

        func resolve(followLast: Bool) throws -> String {
            try FilesFS.ensureContainer()
            guard let host = try GuestPath.resolve(
                root: root, guest: path, followLast: followLast, readLink: ProviderStorage.readLink
            ) else { throw NSFileProviderError(.noSuchItem) }
            return host
        }

        func directory() throws -> (DirHandle, String) {
            let host = try resolve(followLast: true)
            return (try DirHandle.open(root: root, path: host), host)
        }

        func entry() throws -> (DirHandle, String, String) {
            guard !isTop else { throw NSFileProviderError(.noSuchItem) }
            let host = try resolve(followLast: false)
            let dir = try DirHandle.open(root: root, path: (host as NSString).deletingLastPathComponent)
            return (dir, (host as NSString).lastPathComponent, host)
        }

        func readable() throws -> String {
            let host = try resolve(followLast: true)
            guard ProviderStorage.within(root, host) else { throw NSFileProviderError(.noSuchItem) }
            return host
        }

        func checkChild(_ name: String, in _: String, trim: Bool = true) throws -> String {
            try ProviderStorage.checkName(name, trim: trim)
        }
    }
}

/// The installed Linux systems, as `IosRootfs` lays them out: directories
/// under `File Provider Storage/linux` in the App Group, each holding the
/// marker the app writes when it installs one.
///
/// Every access resolves paths with [GuestPath], so a link points where it
/// points for the guest, and neither a link nor a crafted identifier reaches
/// anything outside the system.
enum LinuxFS {
    /// `LinuxProfile.marker`: deleting it uninstalls the system.
    static let marker = ".installed"

    static let container = ProviderStorage.rootURL
        .appendingPathComponent("linux", isDirectory: true)

    static func ensureContainer() throws {
        if ProviderStorage.kind(container.path) == S_IFDIR { return }
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    }

    struct Doc {
        let system: String
        let path: String

        var isTop: Bool { path == "/" }

        var identifier: NSFileProviderItemIdentifier {
            NSFileProviderItemIdentifier(
                ProviderRoute.linux(system: system, path: path).rawIdentifier
            )
        }

        var parent: NSFileProviderItemIdentifier {
            isTop
                ? ProviderNode.linuxSectionIdentifier
                : Doc(system: system, path: GuestPath.parent(path)).identifier
        }

        var root: String { LinuxFS.container.appendingPathComponent(system).path }

        init(system: String, path: String) {
            self.system = system
            self.path = GuestPath.normalize(path)
        }

        func child(_ name: String) -> Doc {
            Doc(system: system, path: GuestPath.child(path, name))
        }

        /// The host path, free of links but, unless [followLast], the last
        /// component; `noSuchItem` for a lookup that loops or lands on the
        /// marker, however it was reached.
        func resolve(followLast: Bool) throws -> String {
            guard let host = try GuestPath.resolve(
                root: root, guest: path, followLast: followLast, readLink: ProviderStorage.readLink
            ) else { throw NSFileProviderError(.noSuchItem) }
            if host == root + "/" + LinuxFS.marker { throw NSFileProviderError(.noSuchItem) }
            return host
        }

        /// The directory [self] names, held open, and its host path.
        func directory() throws -> (DirHandle, String) {
            let host = try resolve(followLast: true)
            return (try DirHandle.open(root: root, path: host), host)
        }

        /// The directory holding the entry [self] names itself — a link, not
        /// what it points to — held open, the entry's name, and its host path.
        func entry() throws -> (DirHandle, String, String) {
            guard !isTop else { throw NSFileProviderError(.noSuchItem) }
            let host = try resolve(followLast: false)
            let dir = try DirHandle.open(root: root, path: (host as NSString).deletingLastPathComponent)
            return (dir, (host as NSString).lastPathComponent, host)
        }

        /// The host path the Files app reads, through every link — checked by
        /// the kernel too, as late as it can be here. The Files app opens it by
        /// path, so a swap after this is not guarded against; it can only make
        /// it read, never write, outside.
        func readable() throws -> String {
            let host = try resolve(followLast: true)
            guard ProviderStorage.within(root, host) else { throw NSFileProviderError(.noSuchItem) }
            return host
        }

        /// [name] as a new entry in the directory at [host]; the marker's name
        /// is not one at a system's top, however that was reached.
        func checkChild(_ name: String, in host: String, trim: Bool = true) throws -> String {
            let name = try ProviderStorage.checkName(name, trim: trim)
            if host == root, name == LinuxFS.marker { throw CocoaError(.fileWriteInvalidFileName) }
            return name
        }
    }

    /// The installed systems: directories carrying the marker.
    static func systems() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: container.path)) ?? []
        return names.filter(isSystem).sorted()
    }

    static func isSystem(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { return false }
        let dir = container.appendingPathComponent(name).path
        return ProviderStorage.kind(dir) == S_IFDIR
            && ProviderStorage.kind(dir + "/" + marker) == S_IFREG
    }

    /// The label the user gave it: the marker's third line.
    static func label(_ system: String) -> String {
        let url = container.appendingPathComponent(system).appendingPathComponent(marker)
        let lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count >= 3 {
            let label = lines[2].trimmingCharacters(in: .whitespaces)
            if !label.isEmpty { return label }
        }
        return system
    }
}

/// Unified target for a filesystem entry inside either `Files/` or a Linux
/// system under `Linux/`.
enum ProviderTarget {
    case files(FilesFS.Doc)
    case linux(LinuxFS.Doc)

    var isTop: Bool {
        switch self {
        case .files(let doc): return doc.isTop
        case .linux(let doc): return doc.isTop
        }
    }

    var identifier: NSFileProviderItemIdentifier {
        switch self {
        case .files(let doc): return doc.identifier
        case .linux(let doc): return doc.identifier
        }
    }

    var parentIdentifier: NSFileProviderItemIdentifier {
        switch self {
        case .files(let doc): return doc.parent
        case .linux(let doc): return doc.parent
        }
    }

    var displayName: String {
        switch self {
        case .files(let doc): return doc.isTop ? "Files" : GuestPath.name(doc.path)
        case .linux(let doc): return doc.isTop ? LinuxFS.label(doc.system) : GuestPath.name(doc.path)
        }
    }

    var name: String {
        switch self {
        case .files(let doc): return GuestPath.name(doc.path)
        case .linux(let doc): return GuestPath.name(doc.path)
        }
    }

    var parentTarget: ProviderTarget? {
        switch self {
        case .files(let doc):
            return doc.isTop ? nil : .files(FilesFS.Doc(path: GuestPath.parent(doc.path)))
        case .linux(let doc):
            return doc.isTop ? nil : .linux(LinuxFS.Doc(system: doc.system, path: GuestPath.parent(doc.path)))
        }
    }

    func sameTree(as other: ProviderTarget) -> Bool {
        switch (self, other) {
        case (.files, .files): return true
        case (.linux(let a), .linux(let b)): return a.system == b.system
        default: return false
        }
    }

    func child(_ name: String) -> ProviderTarget {
        switch self {
        case .files(let doc): return .files(doc.child(name))
        case .linux(let doc): return .linux(doc.child(name))
        }
    }

    func resolve(followLast: Bool) throws -> String {
        switch self {
        case .files(let doc): return try doc.resolve(followLast: followLast)
        case .linux(let doc): return try doc.resolve(followLast: followLast)
        }
    }

    func directory() throws -> (DirHandle, String) {
        switch self {
        case .files(let doc): return try doc.directory()
        case .linux(let doc): return try doc.directory()
        }
    }

    func entry() throws -> (DirHandle, String, String) {
        switch self {
        case .files(let doc): return try doc.entry()
        case .linux(let doc): return try doc.entry()
        }
    }

    func readable() throws -> String {
        switch self {
        case .files(let doc): return try doc.readable()
        case .linux(let doc): return try doc.readable()
        }
    }

    func checkChild(_ name: String, in host: String, trim: Bool = true) throws -> String {
        switch self {
        case .files(let doc): return try doc.checkChild(name, in: host, trim: trim)
        case .linux(let doc): return try doc.checkChild(name, in: host, trim: trim)
        }
    }
}

/// Top-level router for any `NSFileProviderItemIdentifier` handled by this
/// extension.
enum ProviderNode {
    static let filesSectionIdentifier = NSFileProviderItemIdentifier(ProviderRoute.filesRootRaw)
    static let linuxSectionIdentifier = NSFileProviderItemIdentifier(ProviderRoute.linuxSectionRaw)

    case root
    case linuxSection
    /// `legacyIdentifier` is non-nil only when the caller passed a previously
    /// issued `<system>:<path>` identifier so `item(for:)` can echo the same
    /// identifier required by `NSFileProviderExtension`.
    case target(ProviderTarget, legacyIdentifier: NSFileProviderItemIdentifier? = nil)

    init(_ identifier: NSFileProviderItemIdentifier) throws {
        if identifier == .rootContainer {
            self = .root
            return
        }
        guard let parsed = ProviderRoute.parseCompatible(identifier.rawValue) else {
            throw NSFileProviderError(.noSuchItem)
        }
        switch parsed.route {
        case .files(let path):
            self = .target(.files(FilesFS.Doc(path: path)))
        case .linuxSection:
            self = .linuxSection
        case .linux(let system, let path):
            guard LinuxFS.isSystem(system) else {
                throw NSFileProviderError(.noSuchItem)
            }
            self = .target(
                .linux(LinuxFS.Doc(system: system, path: path)),
                legacyIdentifier: parsed.isLegacy ? identifier : nil
            )
        }
    }

    static func target(_ identifier: NSFileProviderItemIdentifier) throws -> ProviderTarget {
        guard case .target(let target, _) = try ProviderNode(identifier) else {
            throw NSFileProviderError(.noSuchItem)
        }
        return target
    }
}
