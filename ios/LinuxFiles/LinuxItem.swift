import FileProvider
import UniformTypeIdentifiers

/// The provider's top container: exposes two fixed folders (`Files` and `Linux`).
final class RootItem: NSObject, NSFileProviderItem {
    let itemIdentifier = NSFileProviderItemIdentifier.rootContainer
    let parentItemIdentifier = NSFileProviderItemIdentifier.rootContainer
    let filename = "ServerBox"
    let contentType = UTType.folder
    let capabilities: NSFileProviderItemCapabilities = [.allowsReading, .allowsContentEnumerating]
}

/// Virtual top-level container listing installed Linux systems.
final class LinuxSectionItem: NSObject, NSFileProviderItem {
    let itemIdentifier = ProviderNode.linuxSectionIdentifier
    let parentItemIdentifier = NSFileProviderItemIdentifier.rootContainer
    let filename = "Linux"
    let contentType = UTType.folder
    let capabilities: NSFileProviderItemCapabilities = [.allowsReading, .allowsContentEnumerating]
}

/// A file or directory inside `Files/` or an installed Linux system. What a
/// link points to is what is shown, so `/bin` opens as a directory; a dangling
/// link is still listed, as a file to delete.
final class LinuxItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let capabilities: NSFileProviderItemCapabilities
    let documentSize: NSNumber?
    let contentModificationDate: Date?
    let creationDate: Date?

    init(
        _ target: ProviderTarget,
        identifierOverride: NSFileProviderItemIdentifier? = nil
    ) throws {
        let entry = try target.resolve(followLast: false)
        guard let entryKind = ProviderStorage.kind(entry) else {
            throw NSFileProviderError(.noSuchItem)
        }
        let host = entryKind == S_IFLNK
            ? try target.resolve(followLast: true)
            : entry
        let kind = entryKind == S_IFLNK ? ProviderStorage.kind(host) : entryKind
        // A FIFO, a socket or a device node would block or mislead whoever
        // opens it; a dangling link (`entryKind == S_IFLNK`, `kind == nil`) is
        // still listed, as a file to delete.
        if let kind, kind != S_IFREG, kind != S_IFDIR { throw NSFileProviderError(.noSuchItem) }
        let attrs = try? FileManager.default.attributesOfItem(atPath: host)
        let isDir = kind == S_IFDIR
        let isTop = target.isTop

        itemIdentifier = identifierOverride ?? target.identifier
        parentItemIdentifier = target.parentIdentifier
        filename = target.displayName
        contentType = isDir
            ? .folder
            : UTType(filenameExtension: (filename as NSString).pathExtension) ?? .data
        documentSize = isDir ? nil : attrs?[.size] as? NSNumber
        contentModificationDate = attrs?[.modificationDate] as? Date
        creationDate = attrs?[.creationDate] as? Date

        var caps: NSFileProviderItemCapabilities = [.allowsReading]
        let writable = access(host, W_OK) == 0
        if isDir {
            caps.insert(.allowsContentEnumerating)
            if writable { caps.insert(.allowsAddingSubItems) }
        } else if writable {
            caps.insert(.allowsWriting)
        }
        if !isTop, access((entry as NSString).deletingLastPathComponent, W_OK) == 0 {
            caps.formUnion([.allowsRenaming, .allowsReparenting, .allowsDeleting])
        }
        capabilities = caps
    }
}
