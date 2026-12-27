import Foundation

public enum ToolKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case downloader = "yt-dlp"
    case converter = "ffmpeg"
    case probe = "ffprobe"
    case javascript = "deno"

    public var id: Self { self }
    public var optional: Bool { self == .javascript }
    var minimum: [Int] {
        switch self {
        case .downloader: [2025, 11, 12]
        case .converter, .probe: [6, 0]
        case .javascript: [2, 3]
        }
    }
}

public struct ToolCheck: Sendable, Equatable {
    public let kind: ToolKind
    public let path: URL?
    public let version: String?
    public let issue: String?
    public var ready: Bool { path != nil && version != nil && issue == nil }
}

public struct Toolchain: Sendable {
    public let downloader: URL
    public let converter: URL
    public let probe: URL
    public let javascript: URL?
    public let encoders: Set<String>

    public init(downloader: URL, converter: URL, probe: URL, javascript: URL? = nil, encoders: Set<String>) {
        self.downloader = downloader
        self.converter = converter
        self.probe = probe
        self.javascript = javascript
        self.encoders = encoders
    }

    var searchPath: [String] {
        // yt-dlp's Homebrew launcher can use a package-local interpreter.
        var seen = Set<String>()
        return [downloader, converter, probe, javascript].compactMap { $0?.deletingLastPathComponent().path }
            .filter { seen.insert($0).inserted }
    }

    var downloaderOptions: [String] {
        var options = ["--ffmpeg-location", converter.deletingLastPathComponent().path,
                       "--socket-timeout", "12", "--no-cache-dir", "--no-js-runtimes",
                       "--no-remote-components"]
        if let javascript { options += ["--js-runtimes", "deno:\(javascript.path)"] }
        return options
    }
}

public struct ToolReport: Sendable {
    public let checks: [ToolCheck]
    public let toolchain: Toolchain?
}

public struct ToolDiscovery: Sendable {
    public let directories: [URL]

    public init(directories: [URL] = [
        URL(fileURLWithPath: "/opt/homebrew/bin"),
        URL(fileURLWithPath: "/usr/local/bin"),
        URL(fileURLWithPath: "/usr/bin")
    ]) {
        self.directories = directories
    }

    public func inspect(overrides: [ToolKind: URL] = [:]) async -> ToolReport {
        async let downloader = check(.downloader, override: overrides[.downloader])
        async let converter = check(.converter, override: overrides[.converter])
        async let javascript = check(.javascript, override: overrides[.javascript])
        let ffmpeg = await converter
        let paired = ffmpeg.path?.deletingLastPathComponent().appendingPathComponent("ffprobe")
        let probe = await check(.probe, override: overrides[.probe] ?? paired)
        let checks = await [downloader, converter, probe, javascript]
        guard checks.filter({ !$0.kind.optional }).allSatisfy(\.ready),
              let yt = checks[0].path, let ff = ffmpeg.path, let fp = probe.path else {
            return ToolReport(checks: checks, toolchain: nil)
        }
        let result = try? await ToolProcess.run(ff, ["-hide_banner", "-encoders"], timeout: .seconds(6), outputLimit: 512_000)
        let table = result.flatMap { $0.status == 0 ? String(data: $0.output, encoding: .utf8) : nil } ?? ""
        let encoders = Set(table.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count > 2, columns[0].count == 6, columns[1] != "=" else { return nil }
            return String(columns[1])
        })
        return ToolReport(checks: checks, toolchain: Toolchain(
            downloader: yt, converter: ff, probe: fp,
            javascript: checks[3].ready ? checks[3].path : nil, encoders: encoders
        ))
    }

    private func check(_ kind: ToolKind, override: URL?) async -> ToolCheck {
        let candidates = override.map { [$0] } ?? directories.map { $0.appendingPathComponent(kind.rawValue) }
        var firstIssue: ToolCheck?
        for candidate in candidates {
            let canonical = candidate.resolvingSymlinksInPath()
            guard candidate.isFileURL,
                  FileManager.default.isExecutableFile(atPath: canonical.path),
                  (try? canonical.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                if override != nil {
                    return ToolCheck(kind: kind, path: candidate, version: nil, issue: "The selected executable is missing or unreadable.")
                }
                continue
            }
            let args = switch kind {
            case .downloader: ["--ignore-config", "--no-plugin-dirs", "--version"]
            case .converter, .probe: ["-version"]
            case .javascript: ["--version"]
            }
            let result = try? await ToolProcess.run(
                canonical, args, path: [candidate.deletingLastPathComponent().path],
                timeout: .seconds(6), outputLimit: 65_536
            )
            let line = result.flatMap { $0.status == 0 ? String(data: $0.output, encoding: .utf8)?.split(whereSeparator: \.isNewline).first : nil }
            let words = line?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
            let version: String? = switch kind {
            case .downloader: words.count == 1 ? words[0] : nil
            case .converter, .probe: words.count > 2 && words[0] == kind.rawValue && words[1] == "version" ? words[2] : nil
            case .javascript: words.count > 1 && words[0] == "deno" ? words[1] : nil
            }
            let parsed = version?.split(separator: ".").prefix(kind.minimum.count).compactMap { Int($0.prefix(while: \.isNumber)) }
            let issue: String?
            if let parsed, !parsed.isEmpty {
                let padded = parsed + Array(repeating: 0, count: kind.minimum.count - parsed.count)
                issue = padded.lexicographicallyPrecedes(kind.minimum)
                    ? "Requires \(kind.minimum.map(String.init).joined(separator: ".")) or later." : nil
            } else {
                issue = "The executable did not report a recognized version."
            }
            let check = ToolCheck(kind: kind, path: candidate, version: version, issue: issue)
            if check.ready { return check }
            if firstIssue == nil { firstIssue = check }
        }
        return firstIssue ?? ToolCheck(kind: kind, path: nil, version: nil, issue: "Executable not found.")
    }
}
