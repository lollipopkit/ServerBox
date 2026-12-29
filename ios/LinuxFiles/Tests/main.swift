import Foundation

// `GuestPath` and `DirHandle` against a real tree of links, as Android's
// `GuestPathTest` does: the links out of it are the point. Run by `run.sh`.

let fm = FileManager.default
let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("linuxfiles-\(getpid())")
let root = tmp.appendingPathComponent("rootfs").path
let outside = tmp.appendingPathComponent("outside").path
var failures = 0

func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok {
        failures += 1
        print("FAIL line \(line): \(what)")
    }
}

func eq(_ a: String?, _ b: String?, line: Int = #line) {
    check(a == b, "\(String(describing: a)) != \(String(describing: b))", line: line)
}

func readLink(_ path: String) -> String? {
    var st = stat()
    guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFLNK else { return nil }
    return try? fm.destinationOfSymbolicLink(atPath: path)
}

func resolve(_ guest: String, followLast: Bool = true) -> String? {
    GuestPath.resolve(root: real, guest: guest, followLast: followLast, readLink: readLink)
}

try fm.createDirectory(atPath: root + "/usr/bin", withIntermediateDirectories: true)
try fm.createDirectory(atPath: root + "/etc/alternatives", withIntermediateDirectories: true)
try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
let real = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
fm.createFile(atPath: root + "/usr/bin/mawk", contents: Data([1]))
fm.createFile(atPath: outside + "/secret", contents: Data([2]))
try fm.createSymbolicLink(atPath: root + "/bin", withDestinationPath: "usr/bin")
try fm.createSymbolicLink(atPath: root + "/etc/alternatives/awk", withDestinationPath: "/usr/bin/mawk")
try fm.createSymbolicLink(atPath: root + "/escape", withDestinationPath: "../../../../..")
try fm.createSymbolicLink(atPath: root + "/host", withDestinationPath: outside)
try fm.createSymbolicLink(atPath: root + "/loop", withDestinationPath: "loop")
try fm.createSymbolicLink(atPath: root + "/dangling", withDestinationPath: "/nowhere")
defer { _ = try? DirHandle.open(root: tmp.path, path: tmp.path).remove("rootfs") }

// GuestPath
eq(resolve("/"), real)
eq(resolve("/bin/mawk"), real + "/usr/bin/mawk")
eq(resolve("/etc/alternatives/awk"), real + "/usr/bin/mawk")
eq(resolve("/etc/alternatives/awk", followLast: false), real + "/etc/alternatives/awk")
eq(resolve("/escape/usr"), real + "/usr")
eq(resolve("/../../usr/bin"), real + "/usr/bin")
eq(resolve("/host"), real + outside)
eq(resolve("/loop"), nil)
eq(resolve("/dangling"), real + "/nowhere")
eq(GuestPath.normalize("a//b/./c/../d"), "/a/b/d")
eq(GuestPath.normalize("/../x"), "/x")
eq(GuestPath.parent("/a/b"), "/a")
eq(GuestPath.parent("/"), "/")
eq(GuestPath.child("/", "x"), "/x")
eq(GuestPath.child("/a", ".."), "/")
eq(GuestPath.name("/a/b"), "b")

// DirHandle: a link where a directory was checked is refused, not followed.
check((try? DirHandle.open(root: real, path: real + "/usr/bin")) != nil, "opens a plain directory")
check((try? DirHandle.open(root: real, path: real + "/host")) == nil, "follows a link out")
check((try? DirHandle.open(root: real, path: real + "/bin")) == nil, "follows a link in")
check((try? DirHandle.open(root: real, path: outside)) == nil, "opens outside the root")

// Removing a tree holding a link out removes the link, never what it names.
let top = try DirHandle.open(root: real, path: real)
try top.makeDirectory("tree")
let tree = try top.open("tree")
try tree.makeDirectory("sub")
try fm.createSymbolicLink(atPath: real + "/tree/sub/out", withDestinationPath: outside)
try top.copy("tree", to: top, as: "copy")
eq(readLink(real + "/copy/sub/out"), outside)
try top.remove("tree")
try top.remove("copy")
check(top.kind("tree") == nil && top.kind("copy") == nil, "trees removed")
check(fm.fileExists(atPath: outside + "/secret"), "removed through a link")

// A copy keeps permission bits: they are the guest's.
func mode(_ path: String) -> mode_t {
    var st = stat()
    return lstat(path, &st) == 0 ? st.st_mode & 0o7777 : 0
}
try top.makeDirectory("modes")
fm.createFile(atPath: real + "/modes/run", contents: Data([1]))
chmod(real + "/modes/run", 0o750)
chmod(real + "/modes", 0o711)
try top.copy("modes", to: top, as: "modes2")
eq(String(mode(real + "/modes2/run"), radix: 8), "750")
eq(String(mode(real + "/modes2"), radix: 8), "711")
try top.remove("modes")
try top.remove("modes2")

// A copy that fails partway leaves nothing behind, in staging or at the
// destination; one that succeeds is published whole.
try top.makeDirectory("staging")
let staging = try top.open("staging")
try top.makeDirectory("mixed")
fm.createFile(atPath: real + "/mixed/a", contents: Data([1]))
check(mkfifo(real + "/mixed/fifo", 0o644) == 0, "mkfifo")
check((try? top.publish("partial", staging: staging) { try top.copy("mixed", to: $0, as: $1) }) == nil,
      "copied a fifo")
check(top.kind("partial") == nil, "partial copy published")
eq(try staging.names().joined(), "")
try top.remove("mixed")
fm.createFile(atPath: real + "/one", contents: Data([1]))
try top.publish("two", staging: staging) { try top.copy("one", to: $0, as: $1) }
check(fm.contents(atPath: real + "/two") == Data([1]), "published copy")
eq(try staging.names().joined(), "")
// Publishing never replaces what is there, and keeps it.
check((try? top.publish("two", staging: staging) { try top.copy("one", to: $0, as: $1) }) == nil,
      "published over a file")
check(fm.contents(atPath: real + "/two") == Data([1]), "publish changed the target")
eq(try staging.names().joined(), "")

// A read-only tree, as a finished part of a copy leaves it, is removable.
try top.makeDirectory("ro")
try top.open("ro").makeDirectory("inner")
fm.createFile(atPath: real + "/ro/inner/f", contents: Data([1]))
chmod(real + "/ro/inner", 0o555)
chmod(real + "/ro", 0o500)
try top.remove("ro")
check(top.kind("ro") == nil, "read-only tree removed")

// A rename never replaces what is there.
fm.createFile(atPath: real + "/a", contents: Data([1]))
fm.createFile(atPath: real + "/b", contents: Data([2]))
check((try? top.rename("a", to: top, as: "b")) == nil, "rename replaced a file")
check(fm.contents(atPath: real + "/b") == Data([2]), "rename changed the target")

// Cross-tree copy with `allowSymlinks: false` refuses guest symlinks.
try top.makeDirectory("link-src")
try fm.createSymbolicLink(atPath: real + "/link-src/abs", withDestinationPath: "/usr/bin/mawk")
check((try? top.copy("link-src", to: top, as: "link-dst", allowSymlinks: false)) == nil,
      "copied symlink when allowSymlinks is false")
try? top.remove("link-src")
try? top.remove("link-dst")

// ProviderRoute: identifier encoding, decoding, and host-path mapping.
eq(ProviderRoute.files(path: "/").rawIdentifier, "files:/")
eq(ProviderRoute.files(path: "srv-1//a/../b.txt").rawIdentifier, "files:/srv-1/b.txt")
eq(ProviderRoute.linuxSection.rawIdentifier, "linux:")
eq(ProviderRoute.linux(system: "alpine", path: "/").rawIdentifier, "linux:alpine:/")
eq(ProviderRoute.linux(system: "alpine", path: "/etc/hosts").rawIdentifier, "linux:alpine:/etc/hosts")

check(ProviderRoute.parse("files:/") == .files(path: "/"), "parse files root")
check(ProviderRoute.parse("files:/a/b") == .files(path: "/a/b"), "parse files child")
check(ProviderRoute.parse("files:/../a") == .files(path: "/a"), "parse files clamped")
check(ProviderRoute.parse("files:relative") == nil, "reject non-absolute files route")
check(ProviderRoute.parse("files:") == nil, "reject empty files route")
check(ProviderRoute.parse("linux:") == .linuxSection, "parse linux section")
check(ProviderRoute.parse("linux:alpine:/") == .linux(system: "alpine", path: "/"), "parse linux root")
check(ProviderRoute.parse("linux:alpine:/etc/hosts") == .linux(system: "alpine", path: "/etc/hosts"), "parse linux child")
check(ProviderRoute.parse("linux:alpine:") == nil, "reject empty linux path")
check(ProviderRoute.parse("linux:alpine:relative") == nil, "reject non-absolute linux path")
check(ProviderRoute.parse("linux:missing-colon") == nil, "reject malformed linux route")
check(ProviderRoute.parse("linux::/etc") == nil, "reject empty linux system")
check(ProviderRoute.parse("alpine:/etc/hosts") == nil, "canonical parse rejects legacy unprefixed linux route")
check(ProviderRoute.parse(":/etc") == nil, "reject empty system")
check(ProviderRoute.parse("nonsense") == nil, "reject plain string")

// Legacy compatibility: previously issued `<system>:<path>` identifiers remain
// resolvable while canonical identifiers report `isLegacy == false`.
if let compat = ProviderRoute.parseCompatible("alpine:/etc/hosts") {
    check(compat.route == .linux(system: "alpine", path: "/etc/hosts") && compat.isLegacy,
          "parseCompatible resolves legacy linux child")
} else {
    check(false, "parseCompatible failed on legacy linux child")
}
if let compatRoot = ProviderRoute.parseCompatible("alpine:/") {
    check(compatRoot.route == .linux(system: "alpine", path: "/") && compatRoot.isLegacy,
          "parseCompatible resolves legacy linux root")
} else {
    check(false, "parseCompatible failed on legacy linux root")
}
if let compatCanonical = ProviderRoute.parseCompatible("linux:alpine:/etc/hosts") {
    check(compatCanonical.route == .linux(system: "alpine", path: "/etc/hosts") && !compatCanonical.isLegacy,
          "parseCompatible keeps canonical linux non-legacy")
} else {
    check(false, "parseCompatible failed on canonical linux")
}
check(ProviderRoute.parseCompatible("alpine:relative") == nil, "parseCompatible rejects relative legacy path")
check(ProviderRoute.parseCompatible("files:relative") == nil, "parseCompatible rejects malformed files route")
check(ProviderRoute.parseCompatible("linux:alpine:relative") == nil, "parseCompatible rejects malformed linux route")

let groupBase = "/private/var/mobile/Containers/Shared/AppGroup/TEST-UUID/File Provider Storage"
let filesBase = groupBase + "/files"
let linuxBase = groupBase + "/linux"
let installed: (String) -> Bool = { $0 == "alpine" || $0 == "ubuntu" }

check(
    ProviderRoute.fromHostPath(filesBase, filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed)
        == .files(path: "/"),
    "map files root"
)
check(
    ProviderRoute.fromHostPath(
        "/var/mobile/Containers/Shared/AppGroup/TEST-UUID/File Provider Storage/files/",
        filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed
    ) == .files(path: "/"),
    "map unprefixed files root with trailing slash"
)
check(
    ProviderRoute.fromHostPath(
        filesBase + "/srv-1/log.txt",
        filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed
    ) == .files(path: "/srv-1/log.txt"),
    "map files child"
)
check(
    ProviderRoute.fromHostPath(
        filesBase + "/../linux/alpine",
        filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed
    ) == .linux(system: "alpine", path: "/"),
    "collapse .. before prefix matching"
)
check(
    ProviderRoute.fromHostPath(
        groupBase + "/files_other/a.txt",
        filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed
    ) == nil,
    "do not match sibling prefix of files"
)
check(
    ProviderRoute.fromHostPath(linuxBase, filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed)
        == .linuxSection,
    "map linux section root"
)
check(
    ProviderRoute.fromHostPath(
        linuxBase + "/alpine",
        filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed
    ) == .linux(system: "alpine", path: "/"),
    "map linux system root"
)
check(
    ProviderRoute.fromHostPath(
        linuxBase + "/alpine/.installed",
        filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed
    ) == nil,
    "reject linux .installed marker"
)
check(
    ProviderRoute.fromHostPath(
        "/var/mobile/Containers/Shared/AppGroup/TEST-UUID/File Provider Storage/linux/ubuntu/etc/hosts",
        filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed
    ) == .linux(system: "ubuntu", path: "/etc/hosts"),
    "map linux system child without /private"
)
check(
    ProviderRoute.fromHostPath(
        linuxBase + "/.staging/tmp",
        filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed
    ) == nil,
    "reject staging under linux"
)
check(
    ProviderRoute.fromHostPath(
        groupBase + "/.staging/tmp",
        filesRoot: filesBase, linuxRoot: linuxBase, isSystem: installed
    ) == nil,
    "reject top-level staging"
)

print(failures == 0 ? "ok" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
