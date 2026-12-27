import Darwin
import Foundation

public struct DownloadDestination: Codable, Sendable, Equatable {
    public let folder: URL
    public let bookmark: Data?
    private let volumeID: String?

    public init(folder: URL, bookmark: Data? = nil) {
        self.folder = folder.standardizedFileURL
        self.bookmark = bookmark
        volumeID = try? self.folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    public func resolve() throws -> URL {
        guard folder.isFileURL else { throw FetchrError.destination }
        let destination: URL
        if let bookmark {
            var stale = false
            guard let resolved = try? URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                relativeTo: nil, bookmarkDataIsStale: &stale
            ), !stale else { throw FetchrError.destination }
            destination = resolved
        } else {
            destination = folder
        }
        if let volumeID, (try? destination.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) != volumeID {
            throw FetchrError.destination
        }
        return destination
    }
}

public struct FileIdentity: Codable, Sendable, Equatable {
    let device: Int32
    let inode: UInt64
    public let bytes: Int64
    let birthSeconds: Int
    let modifiedSeconds: Int
    let modifiedNS: Int

    init?(_ stat: stat) {
        guard stat.st_mode & S_IFMT == S_IFREG, stat.st_size > 0, stat.st_nlink == 1 else { return nil }
        device = stat.st_dev
        inode = stat.st_ino
        bytes = stat.st_size
        birthSeconds = stat.st_birthtimespec.tv_sec
        modifiedSeconds = stat.st_mtimespec.tv_sec
        modifiedNS = stat.st_mtimespec.tv_nsec
    }
}

public struct PublishEntry: Codable, Sendable, Equatable {
    public let staged: String
    public var name: String
    public let identity: FileIdentity
}

public struct PublishIntent: Codable, Sendable, Equatable {
    public let directory: URL
    public var entries: [PublishEntry]
}

public struct StagedFiles: Sendable {
    public let destination: URL
    public let directory: URL

    public init(destination: URL, stagingID: UUID, minimumBytes: Int64? = nil) throws {
        guard destination.isFileURL else { throw FetchrError.destination }
        let destination = destination.standardizedFileURL
        let directory = destination.appendingPathComponent(".fetchr-\(stagingID.uuidString.lowercased())", isDirectory: true)
        let folder = try Self.openDirectory(destination)
        defer { close(folder) }
        if let minimumBytes,
           let capacity = try? destination.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(capacity) < minimumBytes { throw FetchrError.space }
        if mkdirat(folder, directory.lastPathComponent, 0o700) != 0, errno != EEXIST {
            throw errno == ENOSPC ? FetchrError.space : FetchrError.destination
        }
        let stage = try Self.openDirectory(directory)
        defer { close(stage) }
        var info = stat()
        guard fstat(stage, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw FetchrError.unsafeOutput }
        self.destination = destination
        self.directory = directory
    }

    public func leafDirectory(_ leaf: String) throws -> URL {
        guard ["v", "a", "extras"].contains(leaf) else { throw FetchrError.unsafeOutput }
        let fd = try Self.openDirectory(directory)
        defer { close(fd) }
        if mkdirat(fd, leaf, 0o700) != 0, errno != EEXIST { throw FetchrError.destination }
        let nested = directory.appendingPathComponent(leaf, isDirectory: true)
        let child = try Self.openDirectory(nested)
        close(child)
        return nested
    }

    public static func checkCandidate(_ path: String, in directory: URL, stem: String) throws -> URL {
        let url = URL(fileURLWithPath: path)
        guard url.path == url.standardizedFileURL.path, url.deletingLastPathComponent().path == directory.path,
              Self.safeLeaf(url.lastPathComponent), url.deletingPathExtension().lastPathComponent == stem,
              MediaFormat.safeID(url.pathExtension), url.pathExtension.count <= 10,
              try identity(at: url) != nil else { throw FetchrError.unsafeOutput }
        return url
    }

    public func prepare(_ file: URL, name: String, addition: String = "") throws -> PublishEntry {
        let parent = file.deletingLastPathComponent()
        let relative: String
        if parent.path == directory.path {
            relative = file.lastPathComponent
        } else if parent.deletingLastPathComponent().path == directory.path,
                  ["a", "v", "extras"].contains(parent.lastPathComponent) {
            relative = parent.lastPathComponent + "/" + file.lastPathComponent
        } else {
            throw FetchrError.unsafeOutput
        }
        guard Self.safeLeaf(file.lastPathComponent), MediaFormat.safeID(file.pathExtension),
              addition.isEmpty || MediaFormat.safeID(addition),
              let identity = try Self.identity(at: file) else { throw FetchrError.unsafeOutput }
        return PublishEntry(staged: relative, name: Self.availableName(
            name, addition: addition, ext: file.pathExtension, in: destination
        ), identity: identity)
    }

    public static func commit(_ entry: PublishEntry, intent: PublishIntent) throws -> Bool {
        let target = intent.directory.appendingPathComponent(entry.name)
        guard safeLeaf(entry.name), let source = sourceFile(entry, in: intent) else { throw FetchrError.unsafeOutput }
        let sourceFD = try openDirectory(source.deletingLastPathComponent())
        defer { close(sourceFD) }
        let targetFD = try openDirectory(intent.directory)
        defer { close(targetFD) }
        var stat = Darwin.stat()
        let name = source.lastPathComponent
        if fstatat(sourceFD, name, &stat, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT, fstatat(targetFD, entry.name, &stat, AT_SYMLINK_NOFOLLOW) == 0,
               FileIdentity(stat) == entry.identity { return true }
            throw FetchrError.outputChanged
        }
        guard FileIdentity(stat) == entry.identity else { throw FetchrError.outputChanged }
        let result = renameatx_np(sourceFD, name, targetFD, target.lastPathComponent, UInt32(RENAME_EXCL))
        if result != 0 {
            if errno == EEXIST { return false }
            throw errno == ENOSPC ? FetchrError.space : FetchrError.destination
        }
        guard fstatat(targetFD, entry.name, &stat, AT_SYMLINK_NOFOLLOW) == 0,
              FileIdentity(stat) == entry.identity else { throw FetchrError.outputChanged }
        _ = fsync(targetFD)
        return true
    }

    public static func isPublished(_ entry: PublishEntry, intent: PublishIntent) -> Bool {
        guard safeLeaf(entry.name) else { return false }
        return (try? identity(at: intent.directory.appendingPathComponent(entry.name))) == entry.identity
    }

    public static func retryName(_ name: String, in destination: URL) -> String {
        let url = URL(fileURLWithPath: name, relativeTo: destination)
        return availableName(url.deletingPathExtension().lastPathComponent, ext: url.pathExtension, in: destination)
    }

    private static func sourceFile(_ entry: PublishEntry, in intent: PublishIntent) -> URL? {
        let parts = entry.staged.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 || parts.count == 3,
              parts.allSatisfy(safeLeaf), parts[0].hasPrefix(".fetchr-"),
              UUID(uuidString: String(parts[0].dropFirst(8))) != nil,
              parts.count == 2 || ["v", "a", "extras"].contains(parts[1]) else { return nil }
        return parts.reduce(intent.directory) { $0.appendingPathComponent($1) }
    }

    public static func entry(_ entry: PublishEntry, stage: StagedFiles) -> PublishEntry {
        PublishEntry(staged: stage.directory.lastPathComponent + "/" + entry.staged, name: entry.name, identity: entry.identity)
    }

    public static func identity(at file: URL) throws -> FileIdentity? {
        let fd = try openDirectory(file.deletingLastPathComponent())
        defer { close(fd) }
        var info = stat()
        guard fstatat(fd, file.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return FileIdentity(info)
    }

    public static func safeLeaf(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 240 &&
            !name.contains("/") && !name.contains("\0")
    }

    public static func cleanedName(_ title: String) -> String {
        let normalized = MediaItem.displayText(title).precomposedStringWithCanonicalMapping
        let allowed = normalized.map { "/\\:".contains($0) ? " " : $0 }
        let clean = String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        var short = ""
        for letter in clean {
            if short.utf8.count + String(letter).utf8.count > 160 { break }
            short.append(letter)
        }
        return short.isEmpty ? "Untitled media" : short
    }

    private static func availableName(_ title: String, addition: String = "", ext: String, in folder: URL) -> String {
        let stem = cleanedName(title)
        let suffix = addition.isEmpty ? "" : ".\(cleanedName(addition).prefix(32))"
        for n in 1...10_000 {
            let numbered = n == 1 ? stem : "\(stem) (\(n))"
            let name = "\(numbered)\(suffix).\(ext)"
            var info = stat()
            if lstat(folder.appendingPathComponent(name).path, &info) != 0 { return name }
        }
        return "\(stem) \(UUID().uuidString.prefix(8))\(suffix).\(ext)"
    }

    private static func openDirectory(_ path: URL) throws -> Int32 {
        guard path.isFileURL else { throw FetchrError.destination }
        // Traverse from root without following user-controlled intermediate symlinks.
        let canonicalSystemPath = path.path.hasPrefix("/var/") || path.path.hasPrefix("/tmp/")
            ? "/private" + path.path : path.path
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw FetchrError.destination }
        for piece in canonicalSystemPath.split(separator: "/") {
            let next = openat(fd, String(piece), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { throw FetchrError.destination }
            fd = next
        }
        return fd
    }

    public func clean() {
        // Remove only app-owned names. Leave any unrelated contents in place.
        let fm = FileManager.default
        let children = [directory, directory.appendingPathComponent("v"), directory.appendingPathComponent("a"),
                        directory.appendingPathComponent("extras")]
        for folder in children.reversed() {
            guard let fd = try? Self.openDirectory(folder) else { continue }
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where Self.safeLeaf(name) && (name.hasPrefix("media.") || name.hasPrefix("side.") || name.hasPrefix("result.")) {
                _ = unlinkat(fd, name, 0)
            }
            close(fd)
            _ = rmdir(folder.path)
        }
    }
}
