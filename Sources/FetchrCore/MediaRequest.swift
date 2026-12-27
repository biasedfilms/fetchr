import Foundation

public struct MediaRequest: Sendable {
    public enum Failure: Error, Equatable {
        case invalidAddress
        case invalidDirectory
    }

    private let address: String
    public let url: URL

    public init(_ input: String) throws {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 16_384,
              value.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil,
              !value.contains("\\"),
              let parts = URLComponents(string: value),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              let url = parts.url else { throw Failure.invalidAddress }
        address = value
        self.url = url
    }

    private var base: [String] {
        ["--ignore-config", "--no-plugin-dirs", "--no-playlist", "--no-colors"]
    }

    public var inspectionArguments: [String] {
        base + ["--skip-download", "-J", "--", address]
    }

    func toolArguments(_ options: [String]) -> [String] {
        base + options + ["--", address]
    }

    func inspectionArguments(options: [String], page: ClosedRange<Int>? = nil) -> [String] {
        let initial = page == nil ? base : base.filter { $0 != "--no-playlist" } + ["--yes-playlist", "--ignore-errors"]
        let flat = ["--flat-playlist", "--playlist-items", page.map { "\($0.lowerBound):\($0.upperBound)" } ?? "1:100"]
        return initial + flat + options + ["--skip-download", "-J", "--", address]
    }

    func transferArguments(directory: URL, format: MediaFormat, options: [String]) -> [String] {
        base + options + [
            "--newline", "--progress", "--progress-delta", "0.2", "--no-simulate", "--no-overwrites",
            "--continue", "--retries", "0", "--fragment-retries", "0", "--no-mtime",
            "--no-post-overwrites", "--no-write-info-json", "--no-write-playlist-metafiles",
            "--progress-template", EngineEvent.structuredTemplate,
            "--print", "after_move:F_PATH %(filepath)j",
            "-P", directory.path, "-o", "media.%(ext)s", "-f", "all[format_id=\(format.id)]", "--", address
        ]
    }

    /// Each attempt uses a private, app-created directory. Publish only after validation.
    public func originalArguments(in directory: URL) throws -> [String] {
        guard directory.isFileURL, directory.path != "/" else { throw Failure.invalidDirectory }
        return base + [
            "--newline", "--progress", "--no-simulate", "--no-overwrites",
            "--progress-template", "download:F_PROGRESS %(progress.status)j %(progress.downloaded_bytes)j",
            "--print", "after_move:F_PATH %(filepath)j",
            "-P", directory.path, "-o", "media.%(ext)s", "--", address
        ]
    }
}
