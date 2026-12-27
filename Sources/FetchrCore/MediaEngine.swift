import CryptoKit
import Foundation
import os

public struct PreparedDownload: Sendable {
    public let files: [URL]
    public let captions: URL?
    public let artwork: URL?
    public let warnings: [String]

    public init(files: [URL], captions: URL? = nil, artwork: URL? = nil, warnings: [String] = []) {
        self.files = files
        self.captions = captions
        self.artwork = artwork
        self.warnings = warnings
    }
}

public struct StreamProbe: Codable, Sendable {
    public struct Stream: Codable, Sendable {
        public var codec_name: String?
        public var codec_type: String?
        public var width: Int?
        public var height: Int?
        public var avg_frame_rate: String?
        public var tags: [String: String]?
        public var disposition: [String: Int]?
        public var duration: String?
    }
    public struct Container: Codable, Sendable {
        public var duration: String?
        public var format_name: String?
        public var tags: [String: String]?
    }
    public var streams: [Stream]
    public var format: Container
    public var duration: Double? { format.duration.flatMap(Double.init) }
    public var video: Stream? {
        streams.first { $0.codec_type == "video" && $0.disposition?["attached_pic"] != 1 }
    }
    public var audio: Stream? { streams.first { $0.codec_type == "audio" } }
    public var caption: Stream? { streams.first { $0.codec_type == "subtitle" } }
}

public protocol EngineClient: Sendable {
    func inspect(_ source: MediaRequest, page: ClosedRange<Int>?) async throws -> Inspection
    func transfer(_ source: MediaRequest, plan: MediaPlan, stage: StagedFiles, bytesPerSecond: Int?,
                  progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PreparedDownload
    func process(_ input: PreparedDownload, item: MediaItem, plan: MediaPlan, stage: StagedFiles) async throws -> URL
    func validate(_ file: URL, plan: MediaPlan) async throws -> StreamProbe
}

public struct MediaEngine: EngineClient {
    public let tools: Toolchain
    private static let formats = "mov,matroska,webm,mp3,flac,wav,ogg,avi,aac,mpeg,mpegts,flv,asf,mpjpeg,image2,png_pipe,jpeg_pipe,webp_pipe,webvtt,srt,ass,ac3,eac3,aiff,ape,wv,amr,3gp,mp4,m4a,rtp,ivf"
    public init(tools: Toolchain) { self.tools = tools }

    public func inspect(_ source: MediaRequest, page: ClosedRange<Int>? = nil) async throws -> Inspection {
        if let page, page.lowerBound < 1 || page.count > 100 { throw FetchrError.excessiveSelection }
        let result = try await ToolProcess.run(
            tools.downloader, source.inspectionArguments(options: tools.downloaderOptions, page: page),
            path: tools.searchPath, timeout: .seconds(45)
        )
        try ensureSuccess(result)
        let inspection = try MetadataDecoder.decode(result.output, source: source, offset: (page?.lowerBound ?? 1) - 1)
        // A direct HTTP file often has no duration or codec metadata in the extractor.
        guard case .item(var item) = inspection, item.extractor.lowercased() == "generic",
              item.formats.count == 1, let ext = item.formats[0].ext,
              ["mp4", "mov", "m4a", "mp3", "webm", "mkv", "flac", "wav", "ogg", "opus"].contains(ext) else { return inspection }
        async let headers = inspectHTTPHeaders(source.url)
        let info = try? await probe(source.url.absoluteString, remote: true)
        if let info {
            item.duration = info.duration
            item.formats[0].height = info.video?.height
            item.formats[0].width = info.video?.width
            item.formats[0].fps = info.video?.avg_frame_rate.flatMap(Self.rate)
            item.formats[0].videoCodec = info.video?.codec_name ?? "none"
            item.formats[0].audioCodec = info.audio?.codec_name ?? "none"
            item.formats[0].language = info.audio?.tags?["language"]
        }
        let hints = await headers
        try Task.checkCancellation()
        item.formats[0].supportsResume = hints?.ranges
        item.formats[0].resumeIdentity = hints?.identity
        if let size = hints?.bytes { item.formats[0].bytes = size }
        return .item(item)
    }

    private func inspectHTTPHeaders(_ url: URL) async -> (ranges: Bool, identity: String?, bytes: Int64?)? {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 4
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        let ranges = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true
        let version = http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "Last-Modified")
        let identity = version.map { SHA256.hash(data: Data($0.utf8)).description }
        let size = http.expectedContentLength
        return (ranges, identity, size > 0 ? size : nil)
    }

    private static func rate(_ value: String) -> Double? {
        let pair = value.split(separator: "/").compactMap { Double($0) }
        guard pair.count == 2, pair[1] != 0 else { return nil }
        return pair[0] / pair[1]
    }

    public func transfer(
        _ source: MediaRequest, plan: MediaPlan, stage: StagedFiles, bytesPerSecond: Int?,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> PreparedDownload {
        var files: [URL] = []
        var priorBytes: Int64 = 0
        for (index, format) in plan.streams.enumerated() {
            let folder = try stage.leafDirectory(index == 0 ? "v" : "a")
            var options = tools.downloaderOptions
            if let bytesPerSecond, bytesPerSecond > 0 { options += ["--limit-rate", String(bytesPerSecond)] }
            let paths = OSAllocatedUnfairLock(initialState: Set<String>())
            let prefixBytes = priorBytes
            let multiple = plan.streams.count > 1
            let expected = plan.estimatedBytes
            let result = try await ToolProcess.run(
                tools.downloader, source.transferArguments(directory: folder, format: format, options: options),
                path: tools.searchPath, directory: folder, timeout: .seconds(86_400)
            ) { line in
                switch EngineEvent(line: line) {
                case .progress(var event):
                    if multiple {
                        if let count = event.downloaded, count <= Int64.max - prefixBytes { event.downloaded = count + prefixBytes }
                        event.total = nil
                        event.estimated = expected
                    }
                    progress(event)
                case .candidate(let path):
                    paths.withLock { if $0.count < 3 { _ = $0.insert(path) } }
                default: break
                }
            }
            try ensureSuccess(result)
            try Task.checkCancellation()
            let outputs = paths.withLock { $0 }
            guard outputs.count == 1, let path = outputs.first else { throw FetchrError.unsafeOutput }
            let file = try StagedFiles.checkCandidate(path, in: folder, stem: "media")
            let bytes = try StagedFiles.identity(at: file)?.bytes ?? 0
            priorBytes = bytes <= Int64.max - priorBytes ? priorBytes + bytes : Int64.max
            files.append(file)
        }
        do {
            let extras = try await fetchExtras(source, plan: plan, stage: stage)
            return PreparedDownload(files: files, captions: extras.captions, artwork: extras.art, warnings: extras.warnings)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return PreparedDownload(files: files, warnings: ["The requested extras could not be retrieved."])
        }
    }

    private func fetchExtras(
        _ source: MediaRequest, plan: MediaPlan, stage: StagedFiles
    ) async throws -> (captions: URL?, art: URL?, warnings: [String]) {
        guard plan.options.caption != nil || plan.options.artwork else { return (nil, nil, []) }
        let folder = try stage.leafDirectory("extras")
        var arguments = tools.downloaderOptions + ["--skip-download", "-P", folder.path, "-o", "side.%(ext)s"]
        if let caption = plan.options.caption {
            guard MediaFormat.safeID(caption.language) else { throw FetchrError.invalidSelection }
            let pattern = "^" + NSRegularExpression.escapedPattern(for: caption.language) + "$"
            arguments += [caption.automatic ? "--write-auto-subs" : "--write-subs", "--sub-langs", pattern,
                          "--sub-format", "vtt/srt/best"]
        }
        if plan.options.artwork { arguments.append("--write-thumbnail") }
        let result = try await ToolProcess.run(
            tools.downloader, source.toolArguments(arguments), path: tools.searchPath,
            directory: folder, timeout: .seconds(60), outputLimit: 65_536
        )
        try Task.checkCancellation()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let captions = plan.options.caption.flatMap { caption in
            files.first { $0.deletingPathExtension().lastPathComponent == "side.\(caption.language)" &&
                ["vtt", "srt"].contains($0.pathExtension) && (try? StagedFiles.identity(at: $0)) != nil }
        }
        let art = files.first { $0.deletingPathExtension().lastPathComponent == "side" &&
            ["jpg", "jpeg", "png", "webp"].contains($0.pathExtension) && (try? StagedFiles.identity(at: $0)) != nil }
        var warnings: [String] = []
        if plan.options.caption != nil && captions == nil { warnings.append("The requested captions could not be saved.") }
        if plan.options.artwork && art == nil { warnings.append("Artwork could not be saved.") }
        if result.status != 0 && warnings.isEmpty { warnings.append("The source reported a problem while retrieving extras.") }
        return (captions, art, warnings)
    }

    public func process(_ input: PreparedDownload, item: MediaItem, plan: MediaPlan, stage: StagedFiles) async throws -> URL {
        do {
            return try await convert(input, item: item, plan: plan, stage: stage, includeExtras: true)
        } catch FetchrError.engine {
            let hasEmbeddedExtras = (plan.options.embedCaption && input.captions != nil) ||
                (["mp3", "m4a", "flac"].contains(plan.ext) && input.artwork != nil)
            guard hasEmbeddedExtras else { throw FetchrError.engine }
            try Task.checkCancellation()
            return try await convert(input, item: item, plan: plan, stage: stage, includeExtras: false)
        }
    }

    private func convert(_ input: PreparedDownload, item: MediaItem, plan: MediaPlan, stage: StagedFiles,
                         includeExtras: Bool) async throws -> URL {
        guard let first = input.files.first else { throw FetchrError.invalidOutput }
        let attachArt = includeExtras && ["mp3", "m4a", "flac"].contains(plan.ext) &&
            ["jpg", "jpeg", "png"].contains(input.artwork?.pathExtension ?? "")
        let embedCaption = includeExtras && plan.options.embedCaption && input.captions != nil
        guard plan.requiresProcessing || attachArt else { return first }
        let final = stage.directory.appendingPathComponent("result.\(plan.ext)")
        // A retry starts its conversion anew. The prior file is owned by this staging directory.
        if let identity = try StagedFiles.identity(at: final), identity.bytes > 0 {
            try FileManager.default.removeItem(at: final)
        } else if FileManager.default.fileExists(atPath: final.path) {
            let values = try final.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw FetchrError.unsafeOutput }
            try FileManager.default.removeItem(at: final)
        }
        let clip = plan.options.clip
        let fast = clip?.accurate == false
        var args = ["-hide_banner", "-nostdin", "-v", "error", "-n"]
        for file in input.files {
            if let clip, fast { args += ["-ss", Self.timestamp(clip.start)] }
            args += localInput(file)
        }
        if embedCaption, let captions = input.captions { args += localInput(captions) }
        let artIndex = input.files.count + (embedCaption ? 1 : 0)
        if attachArt, let artwork = input.artwork { args += localInput(artwork) }

        if let clip {
            if !fast { args += ["-ss", Self.timestamp(clip.start)] }
            args += ["-t", Self.timestamp(clip.duration), "-map_chapters", "-1"]
        }
        if let v = plan.video {
            let language = Self.language(v.language)
            args += ["-map", "0:v:0", "-c:v:0", plan.videoEncoder ?? "copy"]
            if let language { args += ["-metadata:s:v:0", "language=\(language)"] }
        }
        if let a = plan.audio {
            let index = input.files.count == 2 ? 1 : 0
            args += ["-map", "\(index):a:0", "-c:a:0", plan.audioEncoder ?? "copy"]
            if let language = Self.language(a.language) { args += ["-metadata:s:a:0", "language=\(language)"] }
        }
        if embedCaption {
            let codec = ["mp4", "mov"].contains(plan.ext) ? "mov_text" : plan.ext == "webm" ? "webvtt" : "srt"
            args += ["-map", "\(input.files.count):s:0", "-c:s", codec]
            if let language = Self.language(plan.options.caption?.language) { args += ["-metadata:s:s:0", "language=\(language)"] }
        }
        if attachArt {
            args += ["-map", "\(artIndex):v:0", "-c:v:0", "copy", "-disposition:v:0", "attached_pic"]
        }
        if plan.videoEncoder == "libx264" { args += ["-preset", "fast", "-pix_fmt", "yuv420p"] }
        if plan.audioEncoder == "libmp3lame" { args += ["-q:a", "2"] }
        if plan.audioEncoder == "aac" { args += ["-b:a", "192k"] }
        if plan.videoEncoder == "libvpx-vp9" { args += ["-b:v", "0", "-crf", "30", "-row-mt", "1"] }
        if ["mp4", "mov", "m4a"].contains(plan.ext) { args += ["-movflags", "+faststart"] }
        if plan.options.metadata {
            args += ["-metadata", "title=\(item.title)"]
            if let creator = item.creator { args += ["-metadata", "artist=\(creator)"] }
        }
        args.append(final.path)
        let result = try await ToolProcess.run(
            tools.converter, args, path: tools.searchPath, directory: stage.directory, timeout: .seconds(86_400)
        )
        try ensureSuccess(result)
        return final
    }

    private static func language(_ language: String?) -> String? {
        guard let language, let base = language.split(separator: "-").first, base.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }
        let codes = ["en": "eng", "id": "ind", "es": "spa", "de": "deu", "fr": "fra", "ja": "jpn", "ko": "kor",
                     "zh": "zho", "pt": "por", "it": "ita", "ar": "ara", "hi": "hin", "ru": "rus"]
        return codes[String(base)] ?? (base.count == 3 ? String(base) : nil)
    }

    private static func timestamp(_ value: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func localInput(_ url: URL) -> [String] {
        ["-protocol_whitelist", "file", "-format_whitelist", Self.formats, "-i", url.path]
    }

    private func probe(_ path: String, remote: Bool = false) async throws -> StreamProbe {
        let protocols = remote ? "http,https,tcp,tls" : "file"
        var args = ["-v", "error", "-protocol_whitelist", protocols, "-format_whitelist", Self.formats]
        if remote { args += ["-rw_timeout", "5000000", "-probesize", "500000"] }
        args += ["-show_format", "-show_streams", "-of", "json", path]
        let result = try await ToolProcess.run(tools.probe, args, path: tools.searchPath, timeout: .seconds(remote ? 8 : 20), outputLimit: 2_000_000)
        guard result.status == 0, let info = try? JSONDecoder().decode(StreamProbe.self, from: result.output),
              info.video != nil || info.audio != nil else { throw FetchrError.invalidOutput }
        return info
    }

    public func validate(_ file: URL, plan: MediaPlan) async throws -> StreamProbe {
        guard let before = try StagedFiles.identity(at: file), file.pathExtension.lowercased() == plan.ext.lowercased() else {
            throw FetchrError.invalidOutput
        }
        let info = try await probe(file.path)
        guard (plan.video == nil || info.video != nil),
              (plan.audio == nil || info.audio != nil),
              (plan.video != nil || info.video == nil),
              let duration = info.duration, duration.isFinite, duration > 0,
              try StagedFiles.identity(at: file) == before else { throw FetchrError.invalidOutput }
        if let expected = plan.video?.height, let actual = info.video?.height, actual != expected {
            throw FetchrError.invalidOutput
        }
        if let clip = plan.options.clip, clip.accurate {
            let frame = info.video?.avg_frame_rate.flatMap(Self.rate).map { 1 / max(1, $0) } ?? 0
            guard abs(duration - clip.duration) <= frame + (info.audio == nil ? 0.03 : 0.07) else {
                throw FetchrError.invalidOutput
            }
        }
        if let codec = plan.videoEncoder {
            let expected = codec == "libx264" ? "h264" : "vp9"
            guard info.video?.codec_name == expected else { throw FetchrError.invalidOutput }
        }
        if plan.options.output == .mp4 || plan.options.output == .mov {
            guard info.video?.codec_name == "h264", info.audio == nil || info.audio?.codec_name == "aac" else {
                throw FetchrError.invalidOutput
            }
        }
        return info
    }

    private func ensureSuccess(_ result: ToolResult) throws {
        guard result.status != 0 else { return }
        let error = String(decoding: result.diagnostics, as: UTF8.self).lowercased()
        if error.contains("no space left") { throw FetchrError.space }
        if error.contains("429") || error.contains("too many requests") {
            if let line = error.split(whereSeparator: \.isNewline).first(where: { $0.contains("retry-after:") }),
               let value = line.range(of: "retry-after:").map({ line[$0.upperBound...] }),
               let seconds = Int(value.trimmingCharacters(in: .whitespaces)) {
                throw FetchrError.retryAfter(max(1, seconds))
            }
            throw FetchrError.rateLimited
        }
        if ["401", "403", "404", "sign in", "permission denied"].contains(where: error.contains) { throw FetchrError.denied }
        if error.contains("bytes read,") && error.contains("more expected") { throw FetchrError.transient }
        if ["connection reset", "connection refused", "timed out", "remote end closed", "network is unreachable",
            "temporary failure", "incomplete read", "http error 5", "unexpected eof", "did not get any data"]
            .contains(where: error.contains) { throw FetchrError.transient }
        if ["drm protected", "unsupported url", "is not available"].contains(where: error.contains) { throw FetchrError.unavailable }
        throw FetchrError.engine
    }
}
