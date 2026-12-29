import FileProvider
import UniformTypeIdentifiers

/// Unified `ServerBox` location in the iOS Files app (#2428), served in place
/// from the App Group's `File Provider Storage`:
/// - `Files/` -> `File Provider Storage/files` (local files root `Paths.file`)
/// - `Linux/` -> `File Provider Storage/linux` (installed Linux rootfs trees)
///
/// Nothing is copied on read, and what the app or guest writes is what the
/// Files app opens. Every mutation goes through [DirHandle] (`openat`/`*at`,
/// `O_NOFOLLOW`) so symlinks cannot escape their root.
final class FileProviderExtension: NSFileProviderExtension {
    override func item(for identifier: NSFileProviderItemIdentifier) throws -> NSFileProviderItem {
        switch try ProviderNode(identifier) {
        case .root: return RootItem()
        case .linuxSection: return LinuxSectionItem()
        case .target(let target, let legacyIdentifier):
            return try LinuxItem(target, identifierOverride: legacyIdentifier)
        }
    }

    /// Where the item's bytes live: through any link, since a link opened as a
    /// host path would be resolved against the device's `/`.
    override func urlForItem(withPersistentIdentifier identifier: NSFileProviderItemIdentifier) -> URL? {
        guard let node = try? ProviderNode(identifier) else { return nil }
        switch node {
        case .root:
            return nil
        case .linuxSection:
            try? LinuxFS.ensureContainer()
            return ProviderStorage.kind(LinuxFS.container.path) == S_IFDIR
                ? LinuxFS.container
                : nil
        case .target(let target, _):
            guard let host = try? target.readable() else { return nil }
            return URL(fileURLWithPath: host)
        }
    }

    override func persistentIdentifierForItem(at url: URL) -> NSFileProviderItemIdentifier? {
        guard let route = ProviderRoute.fromHostPath(
            url.standardizedFileURL.path,
            filesRoot: FilesFS.container.standardizedFileURL.path,
            linuxRoot: LinuxFS.container.standardizedFileURL.path,
            isSystem: LinuxFS.isSystem
        ) else { return nil }
        return NSFileProviderItemIdentifier(route.rawIdentifier)
    }

    // In place: the file is always there, so nothing is downloaded, and a
    // copy the system stops needing is the user's file, never to be removed.

    override func providePlaceholder(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        completionHandler(nil)
    }

    override func startProvidingItem(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        // Validate ownership and sandbox boundaries via the provider route so
        // symlinks, `.installed`, and `.staging` cannot slip through `lstat`.
        guard let id = persistentIdentifierForItem(at: url),
              let node = try? ProviderNode(id)
        else {
            completionHandler(NSFileProviderError(.noSuchItem))
            return
        }
        switch node {
        case .root:
            completionHandler(NSFileProviderError(.noSuchItem))
        case .linuxSection:
            try? LinuxFS.ensureContainer()
            let ok = ProviderStorage.kind(LinuxFS.container.path) == S_IFDIR
                && ProviderStorage.within(LinuxFS.container.path, url.path)
            completionHandler(ok ? nil : NSFileProviderError(.noSuchItem))
        case .target(let target, _):
            // Only what can be read through: a FIFO would block its reader.
            guard let host = try? target.readable(),
                  let kind = ProviderStorage.kind(host),
                  kind == S_IFREG || kind == S_IFDIR
            else {
                completionHandler(NSFileProviderError(.noSuchItem))
                return
            }
            completionHandler(nil)
        }
    }

    override func itemChanged(at url: URL) {}

    override func stopProvidingItem(at url: URL) {}

    override func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .workingSet {
            return ListingEnumerator.empty()
        }
        switch try ProviderNode(containerItemIdentifier) {
        case .root: return ListingEnumerator.sections()
        case .linuxSection: return ListingEnumerator.systems()
        case .target(let target, _): return ListingEnumerator.children(of: target)
        }
    }

    // MARK: - Actions

    override func createDirectory(
        withName directoryName: String,
        inParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) {
        run(completionHandler) {
            let parent = try ProviderNode.target(parentItemIdentifier)
            let (dir, host) = try parent.directory()
            let name = try parent.checkChild(directoryName, in: host)
            if dir.kind(name) != nil { throw NSFileProviderError(.filenameCollision) }
            try dir.makeDirectory(name)
            return try LinuxItem(parent.child(name))
        }
    }

    override func importDocument(
        at fileURL: URL,
        toParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) {
        run(completionHandler) {
            let parent = try ProviderNode.target(parentItemIdentifier)
            let (dir, host) = try parent.directory()
            let scoped = fileURL.startAccessingSecurityScopedResource()
            defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
            let name = ProviderStorage.freeName(
                in: dir,
                try parent.checkChild(fileURL.lastPathComponent, in: host)
            )
            try dir.publish(name, staging: try ProviderStorage.staging()) {
                try $0.importItem(fileURL, as: $1)
            }
            return try LinuxItem(parent.child(name))
        }
    }

    override func renameItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        toName itemName: String,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) {
        run(completionHandler) {
            let target = try ProviderNode.target(itemIdentifier)
            guard let parent = target.parentTarget else {
                throw NSFileProviderError(.noSuchItem)
            }
            return try move(target, into: parent, as: itemName)
        }
    }

    override func reparentItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        toParentItemWithIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
        newName: String?,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) {
        run(completionHandler) {
            let target = try ProviderNode.target(itemIdentifier)
            guard !target.isTop else { throw NSFileProviderError(.noSuchItem) }
            let parent = try ProviderNode.target(parentItemIdentifier)
            return try move(
                target,
                into: parent,
                as: newName ?? target.name,
                trimName: newName != nil
            )
        }
    }

    override func deleteItem(
        withIdentifier itemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping (Error?) -> Void
    ) {
        do {
            let (dir, name, _) = try ProviderNode.target(itemIdentifier).entry()
            try dir.remove(name)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }

    // MARK: - Helpers

    /// Moves the entry [target] names itself — a link stays a link — to [newName]
    /// in [parent]. Between two trees (`Files` <-> `Linux`, or two Linux systems)
    /// copies atomically via staging and then removes the original.
    private func move(
        _ target: ProviderTarget,
        into parent: ProviderTarget,
        as newName: String,
        trimName: Bool = true
    ) throws -> NSFileProviderItem {
        let (from, entry, fromHost) = try target.entry()
        let (into, intoHost) = try parent.directory()
        let name = try parent.checkChild(newName, in: intoHost, trim: trimName)
        // Not into itself: `mv a a/b` would detach the tree.
        let toHost = intoHost + "/" + name
        if target.sameTree(as: parent), toHost == fromHost {
            return try LinuxItem(target)
        }
        guard toHost != fromHost, !toHost.hasPrefix(fromHost + "/") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if target.sameTree(as: parent) {
            try from.rename(entry, to: into, as: name)
        } else {
            // Never copy raw Linux guest symlinks into `Files/`, where the main
            // app reads files via host `dart:io` without `GuestPath` clamping.
            let allowSymlinks: Bool
            if case .files = parent {
                allowSymlinks = false
            } else {
                allowSymlinks = true
            }
            try into.publish(name, staging: try ProviderStorage.staging()) {
                try from.copy(entry, to: $0, as: $1, allowSymlinks: allowSymlinks)
            }
            try from.remove(entry)
        }
        return try LinuxItem(parent.child(name))
    }

    private func run(
        _ completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void,
        _ body: () throws -> NSFileProviderItem
    ) {
        do {
            completionHandler(try body(), nil)
        } catch {
            completionHandler(nil, error)
        }
    }
}
