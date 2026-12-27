import FetchrCore
import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var tab = Tab.general
    @State private var editing: Preset?
    @State private var updatingPreset = false
    @State private var selectedPreset: UUID?
    private enum Tab { case general, downloads, tools }

    var body: some View {
        TabView(selection: $tab) {
            general.tabItem { Label("General", systemImage: "gearshape") }.tag(Tab.general)
            downloads.tabItem { Label("Downloads", systemImage: "arrow.down.to.line") }.tag(Tab.downloads)
            tools.tabItem { Label("Tools", systemImage: "wrench.and.screwdriver") }.tag(Tab.tools)
        }
        .frame(width: 540, height: 460)
        .onAppear {
            model.start()
            if model.toolReport?.toolchain == nil { tab = .tools }
        }
        .sheet(item: $editing) { preset in
            PresetEditor(preset: preset) { changed in
                if updatingPreset, let index = model.preferences.presets.firstIndex(where: { $0.id == changed.id }) {
                    model.preferences.presets[index] = changed
                } else {
                    model.preferences.presets.append(changed)
                }
                selectedPreset = changed.id
            }
        }
    }

    private var general: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance", selection: $model.preferences.appearance) {
                    ForEach(Preferences.Appearance.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented)
                Toggle("Show fetchr in the menu bar", isOn: $model.preferences.menuBar)
                Toggle("Show source artwork", isOn: $model.preferences.showArtwork)
            }
            Section("Privacy") {
                Toggle("Clipboard link suggestions while fetchr is active", isOn: $model.preferences.clipboard)
                    .onChange(of: model.preferences.clipboard) { _, enabled in
                        if enabled { model.clipboardActivated() } else { model.clipboardDeactivated() }
                    }
                Toggle("Notify when downloads finish", isOn: Binding(
                    get: { model.preferences.notifications }, set: { model.notificationsChanged($0) }
                ))
                Toggle("Private session", isOn: $model.privateSession)
                Text("Private downloads leave no history and cannot resume after quitting. Saved files stay in place.")
                    .font(.callout).foregroundStyle(.secondary)
                Picker("Keep history", selection: $model.preferences.retentionDays) {
                    Text("Until cleared").tag(0)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                }
                .onChange(of: model.preferences.retentionDays) { _, days in Task { await model.queue.retainHistory(days: days) } }
            }
            Section("Updates") {
                LabeledContent("App updates", value: "Unavailable for this local build")
            }
        }.formStyle(.grouped)
    }

    private var downloads: some View {
        Form {
            Section("Destination") {
                LabeledContent("Save files to") {
                    Button(model.preferences.destination.folder.lastPathComponent, systemImage: "folder") {
                        if let folder = model.chooseFolder(current: model.preferences.destination) { model.preferences.folder = folder }
                    }
                    .help(model.preferences.destination.folder.path)
                }
                if model.preferences.folder != nil {
                    Button("Restore Downloads Folder") { model.preferences.folder = nil }
                }
            }
            Section("Queue") {
                Picker("Simultaneous downloads", selection: Binding(get: { model.snapshot.concurrency }, set: { count in
                    Task { await model.queue.configure(concurrency: count, bytesPerSecond: model.snapshot.bytesPerSecond) }
                })) {
                    ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                }
                Picker("Bandwidth per transfer", selection: Binding(get: { model.snapshot.bytesPerSecond ?? 0 }, set: { rate in
                    Task { await model.queue.configure(concurrency: model.snapshot.concurrency, bytesPerSecond: rate) }
                })) {
                    Text("Unlimited").tag(0)
                    ForEach([256_000, 512_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000], id: \.self) { value in
                        Text(MediaDisplay.bytes(Int64(value)) + "/s").tag(value)
                    }
                }
                Text("One conversion runs at a time. Closing the window keeps your downloads running.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Presets") {
                Picker("Edit preset", selection: $selectedPreset) {
                    Text("Choose a preset").tag(UUID?.none)
                    ForEach(model.preferences.presets) { preset in Text(preset.name).tag(Optional(preset.id)) }
                }
                HStack {
                    Button("New…") {
                        updatingPreset = false
                        editing = Preset(name: "")
                    }
                    Button("Edit…") {
                        updatingPreset = true
                        editing = model.preferences.presets.first { $0.id == selectedPreset }
                    }.disabled(selectedPreset == nil)
                    Button("Delete", role: .destructive) {
                        model.preferences.presets.removeAll { $0.id == selectedPreset }
                        selectedPreset = nil
                    }.disabled(selectedPreset == nil)
                }
            }
        }.formStyle(.grouped)
    }

    private var tools: some View {
        Form {
            Section("Media Tools") {
                ForEach(ToolKind.allCases) { kind in
                    let check = model.toolReport?.checks.first { $0.kind == kind }
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(kind.rawValue).fontWeight(.medium)
                            Text(check?.version ?? (model.checkingTools || model.toolReport == nil ? "Checking…" : kind.optional ? "Optional" : "Unavailable"))
                                .font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Button("Locate…") { model.locateTool(kind) }
                                .accessibilityLabel("Locate \(kind.rawValue)")
                            if model.preferences.tools[kind] != nil {
                                Button("Automatic") { model.forgetTool(kind) }
                            }
                        }
                        if let path = check?.path?.path {
                            Text(path).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        }
                        if let issue = check?.issue {
                            Label(issue, systemImage: "exclamationmark.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
                Button("Recheck Tools") { Task { await model.recheckTools() } }
                    .disabled(model.checkingTools)
                    .accessibilityIdentifier("recheck-tools")
            }
            Section("Setup") {
                Text("Use Homebrew or the official project installers, then recheck. Deno supports extractors that require JavaScript. Some also need installed extractor components.")
                    .font(.callout).foregroundStyle(.secondary)
                if let homebrew = URL(string: "https://brew.sh"),
                   let downloader = URL(string: "https://github.com/yt-dlp/yt-dlp"),
                   let converter = URL(string: "https://ffmpeg.org/download.html") {
                    HStack(spacing: 16) {
                        Link("Homebrew", destination: homebrew)
                        Link("yt-dlp", destination: downloader)
                        Link("FFmpeg", destination: converter)
                    }
                }
            }
        }.formStyle(.grouped)
    }
}

private struct PresetEditor: View {
    @State var preset: Preset
    let save: (Preset) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Download Preset").font(.headline)
            TextField("Name", text: $preset.name)
            Picker("Format", selection: $preset.output) {
                ForEach(OutputFormat.allCases) { Text($0.title).tag($0) }
            }
            if preset.output == .original { Toggle("Extract audio only", isOn: $preset.audioOnly) }
            Toggle("Allow conversion", isOn: $preset.convert)
            Toggle("Save artwork", isOn: $preset.artwork)
            Toggle("Write metadata", isOn: $preset.metadata)
            Picker("Filename", selection: $preset.naming) {
                ForEach(FileNaming.allCases) { Text($0.label).tag($0) }
            }
            Stepper("Maximum attempts: \(preset.attempts)", value: $preset.attempts, in: 1...3)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    preset.name = MediaItem.displayText(preset.name, limit: 60)
                    save(preset)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
                    .disabled(MediaItem.displayText(preset.name).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 350)
    }
}
