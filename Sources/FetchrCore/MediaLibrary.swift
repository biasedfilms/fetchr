import Foundation

public enum FetchrError: Error, Equatable, LocalizedError, Sendable {
    case invalidMetadata, unavailable, missingTools, invalidSelection, incompatible, missingEncoder(String)
    case destination, space, unsafeOutput, invalidOutput, outputChanged
    case transient, rateLimited, retryAfter(Int), denied, engine, excessiveSelection, duplicate, storage

    public var errorDescription: String? {
        switch self {
        case .invalidMetadata: "The source returned unreadable media information."
        case .unavailable: "This media is unavailable, live, or protected."
        case .missingTools: "Set up yt-dlp, FFmpeg and ffprobe in Settings to continue."
        case .invalidSelection: "Choose tracks and a time range available for this source."
        case .incompatible: "These tracks do not fit the selected format. Choose different tracks or allow conversion."
        case .missingEncoder(let encoder): "The selected FFmpeg installation does not provide \(encoder)."
        case .destination: "The destination is unavailable. Choose an accessible folder and retry."
        case .space: "There is insufficient space in the destination."
        case .unsafeOutput: "The tool produced an unexpected or unsafe file."
        case .invalidOutput: "The saved media could not be verified. Retry or choose another format."
        case .outputChanged: "The verified output changed before it could be saved."
        case .transient: "The connection was interrupted. Check your connection and try again."
        case .rateLimited, .retryAfter: "The source is limiting requests. Wait before trying again."
        case .denied: "The source denied access or the link has expired."
        case .engine: "The source could not be processed. Check the link and tool versions."
        case .excessiveSelection: "Review no more than 100 links at a time."
        case .duplicate: "This download already exists."
        case .storage: "fetchr could not save its library. Check available space and try again."
        }
    }
}

public struct MediaFormat: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var ext: String?
    public var width: Int?
    public var height: Int?
    public var fps: Double?
    public var videoCodec: String?
    public var audioCodec: String?
    public var language: String?
    public var dynamicRange: String?
    public var bytes: Int64?
    public var approximateBytes: Int64?
    public var protocolName: String?
    public var note: String?
    public var drm: Bool?
    public var supportsResume: Bool?
    public var resumeIdentity: String?

    enum CodingKeys: String, CodingKey {
        case id = "format_id", ext, width, height, fps, videoCodec = "vcodec", audioCodec = "acodec"
        case language, dynamicRange = "dynamic_range", bytes = "filesize", approximateBytes = "filesize_approx"
        case protocolName = "protocol", note = "format_note", drm = "has_drm"
        case supportsResume = "fetchr_range_support", resumeIdentity = "fetchr_resume_identity"
    }

    public init(id: String, ext: String? = nil, width: Int? = nil, height: Int? = nil, fps: Double? = nil,
                videoCodec: String? = nil, audioCodec: String? = nil, language: String? = nil,
                dynamicRange: String? = nil, bytes: Int64? = nil, approximateBytes: Int64? = nil,
                protocolName: String? = nil, note: String? = nil, drm: Bool? = nil) {
        self.id = id; self.ext = ext; self.width = width; self.height = height; self.fps = fps
        self.videoCodec = videoCodec; self.audioCodec = audioCodec; self.language = language
        self.dynamicRange = dynamicRange; self.bytes = bytes; self.approximateBytes = approximateBytes
        self.protocolName = protocolName; self.note = note; self.drm = drm
    }

    public static func safeID(_ id: String) -> Bool {
        (1...100).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }

    public var hasVideo: Bool {
        if let videoCodec { return videoCodec != "none" }
        return height != nil || !["aac", "flac", "m4a", "mp3", "oga", "ogg", "opus", "wav"].contains(ext ?? "")
    }

    public var hasAudio: Bool { audioCodec != "none" }
    public var hdr: Bool { dynamicRange.map { $0 != "SDR" } ?? false }
    public var estimatedBytes: Int64? { bytes ?? approximateBytes }
    public var quality: String {
        guard let height else { return hasVideo ? "Source quality" : "Audio" }
        return switch height {
        case 4320...: "8K · \(height)p"
        case 2160: "4K · 2160p"
        default: "\(height)p"
        }
    }

    public var label: String {
        var parts = [quality]
        if let ext { parts.append(ext.uppercased()) }
        if let fps, fps.isFinite, (0..<1000).contains(fps) {
            parts.append("\(Int(fps.rounded())) fps")
        }
        if hasVideo, hdr, let dynamicRange { parts.append(dynamicRange) }
        if let language { parts.append(language) }
        if let videoCodec, videoCodec != "none" { parts.append(videoCodec) }
        if let audioCodec, audioCodec != "none" { parts.append(audioCodec) }
        return parts.joined(separator: " · ")
    }
}

public struct MediaChapter: Codable, Sendable, Equatable, Identifiable {
    public var title: String?
    public var start: Double
    public var end: Double
    public var id: Double { start }
    enum CodingKeys: String, CodingKey { case title, start = "start_time", end = "end_time" }
}

public struct CaptionTrack: Codable, Sendable, Hashable, Identifiable {
    public var language: String
    public var name: String?
    public var automatic: Bool
    public var id: String { (automatic ? "auto:" : "authored:") + language }
}

public struct PlaylistEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: Int
    public var title: String
    public var address: URL?
    public var duration: Double?
}

public struct MediaItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var extractor: String
    public var title: String
    public var creator: String?
    public var duration: Double?
    public var thumbnail: URL?
    public var formats: [MediaFormat]
    public var chapters: [MediaChapter]
    public var captions: [CaptionTrack]
    public var playlistAddress: URL?

    public static func displayText(_ text: String, limit: Int = 300) -> String {
        let chars = text.unicodeScalars.prefix(limit * 4).filter {
            let value = $0.value
            return !CharacterSet.controlCharacters.contains($0) && value != 0x200E && value != 0x200F &&
                !(0x202A...0x202E).contains(value) && !(0x2066...0x2069).contains(value)
        }
        let clean = String(String.UnicodeScalarView(chars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(clean.prefix(limit))
    }

    public var preferredFormat: MediaFormat? {
        // yt-dlp sorts formats in ascending preference.
        formats.last(where: { $0.hasVideo }) ?? formats.last
    }
}

public enum Inspection: Sendable {
    case item(MediaItem)
    case playlist(title: String, entries: [PlaylistEntry], expectedCount: Int?)
}

private struct Metadata: Decodable {
    struct OptionalFormat: Decodable {
        var format: MediaFormat?
        init(from decoder: any Decoder) throws { format = try? MediaFormat(from: decoder) }
    }
    struct Caption: Decodable { var name: String? }
    var type: String?
    var id: String?
    var title: String?
    var uploader: String?
    var extractor: String?
    var duration: Double?
    var thumbnail: String?
    var webpageURL: String?
    var url: String?
    var formats: [MediaFormat]?
    var chapters: [MediaChapter]?
    var subtitles: [String: [Caption]]?
    var automaticCaptions: [String: [Caption]]?
    var isLive: Bool?
    var liveStatus: String?
    var availability: String?
    var hasDRM: Bool?
    var entries: [Metadata?]?
    var playlistCount: Int?
    var format: MediaFormat?

    enum CodingKeys: String, CodingKey {
        case type = "_type", id, title, uploader, extractor = "extractor_key", duration, thumbnail
        case webpageURL = "webpage_url", url, formats, chapters, subtitles, automaticCaptions = "automatic_captions"
        case isLive = "is_live", liveStatus = "live_status", availability, entries, playlistCount = "playlist_count"
        case hasDRM = "has_drm"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try? values.decode(String.self, forKey: .type)
        id = try? values.decode(String.self, forKey: .id)
        title = try? values.decode(String.self, forKey: .title)
        uploader = try? values.decode(String.self, forKey: .uploader)
        extractor = try? values.decode(String.self, forKey: .extractor)
        duration = try? values.decode(Double.self, forKey: .duration)
        thumbnail = try? values.decode(String.self, forKey: .thumbnail)
        webpageURL = try? values.decode(String.self, forKey: .webpageURL)
        url = try? values.decode(String.self, forKey: .url)
        formats = try? values.decode([OptionalFormat].self, forKey: .formats).compactMap(\.format)
        chapters = try? values.decode([MediaChapter].self, forKey: .chapters)
        subtitles = try? values.decode([String: [Caption]].self, forKey: .subtitles)
        automaticCaptions = try? values.decode([String: [Caption]].self, forKey: .automaticCaptions)
        isLive = try? values.decode(Bool.self, forKey: .isLive)
        liveStatus = try? values.decode(String.self, forKey: .liveStatus)
        availability = try? values.decode(String.self, forKey: .availability)
        hasDRM = try? values.decode(Bool.self, forKey: .hasDRM)
        entries = try values.decodeIfPresent([Metadata?].self, forKey: .entries)
        playlistCount = try? values.decode(Int.self, forKey: .playlistCount)
        format = try? MediaFormat(from: decoder)
    }

    var available: Bool {
        isLive != true && hasDRM != true && !["is_live", "is_upcoming", "post_live"].contains(liveStatus ?? "")
            && !["private", "premium_only", "subscriber_only", "needs_auth"].contains(availability ?? "")
    }
}

public enum MetadataDecoder {
    public static func decode(_ data: Data, source: MediaRequest, offset: Int = 0) throws -> Inspection {
        guard let metadata = try? JSONDecoder().decode(Metadata.self, from: data) else { throw FetchrError.invalidMetadata }
        let title = MediaItem.displayText(metadata.title ?? "Untitled media")
        if let entries = metadata.entries {
            return .playlist(title: title, entries: entries.prefix(100).enumerated().map { i, entry in
                let link = entry.flatMap { item -> URL? in
                    guard item.available, let raw = item.webpageURL ?? item.url else { return nil }
                    return try? MediaRequest(raw).url
                }
                return PlaylistEntry(id: offset + i + 1, title: MediaItem.displayText(entry?.title ?? "Unavailable item"),
                                     address: link, duration: entry?.duration)
            }, expectedCount: metadata.playlistCount)
        }
        guard metadata.available else { throw FetchrError.unavailable }
        let formats = (metadata.formats ?? [metadata.format].compactMap { $0 }).suffix(1_000)
            .filter { MediaFormat.safeID($0.id) && $0.drm != true && ($0.hasVideo || $0.hasAudio) }
        guard !formats.isEmpty else { throw FetchrError.unavailable }
        let captions = captionTracks(metadata.subtitles, automatic: false) + captionTracks(metadata.automaticCaptions, automatic: true)
        var components = URLComponents(url: source.url, resolvingAgainstBaseURL: false)
        var playlist: URL?
        if let list = components?.queryItems?.first(where: { $0.name == "list" }), list.value?.isEmpty == false {
            // Keep the original URL. yt-dlp resolves its playlist when asked explicitly.
            playlist = source.url
        }
        components = metadata.thumbnail.flatMap { URLComponents(string: $0) }
        let thumbnail = components?.url.flatMap { try? MediaRequest($0.absoluteString).url }
        return .item(MediaItem(
            id: metadata.id ?? source.url.lastPathComponent, extractor: metadata.extractor ?? "Generic",
            title: title.isEmpty ? "Untitled media" : title,
            creator: metadata.uploader.map { MediaItem.displayText($0) }, duration: metadata.duration,
            thumbnail: thumbnail, formats: Array(formats),
            chapters: (metadata.chapters ?? []).filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.start < $0.end },
            captions: captions, playlistAddress: playlist
        ))
    }

    private static func captionTracks(_ values: [String: [Metadata.Caption]]?, automatic: Bool) -> [CaptionTrack] {
        guard let values else { return [] }
        return values.keys.sorted().prefix(500).filter(MediaFormat.safeID).map {
            CaptionTrack(language: $0, name: values[$0]?.first?.name.map { MediaItem.displayText($0, limit: 100) }, automatic: automatic)
        }
    }
}

public enum OutputFormat: String, Codable, CaseIterable, Sendable, Identifiable {
    case original, mp4, mov, mkv, webm, m4a, mp3, flac, wav
    public var id: Self { self }
    public var title: String { self == .original ? "Original" : rawValue.uppercased() }
    public var audioOnly: Bool { [.m4a, .mp3, .flac, .wav].contains(self) }
}

public enum FileNaming: String, Codable, CaseIterable, Sendable, Identifiable {
    case title, titleAndID, dateAndTitle
    public var id: Self { self }
    public var label: String {
        switch self {
        case .title: "Title"
        case .titleAndID: "Title and media ID"
        case .dateAndTitle: "Date and title"
        }
    }

    public func name(for item: MediaItem, date: Date = .now) -> String {
        switch self {
        case .title: item.title
        case .titleAndID: "\(item.title) (\(item.id))"
        case .dateAndTitle: "\(date.ISO8601Format().prefix(10)) \(item.title)"
        }
    }
}

public struct MediaClip: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var accurate: Bool
    public var duration: Double { end - start }
    public init(start: Double, end: Double, accurate: Bool = true) {
        self.start = start
        self.end = end
        self.accurate = accurate
    }
}

public struct MediaOptions: Codable, Equatable, Sendable {
    public var output: OutputFormat = .original
    public var audioOnly = false
    public var videoID: String?
    public var audioID: String?
    public var allowConversion = false
    public var clip: MediaClip?
    public var caption: CaptionTrack?
    public var embedCaption = false
    public var artwork = false
    public var metadata = false
    public var naming: FileNaming = .title
    public var retries = 3
    public init() {}
}

public struct MediaPlan: Codable, Equatable, Sendable {
    public let options: MediaOptions
    public let video: MediaFormat?
    public let audio: MediaFormat?
    public let ext: String
    public let videoEncoder: String?
    public let audioEncoder: String?
    public let estimatedBytes: Int64?
    public let fileName: String

    public var streams: [MediaFormat] {
        if video?.id == audio?.id { return [video ?? audio].compactMap { $0 } }
        return [video, audio].compactMap { $0 }
    }
    public var requiresProcessing: Bool {
        let originalFile = streams.count == 1 && streams.first?.ext == ext
        let stripsVideo = video == nil && audio?.hasVideo == true
        let stripsAudio = audio == nil && video?.hasAudio == true
        return !originalFile || stripsVideo || stripsAudio || options.clip != nil ||
            options.metadata || options.embedCaption || videoEncoder != nil || audioEncoder != nil
    }
    public var resumable: Bool {
        !streams.isEmpty && streams.allSatisfy {
            $0.supportsResume != false && ["http", "https", "m3u8_native", "http_dash_segments"].contains($0.protocolName ?? "")
        }
    }

    public init(item: MediaItem, options: MediaOptions, encoders: Set<String>) throws {
        let audioOnly = options.audioOnly || options.output.audioOnly
        let preferredVideo = item.formats.last { $0.hasVideo }
        let equivalentDirect = preferredVideo.flatMap { best in
            guard best.height != nil, !best.hasAudio else { return nil as MediaFormat? }
            return item.formats.last {
                $0.hasVideo && $0.hasAudio && $0.height == best.height && $0.fps == best.fps &&
                    $0.dynamicRange == best.dynamicRange && $0.videoCodec == best.videoCodec
            }
        }
        let bestVideo = equivalentDirect ?? preferredVideo
        let bestAudio = item.formats.last { !$0.hasVideo && $0.hasAudio } ?? item.formats.last(where: \.hasAudio)
        let chosenVideo = options.videoID.flatMap { id in item.formats.first { $0.id == id && $0.hasVideo } }
        let chosenAudio = options.audioID.flatMap { id in item.formats.first { $0.id == id && $0.hasAudio } }
        guard options.videoID == nil || chosenVideo != nil,
              options.audioID == nil || chosenAudio != nil else { throw FetchrError.invalidSelection }
        let video = audioOnly ? nil : (chosenVideo ?? bestVideo)
        let audio = chosenAudio ?? (video?.hasAudio == true ? video : bestAudio)
            ?? (audioOnly ? item.formats.last(where: \.hasAudio) : nil)
        guard video != nil || audio != nil, !options.output.audioOnly || audio != nil else { throw FetchrError.invalidSelection }
        guard options.output == .original || options.output.audioOnly || video != nil else { throw FetchrError.incompatible }
        if let clip = options.clip {
            guard clip.start.isFinite, clip.end.isFinite, clip.start >= 0, clip.start < clip.end,
                  let duration = item.duration, clip.end <= duration + 0.001 else { throw FetchrError.invalidSelection }
        }
        if let caption = options.caption, !item.captions.contains(caption) { throw FetchrError.invalidSelection }
        let explicit = options.output
        let sourceExt = (video ?? audio)?.ext
        let combined = video != nil && audio != nil && video?.id != audio?.id
        let extracted = video == nil && audio?.hasVideo == true
        let accurate = options.clip?.accurate == true
        let vcodec = video?.videoCodec ?? ""
        let acodec = audio?.audioCodec ?? ""
        let ext: String
        if explicit != .original { ext = explicit.rawValue }
        else if extracted {
            ext = acodec.hasPrefix("mp4a") || acodec == "aac" ? "m4a"
                : acodec.hasPrefix("opus") ? "opus" : acodec == "mp3" ? "mp3" : acodec == "flac" ? "flac" : "mka"
        } else {
            ext = combined ? "mkv" : sourceExt ?? (video == nil ? "mka" : "mkv")
        }
        guard MediaFormat.safeID(ext), ext.count <= 8 else { throw FetchrError.invalidSelection }
        let canEmbed = ["mp4", "mov", "mkv", "webm"].contains(ext)
        if options.embedCaption, (!canEmbed || options.clip != nil || options.caption == nil) { throw FetchrError.incompatible }
        if options.clip != nil && options.caption != nil { throw FetchrError.incompatible }

        var ve: String?
        var ae: String?
        if video != nil {
            let avc = vcodec.hasPrefix("avc") || vcodec == "h264"
            let web = ["vp8", "vp9", "vp09", "av1", "av01"].contains { vcodec.hasPrefix($0) }
            switch ext {
            case "mp4", "mov":
                if (explicit != .original && !avc) || accurate { ve = "libx264" }
            case "webm":
                if (explicit != .original && !web) || accurate { ve = "libvpx-vp9" }
            default:
                if accurate { ve = "libx264" }
            }
            if ve != nil && video?.hdr == true { throw FetchrError.incompatible }
        }
        if audio != nil {
            let aac = acodec.hasPrefix("mp4a") || acodec == "aac"
            switch ext {
            case "mp4", "mov", "m4a":
                if (explicit != .original && !aac) || accurate { ae = "aac" }
            case "webm", "opus":
                if (explicit != .original && !["opus", "vorbis"].contains(acodec)) || accurate { ae = "libopus" }
            case "mp3": if acodec != "mp3" || accurate { ae = "libmp3lame" }
            case "flac": if acodec != "flac" || accurate { ae = "flac" }
            case "wav": if !acodec.hasPrefix("pcm_") || accurate { ae = "pcm_s16le" }
            default: if accurate { ae = "flac" }
            }
        }
        if (ve != nil || ae != nil) && !options.allowConversion { throw FetchrError.incompatible }
        for encoder in [ve, ae].compactMap({ $0 }) where !encoders.contains(encoder) {
            throw FetchrError.missingEncoder(encoder)
        }
        self.options = options
        self.video = video
        self.audio = audio
        self.ext = ext
        videoEncoder = ve
        audioEncoder = ae
        let selected = (video?.id == audio?.id ? [video ?? audio] : [video, audio]).compactMap { $0 }
        let sizes = selected.compactMap(\.estimatedBytes)
        estimatedBytes = sizes.count != selected.count ? nil : sizes.reduce(0) { sum, next in
            let (value, overflow) = sum.addingReportingOverflow(max(0, next))
            return overflow ? Int64.max : value
        }
        fileName = options.naming.name(for: item)
    }

    public func matches(_ other: MediaPlan) -> Bool {
        video?.id == other.video?.id && audio?.id == other.audio?.id && ext == other.ext &&
            options.clip == other.options.clip && options.caption == other.options.caption &&
            options.embedCaption == other.options.embedCaption && options.artwork == other.options.artwork &&
            options.metadata == other.options.metadata && videoEncoder == other.videoEncoder && audioEncoder == other.audioEncoder
    }
}
