import AppKit
import FetchrCore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

enum MediaDisplay {
    static func bytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    static func date(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
}

struct MainWindow: View {
    @Bindable var model: AppModel
    @State private var input = ""
    @State private var selectedTab: Tab = .queue
    @State private var selected: UUID?
    @State private var search = ""
    @State private var clearHistory = false
    @State private var cancelJob: DownloadJob?
    @State private var detail: DownloadJob?
    @State private var historyDetail: HistoryRecord?
    @State private var dropTargeted = false
    @FocusState private var focus: Focus?
    @Namespace private var tabs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private enum Focus: Hashable { case link, search }
    private enum Tab: String { case queue = "Queue", history = "History" }

    var body: some View {
        interactiveContent
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.clipboardActivated() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in model.clipboardDeactivated() }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in Task { await model.queue.clockChanged() } }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in Task { await model.queue.clockChanged() } }
    }

    private var windowContent: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 560
            let gutter: CGFloat = compact ? 16 : 24
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    inputBar
                        .padding(.top, 10)
                        .padding(.bottom, 13)
                    if let banner = model.banner ?? model.snapshot.libraryIssue { errorBar(banner) }
                    if let suggestion = model.clipboardSuggestion, model.banner == nil {
                        HStack {
                            Label("Link copied", systemImage: "doc.on.clipboard")
                                .font(.callout)
                            Spacer()
                            Button("Use Link") { input = suggestion.absoluteString; model.clipboardSuggestion = nil; focus = .link }
                            Button { model.clipboardSuggestion = nil } label: { Image(systemName: "xmark") }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Dismiss clipboard suggestion")
                        }
                        .padding(.bottom, 8)
                    }
                    tabBar
                    if selectedTab == .queue { queueList(compact: compact) }
                    else { historyList(compact: compact) }
                }
                .padding(.horizontal, gutter)
                footer(gutter: gutter)
            }
        }
        .frame(minWidth: 500, minHeight: 364)
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .principal) { windowTitle }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .principal) { windowTitle }
            }
            ToolbarItem(placement: .primaryAction) {
                SettingsLink {
                    Image(systemName: "slider.horizontal.3")
                        .accessibilityLabel("Settings")
                }
                .help("Settings (⌘,)")
            }
        }
        .toolbarBackground(.hidden, for: .windowToolbar)
    }

    private var sheets: some View {
        windowContent
            .sheet(item: $model.review, onDismiss: { focus = .link }) { session in
                DownloadSheet(model: model, session: session) {
                    input = ""
                    choose(.queue)
                }
            }
            .sheet(item: $detail) { job in
                DetailSheet(title: job.item.title, rows: jobDetails(job))
            }
            .sheet(item: $historyDetail) { record in
                DetailSheet(title: record.title, rows: [
                    ("File", record.file.lastPathComponent), ("Saved", MediaDisplay.date(record.date)),
                    ("Size", MediaDisplay.bytes(record.bytes)), ("Extras", record.sidecars.map(\.lastPathComponent).joined(separator: ", ")),
                    ("Notes", record.warnings.joined(separator: " "))
                ])
            }
    }

    private var alerts: some View {
        sheets
            .alert("Clear download history?", isPresented: $clearHistory) {
                Button("Clear History", role: .destructive) {
                    model.lastSaved = nil
                    model.notice = nil
                    Task { await model.queue.removeHistory() }
                }
                Button("Keep History", role: .cancel) { }
            } message: { Text("Your media files will stay in place.") }
            .alert("Cancel download?", isPresented: Binding(get: { cancelJob != nil }, set: { if !$0 { cancelJob = nil } }), presenting: cancelJob) { job in
                Button("Cancel Download", role: .destructive) { Task { await model.queue.cancel(job.id) } }
                Button("Keep Download", role: .cancel) { }
            } message: { job in Text("Any download fragments for “\(job.item.title)” will be removed.") }
            .alert("Saved file is missing", isPresented: Binding(get: { model.missingFile != nil }, set: { if !$0 { model.missingFile = nil } }), presenting: model.missingFile) { record in
                Button("Locate File") { model.locateMedia(record) }
                Button("Remove Record", role: .destructive) { Task { await model.queue.removeHistory(record.id) } }
                Button("Close", role: .cancel) { }
            } message: { record in Text(record.file.lastPathComponent) }
            .quickLookPreview($model.preview)
    }

    private var interactiveContent: some View {
        alerts
            .onChange(of: model.focusRequest) { _, _ in
                focus = .link
                Task { @MainActor in
                    await Task.yield()
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                }
            }
            .onKeyPress(.space) {
                guard focus == nil, let selected, let record = model.snapshot.history.first(where: { $0.id == selected }) else { return .ignored }
                model.quickLook(record)
                return .handled
            }
            .onExitCommand { if model.review != nil { model.review = nil } else { focus = nil } }
            .background {
                WindowInputMonitor {
                    guard model.review == nil, focus != .search else { return false }
                    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isFieldEditor,
                       focus != .link { return false }
                    if focus == .link, let text = model.usePasteboard(), text.contains(where: \.isNewline) {
                        input = text
                        return true
                    }
                    guard focus == nil, let text = model.usePasteboard() else { return false }
                    input = text
                    focus = .link
                    return true
                }
            }
            .onDrop(of: [.url, .plainText], isTargeted: $dropTargeted, perform: acceptDrop)
    }

    private var windowTitle: some View {
        Text("fetchr")
            .font(.system(size: 15, weight: .bold))
            .tracking(-0.5)
            .accessibilityAddTraits(.isHeader)
    }

    private var inputBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "link")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Paste a video or playlist link", text: $input)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($focus, equals: .link)
                .accessibilityLabel("Media link")
                .accessibilityIdentifier("media-link")
                .onSubmit { model.submit(input) }
                .onChange(of: input) { _, _ in model.banner = nil }
            Button { model.submit(input) } label: {
                Label("Add Link", systemImage: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 11)
                    .frame(height: 34)
                    .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    .background(Color(nsColor: .labelColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(PressFeedback())
            .accessibilityIdentifier("add-link")
            .help("Inspect the link")
        }
        .padding(.leading, 13)
        .padding(.trailing, 7)
        .frame(height: 48)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.04),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(dropTargeted || focus == .link ? Color.accentColor.opacity(0.8) : .primary.opacity(contrast == .increased ? 0.3 : 0.08),
                              lineWidth: dropTargeted || focus == .link ? 1.25 : 1)
                .allowsHitTesting(false)
        }
    }

    private func errorBar(_ banner: String) -> some View {
        HStack(spacing: 8) {
            Label(banner, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if model.snapshot.libraryIssue != nil {
                Button("Retry") { Task { await model.queue.recoverStorage() } }.buttonStyle(.borderless)
            } else if model.toolReport?.toolchain == nil {
                SettingsLink { Text("Tools") }.buttonStyle(.borderless)
            }
            Button("Dismiss", systemImage: "xmark") { model.banner = nil }
                .labelStyle(.iconOnly).buttonStyle(.plain)
                .disabled(model.banner == nil)
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 9)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .padding(.bottom, 4)
    }

    private var tabBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 22) {
                tab(.queue)
                tab(.history)
                Spacer(minLength: 8)
                if selectedTab == .history {
                    Button("Clear History") { clearHistory = true }
                        .disabled(model.snapshot.history.isEmpty)
                } else {
                    Button(model.snapshot.hold ? "Resume All" : "Pause All") {
                        Task { await model.queue.pauseAll(!model.snapshot.hold) }
                    }
                    .disabled(model.snapshot.jobs.isEmpty && !model.snapshot.hold)
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            Divider()
        }
    }

    private func tab(_ tab: Tab) -> some View {
        Button { choose(tab) } label: {
            HStack(spacing: 5) {
                Text(tab.rawValue).fontWeight(selectedTab == tab ? .semibold : .regular)
                if tab == .queue, !model.snapshot.jobs.isEmpty {
                    Text(model.snapshot.jobs.count.formatted())
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .foregroundStyle(selectedTab == tab ? .primary : .secondary)
            .frame(height: 42)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                if selectedTab == tab {
                    Rectangle().fill(.primary).frame(height: 2)
                        .matchedGeometryEffect(id: "underline", in: tabs)
                }
            }
        }
        .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
        .accessibilityIdentifier(tab == .queue ? "queue-tab" : "history-tab")
    }

    private func choose(_ tab: Tab) {
        guard selectedTab != tab else { return }
        withAnimation(reduceMotion ? .none : .spring(duration: 0.25, bounce: 0.06)) {
            selectedTab = tab
            selected = nil
        }
    }

    @ViewBuilder
    private func queueList(compact: Bool) -> some View {
        if model.snapshot.jobs.isEmpty {
            empty(symbol: "arrow.down.to.line", title: "No downloads yet", detail: "Paste a link above or drop one here.")
                .accessibilityIdentifier("empty-queue")
                .transition(.opacity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.snapshot.jobs) { job in
                        queueRow(job, compact: compact)
                            .transition(reduceMotion ? .opacity : .offset(y: 5).combined(with: .opacity))
                        Divider()
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: model.snapshot.jobs.map(\.id))
            }
            .transition(.opacity)
        }
    }

    private func historyList(compact: Bool) -> some View {
        let records = search.isEmpty ? model.snapshot.history : model.snapshot.history.filter {
            $0.title.localizedStandardContains(search) || $0.file.lastPathComponent.localizedStandardContains(search)
        }
        return VStack(spacing: 0) {
            if !model.snapshot.history.isEmpty {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search history", text: $search)
                        .textFieldStyle(.plain)
                        .focused($focus, equals: .search)
                        .accessibilityIdentifier("history-search")
                    if !search.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { search = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: 30)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
                .padding(.vertical, 9)
            }
            if records.isEmpty {
                empty(symbol: search.isEmpty ? "clock" : "magnifyingglass",
                      title: search.isEmpty ? "No download history" : "No matching downloads",
                      detail: search.isEmpty ? "Completed downloads appear here." : "Try another title or filename.")
            } else {
                List(selection: $selected) {
                    ForEach(records) { record in
                        historyRow(record, compact: compact)
                            .tag(record.id)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .overlay(alignment: .bottom) { Divider() }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .transition(.opacity.animation(.easeInOut(duration: 0.13)))
    }

    private func empty(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 23, weight: .regular))
                .foregroundStyle(.secondary)
                .padding(.bottom, 3)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func queueRow(_ job: DownloadJob, compact: Bool) -> some View {
        let fraction = job.progress?.fraction
        let action: (String, String)? = switch job.phase {
        case .transferring: job.plan.resumable ? ("Pause Download", "pause.fill") : ("Stop Download", "stop.fill")
        case .paused, .interrupted, .scheduled, .retryWait: ("Resume Download", "play.fill")
        case .failed, .cancelled: ("Retry Download", "arrow.clockwise")
        case .queued: ("Pause Download", "pause.fill")
        default: nil
        }
        return HStack(spacing: compact ? 10 : 14) {
            ArtworkView(url: model.preferences.showArtwork ? job.item.thumbnail : nil,
                        duration: job.item.duration, audio: job.plan.video == nil, cache: model.thumbnails,
                        width: compact ? 72 : 88, height: compact ? 46 : 52)
            VStack(alignment: .leading, spacing: 5) {
                Text(job.item.title).font(.system(size: 13, weight: .medium))
                    .lineLimit(1).truncationMode(.tail).help(job.item.title)
                Text(subtitle(job)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
                if let issue = job.issue, job.phase == .failed {
                    Text(issue).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).help(issue)
                } else if let fraction {
                    TransferTrack(fraction: fraction, live: job.phase == .transferring)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if let fraction {
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                    .frame(minWidth: 31, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            if let action {
                rowAction(action.0, action.1) {
                    switch job.phase {
                    case .transferring where !job.plan.resumable: cancelJob = job
                    case .transferring, .queued: Task { await model.queue.pause(job.id) }
                    default: Task { await model.queue.resume(job.id) }
                    }
                }
            } else {
                Image(systemName: job.phase == .publishing ? "folder" : "ellipsis")
                    .foregroundStyle(.secondary)
                    .frame(width: 29, height: 29)
                    .accessibilityHidden(true)
            }
            ellipsis { jobMenu(job) }
        }
        .frame(height: 89)
        .accessibilityIdentifier("job-\(job.phase.rawValue)")
        .contextMenu { jobMenu(job) }
    }

    private func subtitle(_ job: DownloadJob) -> String {
        let rate = job.phase == .transferring ? job.progress?.speed.flatMap { $0.isFinite && $0 > 0 && $0 < Double(Int64.max) ? MediaDisplay.bytes(Int64($0)) + "/s" : nil } : nil
        let count = job.progress?.total ?? job.plan.estimatedBytes ?? job.progress?.downloaded
        let date = job.phase == .scheduled ? job.scheduled : job.phase == .retryWait ? job.retryDate : nil
        return [job.plan.video?.quality, job.plan.ext.uppercased(), count.map(MediaDisplay.bytes), rate,
                date.map(MediaDisplay.date) ?? job.phase.label].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func jobMenu(_ job: DownloadJob) -> some View {
        Button("Details…") { detail = job }
        if [.queued, .scheduled, .paused].contains(job.phase) {
            Button("Move Up") { Task { await model.queue.move(job.id, offset: -1) } }
            Button("Move Down") { Task { await model.queue.move(job.id, offset: 1) } }
        }
        if [.interrupted, .failed, .paused].contains(job.phase) {
            Button("Choose Folder and Retry…") {
                if let folder = model.chooseFolder(current: job.destination) { Task { await model.queue.resume(job.id, destination: folder) } }
            }
        }
        if ![.publishing, .cancelling, .cancelled, .failed].contains(job.phase) {
            Divider()
            Button("Cancel Download…", role: .destructive) { cancelJob = job }
        } else if [.cancelled, .failed].contains(job.phase) {
            Button("Remove from Queue", role: .destructive) { Task { await model.queue.removeJob(job.id) } }
        }
    }

    private func jobDetails(_ job: DownloadJob) -> [(String, String)] {
        [("State", job.phase.label), ("Format", job.plan.ext.uppercased()), ("Folder", job.destination.folder.lastPathComponent),
         ("Video", job.plan.video?.label ?? ""), ("Audio", job.plan.audio?.label ?? ""),
         ("Transferred", job.progress?.downloaded.map(MediaDisplay.bytes) ?? ""),
         ("Time remaining", job.progress?.eta.flatMap { $0.isFinite && (0..<86_400).contains($0) ? "\(Int($0)) sec" : nil } ?? ""),
         ("Next attempt", (job.scheduled ?? job.retryDate).map(MediaDisplay.date) ?? ""),
         ("Message", job.issue ?? "")]
    }

    private func historyRow(_ record: HistoryRecord, compact: Bool) -> some View {
        HStack(spacing: compact ? 10 : 14) {
            ArtworkView(url: model.preferences.showArtwork && record.resolution != nil ? record.file : nil,
                        duration: record.duration, audio: record.resolution == nil, cache: model.thumbnails,
                        width: compact ? 72 : 88, height: compact ? 46 : 52)
            VStack(alignment: .leading, spacing: 5) {
                Text(record.title).font(.system(size: 13, weight: .medium)).lineLimit(1).help(record.title)
                Text([record.resolution, record.file.pathExtension.uppercased(), MediaDisplay.bytes(record.bytes), "Saved"]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                if let warning = record.warnings.first {
                    Text(warning).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).help(warning)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            rowAction("Reveal in Finder", "folder") { model.reveal(record) }
            ellipsis {
                Button("Reveal in Finder") { model.reveal(record) }
                Button("Quick Look") { model.quickLook(record) }
                if let source = record.source {
                    Button("Download Again…") { input = source.absoluteString; model.submit(input) }
                }
                Button("Details…") { historyDetail = record }
                Divider()
                Button("Remove Record", role: .destructive) {
                    if model.lastSaved?.id == record.id { model.lastSaved = nil; model.notice = nil }
                    Task { await model.queue.removeHistory(record.id) }
                }
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 89)
        .background(selected == record.id ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { selected = record.id; focus = nil }
        .onTapGesture(count: 2) { model.quickLook(record) }
        .focusable()
        .onKeyPress(.space) { model.quickLook(record); return .handled }
        .accessibilityIdentifier("history-record")
    }

    private func rowAction(_ name: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 29, height: 29)
                .background(.quaternary.opacity(0.6), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel(name)
        .help(name)
    }

    private func ellipsis<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 29)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More actions")
    }

    private func footer(gutter: CGFloat) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Button {
                    if let folder = model.chooseFolder(current: model.preferences.destination) { model.preferences.folder = folder }
                } label: {
                    Label(model.preferences.destination.folder.lastPathComponent, systemImage: "folder")
                        .lineLimit(1)
                }
                .help("Change download folder")
                Spacer(minLength: 4)
                if model.privateSession {
                    Label("Private", systemImage: "eye.slash").help("Downloads in this session leave no history.")
                } else if let notice = model.notice, let saved = model.lastSaved {
                    Button { model.reveal(saved) } label: {
                        Label(notice, systemImage: "checkmark.circle").lineLimit(1)
                    }
                    .help("Reveal last saved download")
                    .layoutPriority(-1)
                }
                Button("By Mikael Kalesaran") { model.about() }
                    .fixedSize()
                    .help("About fetchr")
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, gutter)
            .frame(height: 45)
            .background(reduceTransparency ? Color(nsColor: .controlBackgroundColor) : Color.primary.opacity(0.025))
        }
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard providers.count <= 100 else {
            model.banner = FetchrError.excessiveSelection.localizedDescription
            return false
        }
        let group = DispatchGroup()
        let output = DropItems()
        for (index, provider) in providers.enumerated() {
            let type = provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) ? UTType.url : .plainText
            group.enter()
            provider.loadItem(forTypeIdentifier: type.identifier) { item, _ in
                defer { group.leave() }
                if let url = item as? URL { output.add(url.absoluteString, at: index) }
                else if let text = item as? String { output.add(text, at: index) }
                else if let data = item as? Data, let text = String(data: data, encoding: .utf8) { output.add(text, at: index) }
            }
        }
        group.notify(queue: .main) {
            let text = output.text
            if !text.isEmpty { input = text; model.submit(text) }
        }
        return !providers.isEmpty
    }
}

private final class DropItems: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int: String] = [:]
    var text: String { lock.withLock { items.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n") } }
    func add(_ text: String, at index: Int) { lock.withLock { items[index] = text } }
}

struct PressFeedback: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.79 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
    }
}

private struct TransferTrack: View {
    let fraction: Double
    let live: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Double = 0

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(live ? Color.accentColor : Color.secondary).frame(width: proxy.size.width * shown)
            }
        }
        .frame(height: 3)
        .onAppear { shown = fraction }
        .onChange(of: fraction) { before, after in
            withAnimation(live && !reduceMotion && after >= before ? .linear(duration: 0.19) : nil) { shown = after }
        }
        .accessibilityLabel("Download progress")
        .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}

struct DetailSheet: View {
    let title: String
    let rows: [(String, String)]
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.weight(.semibold)).textSelection(.enabled)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                ForEach(rows.indices.filter { !rows[$0].1.isEmpty }, id: \.self) { index in
                    GridRow {
                        Text(rows[index].0).foregroundStyle(.secondary)
                        Text(rows[index].1).textSelection(.enabled)
                    }
                }
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(22)
        .frame(width: 435)
    }
}

private struct WindowInputMonitor: NSViewRepresentable {
    let paste: @MainActor () -> Bool
    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ nsView: Monitor, context: Context) { nsView.paste = paste }

    final class Monitor: NSView {
        var paste: (@MainActor () -> Bool)?
        private var token: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NSEvent.removeMonitor(token); self.token = nil }
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
                      event.charactersIgnoringModifiers == "v", self.paste?() == true else { return event }
                return nil
            }
        }
    }
}
