import AppKit
import FetchrCore
import Foundation

struct Preset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var output: OutputFormat = .original
    var audioOnly = false
    var convert = false
    var artwork = false
    var metadata = false
    var naming: FileNaming = .title
    var attempts = 3

    var options: MediaOptions {
        var options = MediaOptions()
        options.output = output
        options.audioOnly = audioOnly
        options.allowConversion = convert
        options.artwork = artwork
        options.metadata = metadata
        options.naming = naming
        options.retries = attempts
        return options
    }

    static let defaults = [
        Preset(name: "Original"),
        Preset(name: "Compatible MP4", output: .mp4, convert: true),
        Preset(name: "Audio", audioOnly: true)
    ]
}

struct Preferences: Codable {
    enum Appearance: String, Codable, CaseIterable, Identifiable {
        case system, light, dark
        var id: Self { self }
        var label: String { rawValue.capitalized }
        var native: NSAppearance? {
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
        }
    }

    var appearance: Appearance = .system
    var menuBar = false
    var notifications = false
    var askedForNotifications = false
    var clipboard = false
    var showArtwork = true
    var folder: DownloadDestination?
    var tools: [ToolKind: URL] = [:]
    var presets: [Preset] = Preset.defaults
    var retentionDays = 0

    static let standardDestination = DownloadDestination(folder: .downloadsDirectory)

    var destination: DownloadDestination { folder ?? Self.standardDestination }
}
