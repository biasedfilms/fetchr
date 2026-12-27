import Darwin
@testable import FetchrCore
import Foundation
import os
import Testing

private actor ControlledEngine: EngineClient {
    let item: MediaItem
    var delay: Duration
    var attempts: [String] = []
    var rates: [Int] = []
    var active = 0
    var peak = 0
    var processing = 0
    var peakProcessing = 0
    var failures: [String: [FetchrError]] = [:]

    init(item: MediaItem, delay: Duration = .milliseconds(120)) {
        self.item = item
        self.delay = delay
    }

    func configure(_ path: String, failures: [FetchrError]) { self.failures[path] = failures }
    func inspect(_ source: MediaRequest, page: ClosedRange<Int>?) async throws -> Inspection { .item(item) }

    func transfer(_ source: MediaRequest, plan: MediaPlan, stage: StagedFiles, bytesPerSecond: Int?,
                  progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PreparedDownload {
        let key = source.url.lastPathComponent
        attempts.append(key)
        if let bytesPerSecond { rates.append(bytesPerSecond) }
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        let target = try stage.leafDirectory("v")
        let partial = target.appendingPathComponent("media.mp4.part")
        try Data(key.utf8).write(to: partial)
        progress(TransferProgress(status: "downloading", downloaded: 5, total: 20))
        try await Task.sleep(for: delay)
        if let list = failures[key], let first = list.first {
            failures[key] = Array(list.dropFirst())
            throw first
        }
        let file = target.appendingPathComponent("media.mp4")
        try FileManager.default.moveItem(at: partial, to: file)
        return PreparedDownload(files: [file])
    }

    func process(_ input: PreparedDownload, item: MediaItem, plan: MediaPlan, stage: StagedFiles) async throws -> URL {
        processing += 1
        peakProcessing = max(processing, peakProcessing)
        defer { processing -= 1 }
        try await Task.sleep(for: .milliseconds(90))
        return input.files[0]
    }

    func validate(_ file: URL, plan: MediaPlan) async throws -> StreamProbe {
        try JSONDecoder().decode(StreamProbe.self, from: Data(#"{"streams":[{"codec_type":"video"}],"format":{"duration":"3"}}"#.utf8))
    }
}

private struct QueueFixture {
    let root: URL
    let item: MediaItem
    let plan: MediaPlan
    let engine: ControlledEngine

    init(delay: Duration = .milliseconds(120)) throws {
        root = URL.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("fetchr-queue-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        item = MediaItem(id: "original", extractor: "fixture", title: "Manado", creator: nil, duration: 3, thumbnail: nil,
                         formats: [MediaFormat(id: "mp4", ext: "mp4", height: 1080, videoCodec: "h264", audioCodec: "aac", protocolName: "https")],
                         chapters: [], captions: [], playlistAddress: nil)
        plan = try MediaPlan(item: item, options: .init(), encoders: [])
        engine = ControlledEngine(item: item, delay: delay)
    }

    func job(_ name: String, scheduled: Date? = nil, privateSession: Bool = false, now: Date = .now) throws -> DownloadJob {
        var item = item
        item.id = name
        return DownloadJob(source: try MediaRequest("https://fixture.test/\(name)").url, item: item, plan: plan,
                           destination: DownloadDestination(folder: root), scheduled: scheduled, privateSession: privateSession, now: now)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

private func phase(_ expected: JobPhase, _ job: UUID, in queue: QueueCoordinator) async throws -> DownloadJob {
    for _ in 0..<160 {
        if let job = await queue.current().jobs.first(where: { $0.id == job }), job.phase == expected { return job }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("Expected a job in \(expected.label)")
    throw ToolProcessError.timeout
}

@Test func queueFIFOReorderHoldAndCapacity() async throws {
    let fixture = try QueueFixture()
    defer { fixture.clean() }
    let queue = QueueCoordinator(store: QueueStore(), engine: fixture.engine)
    await queue.start()
    await queue.configure(concurrency: 1, bytesPerSecond: 500_000)
    await queue.pauseAll(true)
    let a = try fixture.job("a")
    let b = try fixture.job("b")
    let c = try fixture.job("c")
    try await queue.enqueue(a)
    try await queue.enqueue(b)
    try await queue.enqueue(c)
    await queue.move(c.id, offset: -2)
    #expect(await fixture.engine.attempts.isEmpty)
    await queue.pauseAll(false)
    _ = try await finished(queue, count: 3)
    #expect(await fixture.engine.attempts == ["c", "a", "b"])
    #expect(await fixture.engine.peak == 1)
    await queue.configure(concurrency: 3, bytesPerSecond: 1_000_000)
    for name in ["d", "e", "f"] { try await queue.enqueue(fixture.job(name)) }
    _ = try await finished(queue, count: 6)
    #expect(await fixture.engine.peak == 3)
    #expect(await fixture.engine.peakProcessing == 1)
    #expect(await fixture.engine.rates == [500_000, 500_000, 500_000, 1_000_000, 1_000_000, 1_000_000])
    let names = await queue.current().history.map { $0.file.lastPathComponent }
    #expect(Set(names).count == 6)
    #expect(names.contains("Manado.mp4"))
    #expect(names.contains("Manado (2).mp4"))
}

@Test func pauseSurvivesRelaunchAndGlobalHoldDoesNotUnpauseIt() async throws {
    let fixture = try QueueFixture(delay: .milliseconds(550))
    defer { fixture.clean() }
    let location = fixture.root.appendingPathComponent("Store/Library.json")
    let queue = QueueCoordinator(store: QueueStore(location: location), engine: fixture.engine)
    await queue.start()
    let job = try fixture.job("a")
    try await queue.enqueue(job)
    _ = try await phase(.transferring, job.id, in: queue)
    try await Task.sleep(for: .milliseconds(75))
    await queue.pause(job.id)
    let paused = try await phase(.paused, job.id, in: queue)
    await queue.shutdown()
    let fresh = QueueCoordinator(store: QueueStore(location: location), engine: fixture.engine)
    await fresh.start()
    await fresh.pauseAll(true)
    await fresh.pauseAll(false)
    #expect(await fresh.current().jobs.first?.stagingID == paused.stagingID)
    #expect(await fresh.current().jobs.first?.phase == .paused)
    await fresh.resume(job.id)
    _ = try await finished(fresh)
    #expect(await fixture.engine.attempts.count == 2)
}

@Test func transientFailuresRetryAndCancellationInvalidatesDeadline() async throws {
    let fixture = try QueueFixture()
    defer { fixture.clean() }
    let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
    let clock = QueueClock(now: { now.withLock { $0 } }, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) })
    let queue = QueueCoordinator(store: QueueStore(), engine: fixture.engine, clock: clock, retryDelay: { _ in 3 })
    await queue.start()
    await fixture.engine.configure("retry", failures: [.transient, .transient])
    let job = try fixture.job("retry", now: clock.now())
    try await queue.enqueue(job)
    let first = try await phase(.retryWait, job.id, in: queue)
    #expect(first.attempts == 1)
    #expect(first.retryDate == Date(timeIntervalSince1970: 1_003))
    now.withLock { $0.addTimeInterval(4) }
    await queue.clockChanged()
    let second = try await phase(.retryWait, job.id, in: queue)
    #expect(second.attempts == 2)
    await queue.cancel(job.id)
    now.withLock { $0.addTimeInterval(40) }
    await queue.clockChanged()
    #expect(await fixture.engine.attempts.count == 2)
    #expect(await queue.current().jobs.first?.phase == .cancelled)
    await fixture.engine.configure("denial", failures: [.denied])
    let denial = try fixture.job("denial", now: clock.now())
    try await queue.enqueue(denial)
    let failed = try await phase(.failed, denial.id, in: queue)
    #expect(failed.attempts == 1)
    #expect(failed.retryDate == nil)
}

@Test func missedScheduleStartsOnceAfterClockJump() async throws {
    let fixture = try QueueFixture()
    defer { fixture.clean() }
    let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 100))
    let clock = QueueClock(now: { now.withLock { $0 } }, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) })
    let directory = fixture.root.appendingPathComponent("Store/Library.json")
    let queue = QueueCoordinator(store: QueueStore(location: directory), engine: fixture.engine, clock: clock)
    await queue.start()
    let scheduled = try fixture.job("future", scheduled: Date(timeIntervalSince1970: 200), now: clock.now())
    try await queue.enqueue(scheduled)
    #expect(await queue.current().jobs.first?.phase == .scheduled)
    now.withLock { $0 = Date(timeIntervalSince1970: 600) }
    let relaunched = QueueCoordinator(store: QueueStore(location: directory), engine: fixture.engine, clock: clock)
    await relaunched.start()
    await relaunched.clockChanged()
    await relaunched.clockChanged()
    _ = try await finished(relaunched)
    #expect(await fixture.engine.attempts == ["future"])
}

@Test(arguments: [false, true])
func publishJournalRecoversWithoutOverwrite(afterMove: Bool) async throws {
    let fixture = try QueueFixture()
    defer { fixture.clean() }
    var job = try fixture.job("a")
    let stage = try StagedFiles(destination: fixture.root, stagingID: job.stagingID)
    let candidate = stage.directory.appendingPathComponent("result.mp4")
    try Data("verified synthetic file".utf8).write(to: candidate)
    let next = fixture.root.appendingPathComponent("Manado.mp4")
    let entry = StagedFiles.entry(try stage.prepare(candidate, name: "Manado"), stage: stage)
    let intent = PublishIntent(directory: fixture.root, entries: [entry])
    if afterMove {
        #expect(try StagedFiles.commit(entry, intent: intent))
    } else {
        try Data("unrelated media".utf8).write(to: next)
    }
    job.phase = .publishing
    job.publication = intent
    var state = QueueSnapshot()
    state.jobs = [job]
    let queue = QueueCoordinator(store: QueueStore(initial: state))
    await queue.start()
    let record = try #require(await queue.current().history.first)
    #expect(await queue.current().history.count == 1)
    #expect(try String(contentsOf: record.file, encoding: .utf8) == "verified synthetic file")
    #expect(try String(contentsOf: next, encoding: .utf8) == (afterMove ? "verified synthetic file" : "unrelated media"))
    #expect((record.file == next) == afterMove)
}

@Test func privateJobsAndSensitiveURLQueriesAreExcludedFromHistory() async throws {
    let fixture = try QueueFixture()
    defer { fixture.clean() }
    let file = fixture.root.appendingPathComponent("Store/Library.json")
    let queue = QueueCoordinator(store: QueueStore(location: file), engine: fixture.engine)
    await queue.start()
    await queue.pauseAll(true)
    let secret = try fixture.job("private", privateSession: true)
    try await queue.enqueue(secret)
    var publicJob = try fixture.job("public")
    publicJob.source = try MediaRequest("https://fixture.test/public?token=fixture-secret").url
    try await queue.enqueue(publicJob)
    let restored = QueueCoordinator(store: QueueStore(location: file))
    await restored.start()
    #expect(await restored.current().jobs.map(\.id) == [publicJob.id])
    await queue.pauseAll(false)
    let record = try await finished(queue)
    #expect(record.source == nil)
    #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("fixture-secret"))
}

@Test func destinationAndCandidatesRejectSymlinksAndEscape() throws {
    let fixture = try QueueFixture()
    defer { fixture.clean() }
    let destination = fixture.root.appendingPathComponent("redirect")
    try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: URL.temporaryDirectory)
    #expect(throws: FetchrError.destination) { try StagedFiles(destination: destination, stagingID: UUID()) }
    let stage = try StagedFiles(destination: fixture.root, stagingID: UUID())
    let outside = fixture.root.appendingPathComponent("original.mp4")
    try Data("do not touch".utf8).write(to: outside)
    let link = stage.directory.appendingPathComponent("media.mp4")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    #expect(throws: FetchrError.unsafeOutput) { try StagedFiles.checkCandidate(link.path, in: stage.directory, stem: "media") }
    #expect(throws: FetchrError.unsafeOutput) { try StagedFiles.checkCandidate(outside.path, in: stage.directory, stem: "original") }
    stage.clean()
    #expect(try String(contentsOf: outside, encoding: .utf8) == "do not touch")
}

@Test func cancelledConversionPublishesNothing() async throws {
    let fixture = try QueueFixture()
    defer { fixture.clean() }
    let queue = QueueCoordinator(store: QueueStore(), engine: fixture.engine)
    await queue.start()
    let job = try fixture.job("cancel")
    try await queue.enqueue(job)
    _ = try await phase(.processing, job.id, in: queue)
    await queue.cancel(job.id)
    _ = try await phase(.cancelled, job.id, in: queue)
    await queue.shutdown()
    #expect(await queue.current().history.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("Manado.mp4").path))
}

@Test func spaceAndDamagedBookmarkFailSafely() throws {
    let fixture = try QueueFixture()
    defer { fixture.clean() }
    #expect(throws: FetchrError.space) {
        try StagedFiles(destination: fixture.root, stagingID: UUID(), minimumBytes: .max)
    }
    let damaged = DownloadDestination(folder: fixture.root, bookmark: Data([0xff]))
    #expect(throws: FetchrError.destination) { try damaged.resolve() }
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
}

@Test func rejectsMalformedMetadataAndProtectedFormats() throws {
    let source = try MediaRequest("https://fixture.test/sample")
    #expect(throws: FetchrError.invalidMetadata) { try MetadataDecoder.decode(Data("{x".utf8), source: source) }
    let metadata = Data(#"{"id":"sample","title":"Sample","formats":[{"format_id":"v","vcodec":"avc1","acodec":"none","has_drm":true}]}"#.utf8)
    #expect(throws: FetchrError.unavailable) { try MetadataDecoder.decode(metadata, source: source) }
}

@Test func mismatchedVolumeAndRetryAfterAreRespected() async throws {
    let fixture = try QueueFixture()
    defer { fixture.clean() }
    let destination = DownloadDestination(folder: fixture.root)
    let current = try JSONEncoder().encode(destination)
    var replaced = try #require(JSONSerialization.jsonObject(with: current) as? [String: Any])
    replaced["volumeID"] = UUID().uuidString
    let data = try JSONSerialization.data(withJSONObject: replaced)
    let wrongVolume = try JSONDecoder().decode(DownloadDestination.self, from: data)
    #expect(throws: FetchrError.destination) { try wrongVolume.resolve() }

    let now = Date(timeIntervalSince1970: 1_000)
    let clock = QueueClock(now: { now }, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) })
    let coordinator = QueueCoordinator(store: QueueStore(), engine: fixture.engine, clock: clock)
    await coordinator.start()
    await fixture.engine.configure("limited", failures: [.retryAfter(180)])
    let job = try fixture.job("limited", now: now)
    try await coordinator.enqueue(job)
    let waiting = try await phase(.retryWait, job.id, in: coordinator)
    #expect(waiting.retryDate == now.addingTimeInterval(180))
    await coordinator.cancel(job.id)
}
