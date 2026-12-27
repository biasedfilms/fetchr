import AppKit
import SwiftUI

@main
struct FetchrApp: App {
    @NSApplicationDelegateAdaptor(FetchrDelegate.self) private var delegate
    @State private var model = AppModel()

    private var initialWindowWidth: CGFloat {
        #if DEBUG
        if let value = ProcessInfo.processInfo.environment["FETCHR_TEST_WIDTH"],
           let width = Double(value), (500...1_200).contains(width) { return width }
        #endif
        return 636
    }

    var body: some Scene {
        Window("fetchr", id: "main") {
            MainWindow(model: model)
                .task {
                    delegate.model = model
                    model.start()
                }
        }
        .defaultSize(width: initialWindowWidth, height: 476)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About fetchr") { model.about() }
            }
            CommandGroup(after: .newItem) {
                Button("Add Link") { model.focusRequest += 1 }
                    .keyboardShortcut("l")
                Button("Pause All") { Task { await model.queue.pauseAll(true) } }
                Button("Resume All") { Task { await model.queue.pauseAll(false) } }
            }
        }

        Settings {
            SettingsView(model: model)
        }

        MenuBarExtra("fetchr", systemImage: "arrow.down.to.line", isInserted: Binding(
            get: { model.preferences.menuBar },
            set: { value in
                if model.preferences.menuBar != value { model.preferences.menuBar = value }
            }
        )) {
            MenuBarContents(model: model)
        }
    }
}

private struct MenuBarContents: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.activeCount == 1 ? "1 active download" : "\(model.activeCount) active downloads")
        if model.aggregateSpeed > 0 { Text(MediaDisplay.bytes(Int64(model.aggregateSpeed)) + "/s") }
        if let next = model.snapshot.jobs.compactMap({ $0.retryDate ?? ($0.phase == .scheduled ? $0.scheduled : nil) }).min() {
            Text("Next: \(next.formatted(date: .abbreviated, time: .shortened))")
        }
        Divider()
        Button("Open fetchr") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button(model.snapshot.hold ? "Resume All" : "Pause All") {
            Task { await model.queue.pauseAll(!model.snapshot.hold) }
        }
        .disabled(model.snapshot.jobs.isEmpty && !model.snapshot.hold)
        SettingsLink()
        Divider()
        Button("Quit fetchr") { NSApp.terminate(nil) }
    }
}

@MainActor
final class FetchrDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var quitting = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, !quitting else { return .terminateNow }
        if model.activeCount > 0 {
            let alert = NSAlert()
            alert.messageText = "Downloads are still running"
            alert.informativeText = "Keep fetchr running, or save the queue and quit. Private session jobs are discarded."
            alert.addButton(withTitle: "Keep Running")
            alert.addButton(withTitle: "Save Queue and Quit")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        quitting = true
        Task {
            await model.queue.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
