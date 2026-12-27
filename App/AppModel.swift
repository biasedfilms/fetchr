import AppKit
import FetchrCore
import Observation
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

@MainActor @Observable
final class AppModel {
    let queue: QueueCoordinator
    private let discovery = ToolDiscovery()
    private let defaults: UserDefaults
    private var started = false
    var toolReport: ToolReport?
    var checkingTools = false
    var snapshot = QueueSnapshot()
    var preferences: Preferences {
        didSet {
            if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: "fetchr.preferences.v1") }
            if oldValue.appearance != preferences.appearance { NSApp.appearance = preferences.appearance.native }
        }
    }
    var privateSession = false
    var review: ReviewSession?
    var preview: URL?
    var banner: String?
    var notice: String?
    var lastSaved: HistoryRecord?
    var focusRequest = 0
    private var notificationCount = 0
    private var notificationTask: Task<Void, Never>?
    private var clipboardTask: Task<Void, Never>?
    private var probedVersion = 0
    private var events: Task<Void, Never>?
    private var dock: DockProgress?
    let thumbnails = ArtworkCache()

    init() {
        var root = URL.applicationSupportDirectory.appendingPathComponent("fetchr", isDirectory: true)
        var appDefaults = UserDefaults.standard
        #if DEBUG
        let disposable = ProcessInfo.processInfo.environment["FETCHR_TEST_ROOT"]
        if let disposable {
            root = URL(fileURLWithPath: disposable, isDirectory: true)
            appDefaults = UserDefaults(suiteName: "fetchr.fixture." + root.lastPathComponent) ?? .standard
        }
        #endif
        var saved = appDefaults.data(forKey: "fetchr.preferences.v1")
            .flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        #if DEBUG
        if disposable != nil {
            saved.folder = DownloadDestination(folder: root.appendingPathComponent("Downloads", isDirectory: true))
            try? FileManager.default.createDirectory(at: saved.destination.folder, withIntermediateDirectories: true)
        }
        #endif
        defaults = appDefaults
        preferences = saved
        queue = QueueCoordinator(store: QueueStore(location: root.appendingPathComponent("Library.json")))
    }

    var activeCount: Int { snapshot.jobs.lazy.filter { $0.phase.busy }.count }
    var aggregateSpeed: Double {
        let speed = snapshot.jobs.lazy.filter { $0.phase == .transferring }.compactMap { $0.progress?.speed }.reduce(0, +)
        return speed.isFinite && speed < Double(Int64.max) ? speed : 0
    }

    func start() {
        guard !started else { return }
        started = true
        if preferences.appearance != .system { NSApp.appearance = preferences.appearance.native }
        events = Task { [weak self, queue] in
            let stream = await queue.updates()
            await queue.start()
            for await event in stream {
                guard let self else { return }
                switch event {
                case .snapshot(let snapshot):
                    self.snapshot = snapshot
                case .progress(let id, let progress):
                    if let index = self.snapshot.jobs.firstIndex(where: { $0.id == id }) {
                        self.snapshot.jobs[index].progress = progress
                    }
                case .completed(let record):
                    self.completed(record)
                }
                self.updateDock()
            }
        }
        Task {
            await recheckTools()
            await queue.retainHistory(days: preferences.retentionDays)
        }
    }

    func recheckTools() async {
        probedVersion += 1
        let id = probedVersion
        checkingTools = true
        let report = await discovery.inspect(overrides: preferences.tools)
        guard id == probedVersion else { return }
        toolReport = report
        checkingTools = false
        await queue.setEngine(report.toolchain.map(MediaEngine.init))
    }

    func locateTool(_ kind: ToolKind) {
        let panel = NSOpenPanel()
        panel.title = "Locate \(kind.rawValue)"
        panel.prompt = "Choose"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let file = panel.url else { return }
        preferences.tools[kind] = file
        Task { await recheckTools() }
    }

    func forgetTool(_ kind: ToolKind) {
        preferences.tools[kind] = nil
        Task { await recheckTools() }
    }

    func chooseFolder(current: DownloadDestination) -> DownloadDestination? {
        let panel = NSOpenPanel()
        panel.title = "Choose Download Folder"
        panel.prompt = "Choose Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = current.folder
        guard panel.runModal() == .OK, let folder = panel.url else { return nil }
        let canonical = folder.resolvingSymlinksInPath().standardizedFileURL
        let bookmark = try? canonical.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        return DownloadDestination(folder: canonical, bookmark: bookmark)
    }

    func submit(_ text: String) {
        banner = nil
        notice = nil
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { focusRequest += 1; return }
        guard lines.count <= 100 else { banner = FetchrError.excessiveSelection.localizedDescription; return }
        var addresses: [URL] = []
        var seen = Set<URL>()
        for (index, line) in lines.enumerated() {
            guard let request = try? MediaRequest(line) else {
                banner = lines.count == 1 ? "Enter a complete HTTP or HTTPS link." : "Line \(index + 1) needs a complete HTTP or HTTPS link."
                focusRequest += 1
                return
            }
            if seen.insert(request.url).inserted { addresses.append(request.url) }
        }
        guard let tools = toolReport?.toolchain else {
            banner = checkingTools || toolReport == nil ? "Checking tools. Try again in a moment." : FetchrError.missingTools.localizedDescription
            return
        }
        review = ReviewSession(addresses: addresses, tools: tools, destination: preferences.destination)
    }

    func usePasteboard() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    func clipboardActivated() {
        clipboardTask?.cancel()
        guard preferences.clipboard, NSApp.isActive else { return }
        let initial = NSPasteboard.general.changeCount
        clipboardTask = Task { [weak self] in
            var last = initial
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.preferences.clipboard, NSApp.isActive else { return }
                let board = NSPasteboard.general
                guard board.changeCount != last else { continue }
                last = board.changeCount
                guard self.review == nil, let text = board.string(forType: .string),
                      let url = try? MediaRequest(text).url else { continue }
                self.clipboardSuggestion = url
            }
        }
    }

    var clipboardSuggestion: URL?
    func clipboardDeactivated() { clipboardTask?.cancel(); clipboardSuggestion = nil }

    func notificationsChanged(_ enabled: Bool) {
        preferences.notifications = enabled
        guard enabled else {
            notificationTask?.cancel()
            notificationCount = 0
            return
        }
        guard !preferences.askedForNotifications else { return }
        preferences.askedForNotifications = true
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    func reveal(_ record: HistoryRecord) {
        guard FileManager.default.fileExists(atPath: record.file.path) else {
            missingFile = record
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([record.file])
    }

    func quickLook(_ record: HistoryRecord) {
        if FileManager.default.fileExists(atPath: record.file.path) { preview = record.file }
        else { missingFile = record }
    }

    var missingFile: HistoryRecord?
    func locateMedia(_ record: HistoryRecord) {
        let panel = NSOpenPanel()
        panel.title = "Locate Saved Media"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { await queue.relocateHistory(record.id, file: url) }
        }
    }

    func about() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "fetchr",
            .credits: NSAttributedString(string: "By Mikael Kalesaran\n\nUses yt-dlp, FFmpeg, ffprobe and optional Deno from your Mac.\nThird-party tools retain their own licenses.")
        ])
    }

    private func completed(_ record: HistoryRecord) {
        lastSaved = record
        notice = record.warnings.first ?? "Saved \(record.title)"
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "Download saved",
            .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
        guard preferences.notifications else { return }
        notificationCount += 1
        notificationTask?.cancel()
        notificationTask = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            let count = notificationCount
            notificationCount = 0
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = count == 1 ? "Download saved" : "\(count) downloads saved"
            content.body = "Open fetchr to see your files."
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func updateDock() {
        let transfers = snapshot.jobs.filter { $0.phase == .transferring }
        let fractions = transfers.compactMap { $0.progress?.fraction }
        guard !transfers.isEmpty, fractions.count == transfers.count else {
            if dock != nil { NSApp.dockTile.contentView = nil; NSApp.dockTile.display(); dock = nil }
            return
        }
        let tile = NSApp.dockTile
        if dock == nil {
            dock = DockProgress(frame: NSRect(origin: .zero, size: tile.size))
            tile.contentView = dock
        }
        dock?.fraction = fractions.reduce(0, +) / Double(fractions.count)
        tile.display()
    }
}

@MainActor
private final class DockProgress: NSView {
    var fraction = 0.0

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage?.draw(in: bounds)
        let track = CGRect(x: bounds.width * 0.23, y: bounds.height * 0.16, width: bounds.width * 0.54, height: 7)
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
        var fill = track.insetBy(dx: 1, dy: 1)
        fill.size.width *= fraction
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
    }
}

@MainActor @Observable
final class ReviewSession: Identifiable {
    let id = UUID()
    let addresses: [URL]
    let engine: MediaEngine
    var destination: DownloadDestination
    var item: MediaItem?
    var playlist: [PlaylistEntry]?
    var playlistTitle = ""
    var playlistSource: URL?
    var playlistCount: Int?
    var page = 0
    var selectedEntries: [Int: URL] = [:]
    var selectedLinks: Set<URL>
    var loading = false
    var loadingText = "Inspecting link"
    var error: String?
    var queuedCount = 0

    init(addresses: [URL], tools: Toolchain, destination: DownloadDestination) {
        self.addresses = addresses
        engine = MediaEngine(tools: tools)
        self.destination = destination
        selectedLinks = Set(addresses)
    }

    func inspect() async {
        guard addresses.count == 1, let address = addresses.first else { return }
        await load(address, page: nil)
    }

    func load(_ source: URL, page requested: Int?) async {
        loading = true
        error = nil
        loadingText = requested == nil ? "Inspecting link" : "Loading playlist"
        defer { loading = false }
        do {
            let range = requested.map { ($0 * 100 + 1)...($0 * 100 + 100) }
            let result = try await engine.inspect(MediaRequest(source.absoluteString), page: range)
            try Task.checkCancellation()
            switch result {
            case .item(let item):
                self.item = item
                playlist = nil
                if requested != nil { error = "This link did not return a playlist." }
            case .playlist(let title, let entries, let count):
                playlist = entries
                playlistTitle = title
                playlistCount = count
                playlistSource = source
                page = requested ?? 0
                item = nil
            }
        } catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }
}
