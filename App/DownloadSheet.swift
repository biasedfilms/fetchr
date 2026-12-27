import FetchrCore
import SwiftUI

struct DownloadSheet: View {
    @Bindable var model: AppModel
    @Bindable var session: ReviewSession
    var didAdd: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var options = MediaOptions()
    @State private var advanced = false
    @State private var scheduled = false
    @State private var scheduledDate = Date.now.addingTimeInterval(3_600)
    @State private var trim = false
    @State private var trimStart = 0.0
    @State private var trimEnd = 0.0
    @State private var accurate = true
    @State private var action: Task<Void, Never>?
    @State private var duplicate: DownloadJob?
    @State private var rangeVisible = false
    @State private var saveDuplicates = false
    @State private var firstIndex = 1
    @State private var lastIndex = 100

    private var batch: Bool { session.addresses.count > 1 || session.playlist != nil }
    private var title: String {
        if session.playlist != nil { return session.playlistTitle.isEmpty ? "Review Playlist" : session.playlistTitle }
        return session.addresses.count > 1 ? "Review Links" : "New Download"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 19, weight: .semibold)).lineLimit(2)
                    if batch {
                        Text(session.playlist == nil ? "\(session.addresses.count) links" : "Choose the items to download.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(21)
            Divider()
            if session.loading && session.item == nil && session.playlist == nil {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(session.loadingText).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 130)
                .accessibilityIdentifier("inspection-status")
            } else if let item = session.item {
                ScrollView {
                    single(item)
                        .padding(.horizontal, 21)
                        .padding(.vertical, 16)
                }
                .frame(maxHeight: advanced ? 470 : 325)
            } else if batch {
                batchBody
            } else {
                ContentUnavailableView("Couldn’t inspect the link", systemImage: "exclamationmark.circle",
                                       description: Text(session.error ?? "Try the link again."))
                    .frame(height: 145)
            }
            Divider()
            bottom
        }
        .frame(width: 500)
        .background(.background)
        .task { await session.inspect() }
        .onDisappear { action?.cancel() }
        .onExitCommand { dismiss() }
        .alert("Download already exists", isPresented: Binding(get: { duplicate != nil }, set: { if !$0 { duplicate = nil } }), presenting: duplicate) { job in
            Button("Reveal") {
                Task {
                    let matches = await model.queue.duplicates(of: job)
                    if let record = matches.saved { model.reveal(record) }
                    else { model.notice = "This item is already in the queue." }
                    dismiss()
                }
            }
            Button("Save Another") { action = Task { await submitOne(job, another: true) } }
            Button("Skip", role: .cancel) { dismiss() }
        } message: { job in Text(job.item.title) }
    }

    private func single(_ item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ArtworkView(url: model.preferences.showArtwork ? item.thumbnail : nil,
                            duration: item.duration, audio: item.preferredFormat?.hasVideo != true, cache: model.thumbnails,
                            width: 96, height: 58)
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                        .accessibilityIdentifier("inspected-title")
                    Text([item.creator, session.addresses.first?.host, item.preferredFormat?.quality]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if let playlist = item.playlistAddress {
                Button("Review Playlist", systemImage: "list.bullet") { load(playlist, page: 0) }
                    .disabled(session.loading)
            }
            VStack(spacing: 9) {
                presetRow
                sheetRow("Format") {
                    Picker("Format", selection: $options.output) {
                        ForEach(OutputFormat.allCases) { output in Text(output.title).tag(output) }
                    }
                    .labelsHidden()
                    .accessibilityLabel("Output format")
                    .onChange(of: options.output) { _, output in
                        options.audioOnly = output.audioOnly
                    }
                }
                if !options.audioOnly, !options.output.audioOnly, item.formats.contains(where: \.hasVideo) {
                    sheetRow("Quality") {
                        Picker("Quality", selection: $options.videoID) {
                            Text("Best available").tag(String?.none)
                            ForEach(videoFormats(item)) { format in Text(format.label).tag(Optional(format.id)) }
                        }
                        .labelsHidden()
                        .accessibilityLabel("Quality")
                    }
                }
                folderRow
            }
            DisclosureGroup("Advanced", isExpanded: $advanced) {
                advancedControls(item)
                    .padding(.top, 10)
            }
            if let plan = try? plan(for: item) {
                let encoders = [plan.videoEncoder, plan.audioEncoder].compactMap { $0 }
                if !encoders.isEmpty {
                    Label("Converts with \(encoders.joined(separator: " and ")). This uses more time and CPU.", systemImage: "film.stack")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let size = plan.estimatedBytes {
                    Text("Estimated transfer \(MediaDisplay.bytes(size))")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: item.id, initial: true) { _, _ in
            trimEnd = item.duration ?? 0
        }
    }

    private func advancedControls(_ item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if item.formats.contains(where: \.hasAudio) {
                sheetRow("Audio track") {
                    Picker("Audio track", selection: $options.audioID) {
                        Text("Automatic").tag(String?.none)
                        ForEach(audioFormats(item)) { format in Text(format.label).tag(Optional(format.id)) }
                    }.labelsHidden().accessibilityLabel("Audio track")
                }
            }
            if options.output == .original {
                Toggle("Extract audio only", isOn: $options.audioOnly)
                    .onChange(of: options.audioOnly) { _, enabled in if enabled { options.videoID = nil } }
            }
            Toggle("Allow encoding when the source needs conversion", isOn: $options.allowConversion)
            if !item.captions.isEmpty {
                sheetRow("Captions") {
                    Picker("Captions", selection: $options.caption) {
                        Text("None").tag(CaptionTrack?.none)
                        ForEach(item.captions.prefix(150)) { track in
                            Text("\(track.name ?? track.language)\(track.automatic ? " · Automatic" : "")").tag(Optional(track))
                        }
                    }.labelsHidden().accessibilityLabel("Captions")
                }
                if options.caption != nil { Toggle("Embed captions when supported", isOn: $options.embedCaption) }
            }
            Toggle("Save artwork", isOn: $options.artwork)
            Toggle("Write title and creator metadata", isOn: $options.metadata)
            if let duration = item.duration, duration.isFinite, duration > 0 {
                Toggle("Trim source", isOn: $trim)
                if trim {
                    if !item.chapters.isEmpty {
                        Menu("Use Chapter") {
                            ForEach(item.chapters.prefix(100)) { chapter in
                                Button(chapter.title ?? "Chapter at \(chapter.start.formatted(.number.precision(.fractionLength(1)))) s") {
                                    trimStart = chapter.start
                                    trimEnd = chapter.end
                                }
                            }
                        }.fixedSize()
                    }
                    HStack {
                        Text("Start (s)")
                        TextField("Start (s)", value: $trimStart, format: .number).labelsHidden().frame(width: 65)
                        Text("End (s)")
                        TextField("End (s)", value: $trimEnd, format: .number).labelsHidden().frame(width: 65)
                        Spacer()
                    }.font(.callout)
                    Picker("Trim mode", selection: $accurate) {
                        Text("Accurate").tag(true)
                        Text("Fast").tag(false)
                    }.pickerStyle(.segmented)
                    Text(accurate ? "Encodes the selected range. Enable conversion to continue."
                         : "Copies streams from a nearby keyframe. Start time can vary.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            sheetRow("Filename") {
                Picker("Filename", selection: $options.naming) {
                    ForEach(FileNaming.allCases) { Text($0.label).tag($0) }
                }.labelsHidden().accessibilityLabel("Filename")
            }
            Stepper("Maximum attempts: \(options.retries)", value: $options.retries, in: 1...3)
            scheduleOptions
        }
        .font(.system(size: 12))
    }

    private var scheduleOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Schedule download", isOn: $scheduled)
            if scheduled {
                DatePicker("Start", selection: $scheduledDate, in: Date.now...)
                Text("fetchr starts scheduled downloads while open. Missed downloads run when it reopens.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var presetRow: some View {
        sheetRow("Preset") {
            Menu {
                ForEach(model.preferences.presets) { preset in
                    Button(preset.name) { options = preset.options }
                }
                if model.preferences.presets.isEmpty { Text("Create presets in Settings") }
            } label: {
                Label("Choose Preset", systemImage: "slider.horizontal.3")
            }
        }
    }

    private var folderRow: some View {
        sheetRow("Save to") {
            Button {
                if let folder = model.chooseFolder(current: session.destination) { session.destination = folder }
            } label: {
                Label(session.destination.folder.lastPathComponent, systemImage: "folder")
                    .lineLimit(1)
            }
            .help("Choose destination for this download")
        }
    }

    private func sheetRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var batchBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let playlist = session.playlist {
                HStack {
                    Button("Select Page") {
                        for entry in playlist { if let address = entry.address { session.selectedEntries[entry.id] = address } }
                    }
                    Button("Clear Selection") { session.selectedEntries = [:] }
                    Button("Select Range…") { rangeVisible.toggle() }
                    Spacer()
                    Text("\(session.selectedEntries.count) selected").foregroundStyle(.secondary)
                }.buttonStyle(.borderless)
                if rangeVisible {
                    HStack {
                        Text("From")
                        TextField("First item", value: $firstIndex, format: .number).frame(width: 54)
                        Text("to")
                        TextField("Last item", value: $lastIndex, format: .number).frame(width: 54)
                        Button("Select") { selectRange() }
                        Spacer()
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(playlist) { entry in
                            Toggle(isOn: Binding(
                                get: { session.selectedEntries[entry.id] != nil },
                                set: { session.selectedEntries[entry.id] = $0 ? entry.address : nil }
                            )) {
                                HStack {
                                    Text("\(entry.id)").monospacedDigit().foregroundStyle(.secondary)
                                    Text(entry.title).lineLimit(1)
                                    Spacer()
                                    if entry.address == nil { Text("Unavailable").foregroundStyle(.secondary) }
                                }
                            }
                            .disabled(entry.address == nil)
                            .padding(.vertical, 5)
                            Divider()
                        }
                    }
                }.frame(height: 168)
                HStack {
                    Button("Previous", systemImage: "chevron.left") {
                        if let source = session.playlistSource { load(source, page: session.page - 1) }
                    }.disabled(session.loading || session.page == 0)
                    Spacer()
                    Text("Page \(session.page + 1)").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Next", systemImage: "chevron.right") {
                        if let source = session.playlistSource { load(source, page: session.page + 1) }
                    }.disabled(session.loading || playlist.count < 100 || (session.playlistCount ?? .max) <= (session.page + 1) * 100 || session.page >= 9)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(session.addresses, id: \.self) { address in
                            Toggle(isOn: Binding(get: { session.selectedLinks.contains(address) }, set: {
                                if $0 { session.selectedLinks.insert(address) } else { session.selectedLinks.remove(address) }
                            })) {
                                Text((address.host ?? "Link") + address.path).lineLimit(1)
                            }
                        }
                    }
                }.frame(maxHeight: 160)
            }
            presetRow
            sheetRow("Format") { Text(options.audioOnly ? "Original Audio" : options.output.title).font(.callout) }
            folderRow
            Toggle("Save duplicate downloads as separate files", isOn: $saveDuplicates)
            scheduleOptions
        }
        .font(.system(size: 12))
        .padding(19)
    }

    private var bottom: some View {
        let validation = session.item.flatMap { item -> String? in
            do { _ = try plan(for: item); return nil } catch { return error.localizedDescription }
        }
        let message = session.error ?? validation
        let count = session.playlist != nil ? session.selectedEntries.count : session.selectedLinks.count
        return VStack(alignment: .leading, spacing: 10) {
            if let message, session.item != nil || batch {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("download-issue")
            }
            HStack {
                if session.loading && (batch || session.item != nil) {
                    ProgressView().controlSize(.small)
                    Text(session.loadingText).font(.callout).foregroundStyle(.secondary)
                } else if model.privateSession {
                    Label("Private Session", systemImage: "eye.slash").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(session.loading ? "Cancel" : "Close") { dismiss() }.keyboardShortcut(.cancelAction)
                if batch || session.item != nil {
                    Button(batch ? "Add \(count) Downloads" : scheduled ? "Schedule" : "Download") {
                        if let item = session.item, let plan = try? plan(for: item), let source = session.addresses.first {
                            let job = makeJob(item: item, plan: plan, source: source)
                            action = Task { await submitOne(job, another: false) }
                        } else if batch { action = Task { await submitBatch() } }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.loading || (batch ? count == 0 : validation != nil))
                    .accessibilityIdentifier("confirm-download")
                } else if !session.loading {
                    Button("Try Again") { action = Task { await session.inspect() } }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(.horizontal, 21)
        .padding(.vertical, 14)
    }

    private func videoFormats(_ item: MediaItem) -> [MediaFormat] {
        var seen = Set<String>()
        return item.formats.reversed().filter { $0.hasVideo && seen.insert($0.id).inserted }
    }

    private func audioFormats(_ item: MediaItem) -> [MediaFormat] {
        var seen = Set<String>()
        return item.formats.reversed().filter { $0.hasAudio && seen.insert($0.id).inserted }
    }

    private func plan(for item: MediaItem) throws -> MediaPlan {
        var choices = options
        choices.clip = trim ? MediaClip(start: trimStart, end: trimEnd, accurate: accurate) : nil
        if choices.caption == nil { choices.embedCaption = false }
        return try MediaPlan(item: item, options: choices, encoders: session.engine.tools.encoders)
    }

    private func makeJob(item: MediaItem, plan: MediaPlan, source: URL) -> DownloadJob {
        DownloadJob(source: source, item: item, plan: plan, destination: session.destination,
                    scheduled: scheduled ? scheduledDate : nil, privateSession: model.privateSession)
    }

    private func submitOne(_ job: DownloadJob, another: Bool) async {
        do {
            try await model.queue.enqueue(job, saveAnother: another)
            didAdd()
            dismiss()
        } catch FetchrError.duplicate {
            duplicate = job
        } catch {
            session.error = error.localizedDescription
        }
    }

    private func submitBatch() async {
        session.loading = true
        session.error = nil
        defer { session.loading = false }
        let addresses = session.playlist == nil ? session.addresses.filter(session.selectedLinks.contains)
            : session.selectedEntries.sorted(by: { $0.key < $1.key }).map(\.value)
        var skip = 0
        var failures = 0
        var lastError: String?
        for (index, address) in addresses.enumerated() {
            if Task.isCancelled { return }
            session.loadingText = "Inspecting \(index + 1) of \(addresses.count)"
            do {
                guard case .item(let item) = try await session.engine.inspect(MediaRequest(address.absoluteString)) else {
                    throw FetchrError.invalidSelection
                }
                try Task.checkCancellation()
                let job = makeJob(item: item, plan: try plan(for: item), source: address)
                try await model.queue.enqueue(job, saveAnother: saveDuplicates)
                session.queuedCount += 1
            } catch FetchrError.duplicate { skip += 1 }
            catch is CancellationError { return }
            catch { failures += 1; lastError = error.localizedDescription }
        }
        if skip > 0 || failures > 0 {
            session.error = "\(session.queuedCount) added, \(skip) duplicates, \(failures) unavailable." + (lastError.map { " " + $0 } ?? "")
        } else {
            didAdd()
            dismiss()
        }
    }

    private func load(_ url: URL, page: Int) {
        action?.cancel()
        action = Task { await session.load(url, page: page) }
    }

    private func selectRange() {
        guard let url = session.playlistSource, (1...1_000).contains(firstIndex), (firstIndex...1_000).contains(lastIndex) else {
            session.error = "Enter a range between 1 and 1,000."
            return
        }
        let range = firstIndex...lastIndex
        action?.cancel()
        action = Task {
            session.loading = true
            session.loadingText = "Selecting playlist items"
            defer { session.loading = false }
            do {
                let request = try MediaRequest(url.absoluteString)
                for start in stride(from: range.lowerBound, through: range.upperBound, by: 100) {
                    try Task.checkCancellation()
                    let end = min(start + 99, range.upperBound)
                    if case .playlist(_, let entries, _) = try await session.engine.inspect(request, page: start...end) {
                        for entry in entries { if let address = entry.address { session.selectedEntries[entry.id] = address } }
                    }
                }
                rangeVisible = false
            } catch is CancellationError { }
            catch { session.error = error.localizedDescription }
        }
    }
}
