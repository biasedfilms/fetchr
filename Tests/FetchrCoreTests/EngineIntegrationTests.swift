import Darwin
import FetchrCore
import Foundation
import os
import Testing

private var python: URL { URL(fileURLWithPath: "/usr/bin/python3") }
private var fixtures: URL { Bundle.module.resourceURL!.appendingPathComponent("Fixtures") }

struct SyntheticMedia {
    let root: URL
    let tools: Toolchain
    var clip: URL { root.appendingPathComponent("original.mp4") }
    var destination: URL { root.appendingPathComponent("Saved 🎬 and spaces") }

    static func create() async throws -> SyntheticMedia {
        let report = await ToolDiscovery().inspect()
        let tools = try #require(report.toolchain, "Install yt-dlp and FFmpeg for integration tests")
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("fetchr-tests-\(UUID().uuidString)")
        let media = SyntheticMedia(root: root, tools: tools)
        try FileManager.default.createDirectory(at: media.destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let args = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
                    "-f", "lavfi", "-i", "sine=frequency=470:sample_rate=48000", "-t", "6",
                    "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", media.clip.path]
        let result = try await ToolProcess.run(tools.converter, args)
        try #require(result.status == 0)
        return media
    }

    func withServer<Result>(_ body: (URL) async throws -> Result) async throws -> Result {
        let port = root.appendingPathComponent("port")
        let server = Task {
            try await ToolProcess.run(python, [fixtures.appendingPathComponent("loopback.py").path, root.path, port.path])
        }
        defer { server.cancel() }
        do {
            let base = try await waitForPort(port)
            let result = try await body(base)
            server.cancel()
            _ = await server.result
            return result
        } catch {
            server.cancel()
            _ = await server.result
            throw error
        }
    }

    private func waitForPort(_ port: URL) async throws -> URL {
        for _ in 0..<100 {
            if let value = try? String(contentsOf: port, encoding: .utf8),
               let number = Int(value), let base = URL(string: "http://127.0.0.1:\(number)") { return base }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw FetchrError.transient
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

@Test func processParsesSplitUnicodeAndBoundsStderr() async throws {
    let lines = OSAllocatedUnfairLock(initialState: [String]())
    let result = try await ToolProcess.run(python, [fixtures.appendingPathComponent("process_fixture.py").path, "streams"]) { line in
        lines.withLock { $0.append(line) }
    }
    #expect(result.status == 0)
    #expect(result.diagnostics.count == 65_536)
    #expect(lines.withLock { $0 } == ["Manado 🌊", "last"])
}

@Test func processCancelsOwnedGroupAndRejectsOversizedOutput() async throws {
    let script = fixtures.appendingPathComponent("process_fixture.py").path
    await #expect(throws: ToolProcessError.oversizedOutput) {
        _ = try await ToolProcess.run(python, [script, "overflow"], outputLimit: 1_000)
    }
    let pid = OSAllocatedUnfairLock(initialState: Int32(0))
    let task = Task {
        try await ToolProcess.run(python, [script, "child"]) { line in
            pid.withLock { $0 = Int32(line) ?? 0 }
        }
    }
    for _ in 0..<100 where pid.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(20)) }
    let child = pid.withLock { $0 }
    try #require(child > 0)
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    for _ in 0..<100 where kill(child, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(kill(child, 0) == -1)
}

@Test func richProgressToleratesUnknownNumbers() throws {
    let record = try #require(EngineEvent(line: #"F_EVENT {"status":"downloading","downloaded_bytes":200,"total_bytes":"NA","total_bytes_estimate":400,"speed":123.5,"eta":0,"fragment_index":2,"fragment_count":9}"#))
    guard case .progress(let event) = record else { Issue.record("Expected structured progress"); return }
    #expect(event.fraction == 0.5)
    #expect(event.total == nil)
    #expect(event.eta == 0)
    #expect(event.fragment == 2)
}

@Test func originalLoopbackTransferPublishesAndPersists() async throws {
    let media = try await SyntheticMedia.create()
    defer { media.clean() }
    try await media.withServer { base in
        let request = try MediaRequest(base.appendingPathComponent("original.mp4").absoluteString)
        let engine = MediaEngine(tools: media.tools)
        guard case .item(let item) = try await engine.inspect(request) else { throw FetchrError.invalidMetadata }
        #expect(item.title.contains("original"))
        #expect(item.duration == 6)
        let plan = try MediaPlan(item: item, options: .init(), encoders: media.tools.encoders)
        let library = media.root.appendingPathComponent("Library/Queue.json")
        let queue = QueueCoordinator(store: QueueStore(location: library), engine: engine)
        await queue.start()
        let job = DownloadJob(source: request.url, item: item, plan: plan, destination: DownloadDestination(folder: media.destination))
        let updates = await queue.updates()
        let count = Task {
            var count = 0
            for await event in updates {
                if case .progress(let id, let event) = event, id == job.id, (event.downloaded ?? 0) > 0 { count += 1 }
                if case .completed = event { return count }
            }
            return count
        }
        defer { count.cancel() }
        try await queue.enqueue(job)
        let saved = try await finished(queue)
        #expect(await count.value > 0)
        let info = try await engine.validate(saved.file, plan: plan)
        #expect(info.video?.codec_name == "h264")
        #expect(info.audio?.codec_name == "aac")
        #expect(try Data(contentsOf: saved.file) == Data(contentsOf: media.clip))
        let fresh = QueueCoordinator(store: QueueStore(location: library))
        await fresh.start()
        #expect(await fresh.current().history.first?.file == saved.file)
        await fresh.removeHistory()
        #expect(FileManager.default.fileExists(atPath: saved.file.path))
    }
}

@Test func everyContainerAndAccurateTrim() async throws {
    let media = try await SyntheticMedia.create()
    defer { media.clean() }
    try await media.withServer { base in
        let engine = MediaEngine(tools: media.tools)
        let source = try MediaRequest(base.appendingPathComponent("original.mp4").absoluteString)
        guard case .item(let item) = try await engine.inspect(source) else { throw FetchrError.invalidMetadata }
        for format in OutputFormat.allCases {
            var options = MediaOptions()
            options.output = format
            options.allowConversion = true
            let plan = try MediaPlan(item: item, options: options, encoders: media.tools.encoders)
            let stage = try StagedFiles(destination: media.destination, stagingID: UUID())
            defer { stage.clean() }
            let prepared = try await engine.transfer(source, plan: plan, stage: stage, bytesPerSecond: nil) { _ in }
            let file = try await engine.process(prepared, item: item, plan: plan, stage: stage)
            let info = try await engine.validate(file, plan: plan)
            #expect(file.pathExtension == plan.ext)
            #expect(info.audio != nil)
            #expect((info.video == nil) == format.audioOnly)
        }

        var options = MediaOptions()
        options.output = .mp4
        options.clip = MediaClip(start: 1.2, end: 3.7)
        #expect(throws: FetchrError.incompatible) { try MediaPlan(item: item, options: options, encoders: media.tools.encoders) }
        options.allowConversion = true
        let plan = try MediaPlan(item: item, options: options, encoders: media.tools.encoders)
        let stage = try StagedFiles(destination: media.destination, stagingID: UUID())
        defer { stage.clean() }
        let prepared = try await engine.transfer(source, plan: plan, stage: stage, bytesPerSecond: nil) { _ in }
        let file = try await engine.process(prepared, item: item, plan: plan, stage: stage)
        let info = try await engine.validate(file, plan: plan)
        #expect(abs((info.duration ?? 0) - 2.5) <= 1.0 / 24 + 0.07)
    }
}

func finished(_ queue: QueueCoordinator, count: Int = 1) async throws -> HistoryRecord {
    for _ in 0..<240 {
        let snapshot = await queue.current()
        if snapshot.history.count >= count, let history = snapshot.history.first { return history }
        if let failure = snapshot.jobs.first(where: { $0.phase == .failed }) {
            Issue.record("Job failed: \(failure.issue ?? "unknown")")
            throw FetchrError.engine
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    throw ToolProcessError.timeout
}

@Test func realHTTPPauseRangeAndServerFailures() async throws {
    let media = try await SyntheticMedia.create()
    defer { media.clean() }
    try await media.withServer { base in
        let engine = MediaEngine(tools: media.tools)
        let normal = try MediaRequest(base.appendingPathComponent("slow/original.mp4").absoluteString)
        guard case .item(let item) = try await engine.inspect(normal) else { throw FetchrError.invalidMetadata }
        let plan = try MediaPlan(item: item, options: .init(), encoders: media.tools.encoders)
        #expect(plan.resumable)
        let destination = DownloadDestination(folder: media.destination)
        let queue = QueueCoordinator(store: QueueStore(), engine: engine)
        await queue.start()
        await queue.configure(concurrency: 1, bytesPerSecond: 128_000)
        let job = DownloadJob(source: normal.url, item: item, plan: plan, destination: destination)
        try await queue.enqueue(job)
        for _ in 0..<100 {
            if await queue.current().jobs.first?.progress?.downloaded ?? 0 >= 4_096 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        await queue.pause(job.id)
        for _ in 0..<100 {
            if await queue.current().jobs.first?.phase == .paused { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await queue.current().jobs.first?.phase == .paused)
        let stage = try StagedFiles(destination: destination.folder, stagingID: job.stagingID)
        let partial = stage.directory.appendingPathComponent("v/media.mp4.part")
        #expect(FileManager.default.fileExists(atPath: partial.path))
        await queue.resume(job.id)
        let record = try await finished(queue)
        #expect(try Data(contentsOf: record.file) == Data(contentsOf: media.clip))

        let noRange = try MediaRequest(base.appendingPathComponent("no-range/original.mp4").absoluteString)
        guard case .item(let unseekable) = try await engine.inspect(noRange) else { throw FetchrError.invalidMetadata }
        #expect(!(try MediaPlan(item: unseekable, options: .init(), encoders: media.tools.encoders)).resumable)

        let denied = try MediaRequest(base.appendingPathComponent("denied/original.mp4").absoluteString)
        await #expect(throws: FetchrError.denied) { try await engine.inspect(denied) }
        let unavailable = try MediaRequest(base.appendingPathComponent("unavailable/original.mp4").absoluteString)
        await #expect(throws: FetchrError.transient) { try await engine.inspect(unavailable) }
        let broken = try MediaRequest(base.appendingPathComponent("disconnect/original.mp4").absoluteString)
        let interrupted = try StagedFiles(destination: media.destination, stagingID: UUID())
        defer { interrupted.clean() }
        await #expect(throws: FetchrError.transient) {
            try await engine.transfer(broken, plan: plan, stage: interrupted, bytesPerSecond: nil) { _ in }
        }
    }
}

@Test func missingInvalidOldAndMovedExecutables() async throws {
    let dir = URL.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("fetchr-tools-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let tool = dir.appendingPathComponent("yt-dlp")
    let discovery = ToolDiscovery(directories: [dir])
    let missing = await discovery.inspect().checks.first { $0.kind == .downloader }
    #expect(missing?.path == nil)
    try Data("invalid executable".utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
    let bad = await discovery.inspect(overrides: [.downloader: tool]).checks.first { $0.kind == .downloader }
    #expect(bad?.ready == false)
    try Data("#!/bin/sh\nprintf '2024.01.01\\n'\n".utf8).write(to: tool)
    let old = await discovery.inspect(overrides: [.downloader: tool]).checks.first { $0.kind == .downloader }
    #expect(old?.version == "2024.01.01")
    #expect(old?.ready == false)
    try Data("#!/bin/sh\nprintf '2026.12.12\\n'\n".utf8).write(to: tool)
    let moved = dir.appendingPathComponent("relocated")
    try FileManager.default.moveItem(at: tool, to: moved)
    let stale = await discovery.inspect(overrides: [.downloader: tool]).checks.first { $0.kind == .downloader }
    #expect(stale?.ready == false)
    let recovered = await discovery.inspect(overrides: [.downloader: moved]).checks.first { $0.kind == .downloader }
    #expect(recovered?.ready == true)
}

@Test func largePlaylistAndStreamInventory() async throws {
    let media = try await SyntheticMedia.create()
    defer { media.clean() }
    let engine = try fixtureEngine(media)
    try await media.withServer { base in
        let request = try MediaRequest(base.appendingPathComponent("playlist").absoluteString)
        var reviewed = [PlaylistEntry]()
        for page in 0..<10 {
            guard case .playlist(let title, let entries, let count) = try await engine.inspect(request, page: (page * 100 + 1)...(page * 100 + 100))
            else { Issue.record("Expected a playlist"); return }
            #expect(title == "Loopback 1000")
            #expect(count == 1_000)
            #expect(entries.count == 100)
            #expect(entries.first?.id == page * 100 + 1)
            reviewed.append(contentsOf: entries)
        }
        #expect(Set(reviewed.map(\.id)).count == 1_000)
        #expect(reviewed.filter { $0.address == nil }.count == 76)
        #expect(reviewed[5].address == reviewed[6].address)
        let address = try #require(reviewed[936].address)
        guard case .item(let item) = try await engine.inspect(MediaRequest(address.absoluteString)) else { throw FetchrError.invalidMetadata }
        #expect(item.formats.last?.quality == "8K · 4320p")
        #expect(item.captions.map(\.automatic) == [false, true])
        #expect(item.chapters.first?.start == 1.2)
    }
}

@Test func selectedLanguageChapterAndExtrasWithRealFFmpeg() async throws {
    let media = try await SyntheticMedia.create()
    defer { media.clean() }
    let engine = try fixtureEngine(media)
    let encoder = media.tools.converter
    let root = media.root
    let source = media.clip.path
    let creates: [[String]] = [
        ["-i", source, "-an", "-c:v", "copy", root.appendingPathComponent("video.mp4").path],
        ["-i", source, "-vn", "-c:a", "copy", "-metadata:s:a:0", "language=eng", root.appendingPathComponent("english.m4a").path],
        ["-f", "lavfi", "-i", "sine=frequency=770:sample_rate=48000", "-t", "6", "-c:a", "aac",
         "-metadata:s:a:0", "language=ind", root.appendingPathComponent("indonesian.m4a").path],
        ["-f", "lavfi", "-i", "color=c=blue:size=120x90", "-frames:v", "1", "-update", "1", root.appendingPathComponent("cover.jpg").path],
        ["-f", "lavfi", "-i", "color=c=blue:size=7680x4320:rate=1", "-frames:v", "1",
         "-c:v", "libx264", "-threads", "2", "-preset", "ultrafast", root.appendingPathComponent("8k.mp4").path]
    ]
    for args in creates { #expect(try await ToolProcess.run(encoder, ["-v", "error"] + args).status == 0) }
    try Data("WEBVTT\n\n00:00:00.500 --> 00:00:02.000\nSynthetic caption\n".utf8)
        .write(to: root.appendingPathComponent("captions.vtt"))

    try await media.withServer { base in
        let source = try MediaRequest(base.appendingPathComponent("item/selected").absoluteString)
        guard case .item(let item) = try await engine.inspect(source) else { throw FetchrError.invalidMetadata }
        var options = MediaOptions()
        options.videoID = "v180"
        options.audioID = "a-id"
        options.caption = try #require(item.captions.first)
        options.embedCaption = true
        options.artwork = true
        options.metadata = true
        let combined = try await render(options, source: source, item: item, engine: engine, destination: media.destination)
        #expect(combined.info.audio?.tags?["language"] == "ind" || combined.info.audio?.tags?["LANGUAGE"] == "ind")
        #expect(combined.info.video?.height == 180)
        #expect(combined.info.caption?.codec_name == "subrip")
        #expect(combined.info.format.tags?["title"] == item.title)
        #expect(combined.artworkFound)

        options.caption = nil
        options.embedCaption = false
        options.artwork = false
        options.allowConversion = true
        let chapter = try #require(item.chapters.first)
        options.clip = MediaClip(start: chapter.start, end: chapter.end)
        let trimmed = try await render(options, source: source, item: item, engine: engine, destination: media.destination)
        #expect(abs((trimmed.info.duration ?? 0) - 2.5) < 0.11)
        options.clip = MediaClip(start: chapter.start, end: chapter.end, accurate: false)
        let fast = try await render(options, source: source, item: item, engine: engine, destination: media.destination)
        #expect((fast.info.duration ?? 0) > 0)

        options.clip = nil
        options.videoID = "v4320"
        let uhd = try await render(options, source: source, item: item, engine: engine, destination: media.destination)
        #expect(uhd.info.video?.width == 7680)
        #expect(uhd.info.video?.height == 4320)
        options.videoID = nil
        options.output = .m4a
        options.artwork = true
        let audio = try await render(options, source: source, item: item, engine: engine, destination: media.destination)
        #expect(audio.info.video == nil)
        #expect(audio.artworkFound)
        #expect(audio.info.streams.contains { $0.disposition?["attached_pic"] == 1 })
    }
}

private func fixtureEngine(_ media: SyntheticMedia) throws -> MediaEngine {
    let shim = media.root.appendingPathComponent("fixture-engine")
    try FileManager.default.copyItem(at: fixtures.appendingPathComponent("extractor_fixture.py"), to: shim)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shim.path)
    return MediaEngine(tools: Toolchain(downloader: shim, converter: media.tools.converter,
                                       probe: media.tools.probe, encoders: media.tools.encoders))
}

private func render(_ options: MediaOptions, source: MediaRequest, item: MediaItem, engine: MediaEngine,
                    destination: URL) async throws -> (info: StreamProbe, artworkFound: Bool) {
    let plan = try MediaPlan(item: item, options: options, encoders: engine.tools.encoders)
    let stage = try StagedFiles(destination: destination, stagingID: UUID())
    defer { stage.clean() }
    let input = try await engine.transfer(source, plan: plan, stage: stage, bytesPerSecond: nil) { _ in }
    let output = try await engine.process(input, item: item, plan: plan, stage: stage)
    let info = try await engine.validate(output, plan: plan)
    return (info, input.artwork != nil)
}
