import Foundation

public enum JobPhase: String, Codable, Sendable {
    case inspecting, ready, scheduled, queued, transferring, pausing, paused, processing, validating
    case publishing, cancelling, retryWait, interrupted, failed, cancelled, completed

    public var label: String {
        switch self {
        case .queued: "Waiting"
        case .retryWait: "Waiting to retry"
        case .transferring: "Downloading"
        case .processing: "Converting"
        case .validating: "Verifying"
        case .publishing: "Saving"
        case .completed: "Saved"
        default: rawValue.capitalized
        }
    }

    public var busy: Bool {
        [.transferring, .pausing, .processing, .validating, .publishing, .cancelling].contains(self)
    }
}

public struct DownloadJob: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var source: URL
    public var item: MediaItem
    public var plan: MediaPlan
    public var destination: DownloadDestination
    public var created: Date
    public var scheduled: Date?
    public var phase: JobPhase
    public var stagingID: UUID
    public var attemptID: UUID?
    public var attempts: Int
    public var retryDate: Date?
    public var progress: TransferProgress?
    public var issue: String?
    public var privateSession: Bool
    var globallyPaused: Bool
    var publication: PublishIntent?
    var warnings: [String]

    public init(source: URL, item: MediaItem, plan: MediaPlan, destination: DownloadDestination,
                scheduled: Date? = nil, privateSession: Bool = false, now: Date = .now) {
        id = UUID()
        self.source = source
        var selected = item
        selected.formats = plan.streams
        selected.captions = []
        selected.chapters = []
        selected.playlistAddress = nil
        self.item = selected
        self.plan = plan
        self.destination = destination
        created = now
        self.scheduled = scheduled
        phase = scheduled.map { $0 > now } == true ? .scheduled : .queued
        stagingID = UUID()
        attempts = 0
        self.privateSession = privateSession
        globallyPaused = false
        warnings = []
    }
}

public struct HistoryRecord: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var title: String
    public var mediaID: String
    public var extractor: String
    public var file: URL
    public var sidecars: [URL]
    public var resolution: String?
    public var duration: Double?
    public var bytes: Int64
    public var date: Date
    public var source: URL?
    public var warnings: [String]
    var plan: MediaPlan?

    public init(id: UUID, title: String, mediaID: String, extractor: String, file: URL, sidecars: [URL],
                resolution: String?, duration: Double?, bytes: Int64, date: Date, source: URL?,
                warnings: [String], plan: MediaPlan? = nil) {
        self.id = id
        self.title = title
        self.mediaID = mediaID
        self.extractor = extractor
        self.file = file
        self.sidecars = sidecars
        self.resolution = resolution
        self.duration = duration
        self.bytes = bytes
        self.date = date
        self.source = source
        self.warnings = warnings
        self.plan = plan
    }
}

public struct QueueSnapshot: Codable, Sendable {
    var version = 1
    public var jobs: [DownloadJob] = []
    public var history: [HistoryRecord] = []
    public var hold = false
    public var concurrency = 2
    public var bytesPerSecond: Int?
    public var libraryIssue: String?
    public init() {}
}

public actor QueueStore {
    private let location: URL?
    private var stored: QueueSnapshot
    private var durableRevision: UInt64 = 0

    public init(location: URL? = nil, initial: QueueSnapshot = .init()) {
        self.location = location
        stored = initial
    }

    func load() throws -> QueueSnapshot {
        guard let location else { return stored }
        let fm = FileManager.default
        guard fm.fileExists(atPath: location.path) else { return stored }
        let attrs = try fm.attributesOfItem(atPath: location.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.int64Value <= 64 * 1_024 * 1_024 else { throw FetchrError.storage }
        let data = try Data(contentsOf: location)
        let snapshot = try JSONDecoder().decode(QueueSnapshot.self, from: data)
        guard snapshot.version == 1 else { throw FetchrError.storage }
        return snapshot
    }

    func save(_ state: QueueSnapshot, revision: UInt64) throws {
        guard revision > durableRevision else { return }
        var publicState = state
        publicState.jobs.removeAll(where: \.privateSession)
        publicState.libraryIssue = nil
        for index in publicState.jobs.indices {
            publicState.jobs[index].item.thumbnail = nil
            publicState.jobs[index].item.playlistAddress = nil
        }
        if let location {
            let fm = FileManager.default
            let directory = location.deletingLastPathComponent()
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let attrs = try fm.attributesOfItem(atPath: directory.path)
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  let mode = attrs[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0 else {
                throw FetchrError.storage
            }
            let data = try JSONEncoder().encode(publicState)
            try data.write(to: location, options: .atomic)
        }
        stored = publicState
        durableRevision = revision
    }
}

public enum QueueUpdate: Sendable {
    case snapshot(QueueSnapshot)
    case progress(UUID, TransferProgress)
    case completed(HistoryRecord)
}

public struct QueueClock: Sendable {
    public var now: @Sendable () -> Date
    public var sleep: @Sendable (TimeInterval) async throws -> Void

    public init(now: @escaping @Sendable () -> Date = { .now },
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
                    try await Task.sleep(for: .seconds(seconds))
                }) {
        self.now = now
        self.sleep = sleep
    }
}

private actor ConversionGate {
    private var occupied = false
    private var waiters: [(UUID, CheckedContinuation<Void, any Error>)] = []

    func enter(_ id: UUID) async throws {
        try Task.checkCancellation()
        if !occupied { occupied = true; return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters.append((id, $0)) }
        } onCancel: {
            Task { await self.drop(id) }
        }
    }

    private func drop(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
        waiters.remove(at: index).1.resume(throwing: CancellationError())
    }

    func leave() {
        if waiters.isEmpty { occupied = false }
        else { waiters.removeFirst().1.resume() }
    }
}

public actor QueueCoordinator {
    private let store: QueueStore
    private let clock: QueueClock
    private let retryDelay: @Sendable (Int) -> Double
    private let conversionGate = ConversionGate()
    private var engine: (any EngineClient)?
    private var state = QueueSnapshot()
    private var revision: UInt64 = 0
    private var loaded = false
    private var writeBlocked = false
    private var shuttingDown = false
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var transferSlots: Set<UUID> = []
    private var listeners: [UUID: AsyncStream<QueueUpdate>.Continuation] = [:]
    private var timer: Task<Void, Never>?
    private var lastTick: [UUID: ContinuousClock.Instant] = [:]

    public init(store: QueueStore, engine: (any EngineClient)? = nil, clock: QueueClock = .init(),
                retryDelay: @escaping @Sendable (Int) -> Double = { pow(2, Double($0)) + Double.random(in: 0...1) }) {
        self.store = store
        self.engine = engine
        self.clock = clock
        self.retryDelay = retryDelay
    }

    public func updates() -> AsyncStream<QueueUpdate> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: QueueUpdate.self, bufferingPolicy: .bufferingNewest(64))
        listeners[id] = continuation
        continuation.yield(.snapshot(state))
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        return stream
    }

    private func removeListener(_ id: UUID) { listeners[id] = nil }

    public func current() -> QueueSnapshot { state }

    public func start() async {
        guard !loaded else { return }
        do {
            state = try await store.load()
            loaded = true
        } catch {
            state.libraryIssue = "The library could not be opened. Its files are still in place."
            writeBlocked = true
            broadcast(.snapshot(state))
            return
        }
        var changed = false
        for index in state.jobs.indices where state.jobs[index].phase.busy {
            state.jobs[index].phase = .interrupted
            state.jobs[index].issue = "Download interrupted. Resume when ready."
            changed = true
        }
        if changed { _ = await checkpoint() }
        for job in state.jobs where job.publication != nil { await reconcile(job.id) }
        broadcast(.snapshot(state))
        await pump()
    }

    public func setEngine(_ engine: (any EngineClient)?) async {
        self.engine = engine
        await pump()
    }

    public func configure(concurrency: Int, bytesPerSecond: Int?) async {
        state.concurrency = max(1, min(4, concurrency))
        state.bytesPerSecond = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
        if await checkpoint() { await pump() }
    }

    public func duplicates(of job: DownloadJob) -> (active: UUID?, saved: HistoryRecord?) {
        let same = { (id: String, extractor: String, plan: MediaPlan?) in
            id == job.item.id && extractor == job.item.extractor && plan?.matches(job.plan) == true
        }
        let active = state.jobs.first {
            $0.phase != .cancelled && $0.destination.folder.path == job.destination.folder.path &&
            same($0.item.id, $0.item.extractor, $0.plan)
        }?.id
        let saved = state.history.first {
            $0.file.deletingLastPathComponent().path == job.destination.folder.path &&
            same($0.mediaID, $0.extractor, $0.plan) && FileManager.default.fileExists(atPath: $0.file.path)
        }
        return (active, saved)
    }

    public func enqueue(_ job: DownloadJob, saveAnother: Bool = false) async throws {
        guard loaded, !writeBlocked else { throw FetchrError.storage }
        let match = duplicates(of: job)
        guard saveAnother || (match.active == nil && match.saved == nil) else { throw FetchrError.duplicate }
        state.jobs.append(job)
        guard await checkpoint() else { throw FetchrError.storage }
        await pump()
    }

    public func move(_ id: UUID, offset: Int) async {
        guard let index = index(id), [.queued, .paused, .scheduled].contains(state.jobs[index].phase) else { return }
        let target = min(max(0, index + offset), state.jobs.count - 1)
        guard index != target else { return }
        state.jobs.insert(state.jobs.remove(at: index), at: target)
        if await checkpoint() { await pump() }
    }

    public func pauseAll(_ hold: Bool) async {
        state.hold = hold
        if hold {
            for index in state.jobs.indices where state.jobs[index].phase == .transferring && state.jobs[index].plan.resumable {
                state.jobs[index].globallyPaused = true
                state.jobs[index].phase = .pausing
                tasks[state.jobs[index].id]?.cancel()
            }
        } else {
            for index in state.jobs.indices where state.jobs[index].phase == .paused && state.jobs[index].globallyPaused {
                state.jobs[index].phase = .queued
                state.jobs[index].globallyPaused = false
            }
        }
        if await checkpoint() { await pump() }
    }

    public func pause(_ id: UUID) async {
        guard let index = index(id) else { return }
        switch state.jobs[index].phase {
        case .queued, .retryWait:
            state.jobs[index].phase = .paused
            state.jobs[index].retryDate = nil
        case .transferring where state.jobs[index].plan.resumable:
            state.jobs[index].phase = .pausing
            tasks[id]?.cancel()
        default: return
        }
        _ = await checkpoint()
        await pump()
    }

    public func resume(_ id: UUID, destination: DownloadDestination? = nil) async {
        guard let index = index(id), tasks[id] == nil,
              [.scheduled, .paused, .retryWait, .interrupted, .failed, .cancelled].contains(state.jobs[index].phase) else { return }
        if state.jobs[index].publication != nil { await reconcile(id); return }
        if let destination, state.jobs[index].destination != destination {
            clean(state.jobs[index])
            state.jobs[index].stagingID = UUID()
            state.jobs[index].destination = destination
            state.jobs[index].progress = nil
        }
        if [.failed, .cancelled].contains(state.jobs[index].phase) { state.jobs[index].attempts = 0 }
        state.jobs[index].phase = .queued
        state.jobs[index].globallyPaused = false
        state.jobs[index].retryDate = nil
        state.jobs[index].issue = nil
        if await checkpoint() { await pump() }
    }

    public func cancel(_ id: UUID) async {
        guard let index = index(id), ![.publishing, .cancelling, .completed].contains(state.jobs[index].phase),
              state.jobs[index].publication == nil else { return }
        if let task = tasks[id] {
            state.jobs[index].phase = .cancelling
            task.cancel()
            _ = await checkpoint()
        } else {
            state.jobs[index].phase = .cancelled
            let job = state.jobs[index]
            state.jobs[index].progress = nil
            state.jobs[index].stagingID = UUID()
            if await checkpoint() { clean(job) }
        }
        await pump()
    }

    public func removeJob(_ id: UUID) async {
        guard let index = index(id), !state.jobs[index].phase.busy, state.jobs[index].publication == nil else { return }
        let job = state.jobs.remove(at: index)
        if await checkpoint() { clean(job) }
        await pump()
    }

    public func removeHistory(_ id: UUID? = nil) async {
        state.history.removeAll { id == nil || $0.id == id }
        _ = await checkpoint()
    }

    public func relocateHistory(_ id: UUID, file: URL) async {
        guard let index = state.history.firstIndex(where: { $0.id == id }),
              file.isFileURL, let identity = try? StagedFiles.identity(at: file) else { return }
        state.history[index].file = file
        state.history[index].bytes = identity.bytes
        _ = await checkpoint()
    }

    public func retainHistory(days: Int) async {
        guard days > 0 else { return }
        let cutoff = clock.now().addingTimeInterval(-Double(days) * 86_400)
        let previous = state.history.count
        state.history.removeAll { $0.date < cutoff }
        if state.history.count != previous { _ = await checkpoint() }
    }

    public func clockChanged() async { await pump() }

    public func recoverStorage() async {
        if loaded {
            guard await checkpoint() else { return }
            for job in state.jobs where job.publication != nil && !job.phase.busy { await reconcile(job.id) }
            await pump()
        } else {
            await start()
        }
    }

    public func shutdown() async {
        shuttingDown = true
        timer?.cancel()
        let active = tasks
        for (id, task) in active {
            if let index = index(id), state.jobs[index].phase.busy, state.jobs[index].phase != .publishing {
                state.jobs[index].phase = .cancelling
                task.cancel()
            }
        }
        for task in active.values { await task.value }
        for job in state.jobs where job.privateSession { clean(job) }
        _ = await checkpoint()
    }

    private func index(_ id: UUID) -> Int? { state.jobs.firstIndex { $0.id == id } }
    private func broadcast(_ event: QueueUpdate) {
        for listener in listeners.values { listener.yield(event) }
    }

    private func checkpoint() async -> Bool {
        guard loaded else { return false }
        revision += 1
        let saving = revision
        do {
            try await store.save(state, revision: saving)
            if saving == revision {
                state.libraryIssue = nil
                writeBlocked = false
                broadcast(.snapshot(state))
            }
            return !writeBlocked
        } catch {
            if saving == revision {
                writeBlocked = true
                state.libraryIssue = FetchrError.storage.localizedDescription
                broadcast(.snapshot(state))
            }
            return false
        }
    }

    private func pump() async {
        guard loaded, !shuttingDown, !writeBlocked else { return }
        timer?.cancel()
        timer = nil
        let now = clock.now()
        var changed = false
        for index in state.jobs.indices {
            let job = state.jobs[index]
            let due: Date? = switch job.phase {
            case .scheduled: job.scheduled
            case .retryWait: job.retryDate
            default: nil
            }
            if let due, due <= now {
                state.jobs[index].phase = .queued
                state.jobs[index].retryDate = nil
                changed = true
            }
        }
        if changed, !(await checkpoint()) { return }
        if let engine, !state.hold {
            while transferSlots.count < state.concurrency,
                  let index = state.jobs.firstIndex(where: { $0.phase == .queued && !transferSlots.contains($0.id) && tasks[$0.id] == nil }) {
                let attempt = UUID()
                state.jobs[index].attemptID = attempt
                state.jobs[index].phase = .transferring
                state.jobs[index].attempts += 1
                let job = state.jobs[index]
                transferSlots.insert(job.id)
                let rate = state.bytesPerSecond
                // A task exists before suspension so quit and pause can cancel even during persistence.
                tasks[job.id] = Task { await run(job, attempt: attempt, engine: engine, rate: rate) }
            }
        }
        timer?.cancel()
        if let next = state.jobs.compactMap({ job -> Date? in
            job.phase == .scheduled ? job.scheduled : job.phase == .retryWait ? job.retryDate : nil
        }).min() {
            timer = Task { [clock, weak self] in
                do {
                    try await clock.sleep(max(0, next.timeIntervalSince(clock.now())))
                    try Task.checkCancellation()
                    await self?.pump()
                } catch { }
            }
        }
    }

    private func run(_ job: DownloadJob, attempt: UUID, engine: any EngineClient, rate: Int?) async {
        var stage: StagedFiles?
        do {
            guard await checkpoint() else { throw FetchrError.storage }
            try Task.checkCancellation()
            let folder = try job.destination.resolve()
            let scope = folder.startAccessingSecurityScopedResource()
            defer { if scope { folder.stopAccessingSecurityScopedResource() } }
            let estimate = job.plan.estimatedBytes.map { min(Int64.max / 3, $0) * (job.plan.requiresProcessing ? 2 : 1) }
            let staging = try StagedFiles(destination: folder, stagingID: job.stagingID, minimumBytes: estimate)
            stage = staging
            let source = try MediaRequest(job.source.absoluteString)
            if job.attempts > 1 || job.progress != nil {
                guard case .item(let refreshed) = try await engine.inspect(source, page: nil),
                      job.plan.streams.allSatisfy({ prior in
                          refreshed.formats.contains { fresh in
                              fresh.id == prior.id && fresh.height == prior.height && fresh.videoCodec == prior.videoCodec &&
                              fresh.audioCodec == prior.audioCodec && fresh.language == prior.language &&
                              (prior.resumeIdentity == nil || fresh.resumeIdentity == prior.resumeIdentity)
                          }
                      }) else { throw FetchrError.invalidSelection }
            }
            let input = try await engine.transfer(source, plan: job.plan, stage: staging, bytesPerSecond: rate) { [weak self] event in
                Task { await self?.received(event, id: job.id, attempt: attempt) }
            }
            try Task.checkCancellation()
            guard await transition(job.id, attempt, from: .transferring, to: .processing) else { throw CancellationError() }
            transferSlots.remove(job.id)
            await pump()
            try await conversionGate.enter(attempt)
            let output: URL
            do {
                try Task.checkCancellation()
                output = try await engine.process(input, item: job.item, plan: job.plan, stage: staging)
                await conversionGate.leave()
            } catch {
                await conversionGate.leave()
                throw error
            }
            try Task.checkCancellation()
            guard await transition(job.id, attempt, from: .processing, to: .validating) else { throw CancellationError() }
            let info = try await engine.validate(output, plan: job.plan)
            try Task.checkCancellation()
            var warnings = input.warnings
            if job.plan.options.embedCaption && input.captions != nil && info.caption == nil {
                warnings.append("Captions were saved separately because embedding could not be verified.")
            }
            if job.plan.options.artwork && ["mp3", "m4a", "flac"].contains(job.plan.ext), input.artwork != nil,
               !info.streams.contains(where: { $0.disposition?["attached_pic"] == 1 }) {
                warnings.append("Artwork was saved separately.")
            }
            var entries = [try staging.prepare(output, name: job.plan.fileName)]
            if let captions = input.captions, !job.plan.options.embedCaption || info.caption == nil {
                entries.append(try staging.prepare(captions, name: job.plan.fileName, addition: job.plan.options.caption?.language ?? "captions"))
            }
            if let artwork = input.artwork { entries.append(try staging.prepare(artwork, name: job.plan.fileName, addition: "cover")) }
            guard let index = index(job.id), state.jobs[index].attemptID == attempt,
                  state.jobs[index].phase == .validating else { throw CancellationError() }
            state.jobs[index].publication = PublishIntent(directory: folder, entries: entries.map { StagedFiles.entry($0, stage: staging) })
            state.jobs[index].warnings = warnings
            state.jobs[index].phase = .publishing
            guard await checkpoint() else { throw FetchrError.storage }
            try await publish(job.id, duration: info.duration)
            staging.clean()
        } catch {
            await finishError(error, job: job, attempt: attempt, stage: stage)
        }
        transferSlots.remove(job.id)
        tasks[job.id] = nil
        lastTick[job.id] = nil
        await pump()
    }

    private func received(_ progress: TransferProgress, id: UUID, attempt: UUID) {
        guard let index = index(id), state.jobs[index].attemptID == attempt, state.jobs[index].phase == .transferring else { return }
        let now = ContinuousClock.now
        let previous = lastTick[id]
        if let previous, previous.duration(to: now) < .milliseconds(200) { return }
        lastTick[id] = now
        state.jobs[index].progress = progress
        broadcast(.progress(id, progress))
    }

    private func transition(_ id: UUID, _ attempt: UUID, from: JobPhase, to: JobPhase) async -> Bool {
        guard let index = index(id), state.jobs[index].attemptID == attempt, state.jobs[index].phase == from else { return false }
        state.jobs[index].phase = to
        let saved = await checkpoint()
        return saved && self.index(id).map { state.jobs[$0].phase == to && state.jobs[$0].attemptID == attempt } == true
    }

    private func finishError(_ error: any Error, job: DownloadJob, attempt: UUID, stage: StagedFiles?) async {
        guard let index = index(job.id), state.jobs[index].attemptID == attempt else { return }
        let phase = state.jobs[index].phase
        var discard = false
        if phase == .pausing {
            state.jobs[index].phase = state.jobs[index].globallyPaused && !state.hold ? .queued : .paused
        } else if phase == .cancelling || error is CancellationError {
            let keep = shuttingDown && !job.privateSession
            state.jobs[index].phase = keep ? .interrupted : .cancelled
            if !keep {
                state.jobs[index].progress = nil
                state.jobs[index].stagingID = UUID()
                discard = true
            }
        } else {
            let mediaError = error as? FetchrError
            let delay: TimeInterval? = switch mediaError {
            case .retryAfter(let seconds): Double(seconds)
            case .rateLimited: 60
            case .transient: min(30, max(0, retryDelay(job.attempts)))
            default: (error as? ToolProcessError) == .timeout ? min(30, max(0, retryDelay(job.attempts))) : nil
            }
            let canRetry = delay != nil && phase == .transferring && job.attempts < min(3, max(1, job.plan.options.retries))
            state.jobs[index].phase = canRetry ? .retryWait : .failed
            state.jobs[index].issue = error.localizedDescription
            if canRetry, let delay {
                state.jobs[index].retryDate = clock.now().addingTimeInterval(delay)
            }
        }
        if await checkpoint(), discard { stage?.clean() }
    }

    private func reconcile(_ id: UUID) async {
        guard let index = index(id), tasks[id] == nil, let intent = state.jobs[index].publication else { return }
        let job = state.jobs[index]
        state.jobs[index].phase = .publishing
        guard await checkpoint() else { return }
        do {
            let destination = try job.destination.resolve()
            guard destination.standardizedFileURL.path == intent.directory.path else { throw FetchrError.destination }
            let scope = destination.startAccessingSecurityScopedResource()
            defer { if scope { destination.stopAccessingSecurityScopedResource() } }
            try await publish(id, duration: nil)
            clean(job)
        } catch {
            if let index = self.index(id) {
                state.jobs[index].phase = .failed
                state.jobs[index].issue = error.localizedDescription
                _ = await checkpoint()
            }
        }
    }

    private func publish(_ id: UUID, duration: Double?) async throws {
        guard let index = index(id), var intent = state.jobs[index].publication, !intent.entries.isEmpty else {
            throw FetchrError.invalidOutput
        }
        for position in intent.entries.indices {
            var counter = 0
            while !StagedFiles.isPublished(intent.entries[position], intent: intent) {
                if try StagedFiles.commit(intent.entries[position], intent: intent) { break }
                guard counter < 100, let index = self.index(id) else { throw FetchrError.destination }
                counter += 1
                let entry = intent.entries[position]
                intent.entries[position].name = StagedFiles.retryName(entry.name, in: intent.directory)
                state.jobs[index].publication = intent
                guard await checkpoint() else { throw FetchrError.storage }
            }
        }
        guard let index = self.index(id) else { throw FetchrError.storage }
        let job = state.jobs.remove(at: index)
        let entries = intent.entries.map { intent.directory.appendingPathComponent($0.name) }
        let history = HistoryRecord(
            id: id, title: job.item.title, mediaID: job.item.id, extractor: job.item.extractor,
            file: entries[0], sidecars: Array(entries.dropFirst()), resolution: job.plan.video?.quality,
            duration: duration ?? job.plan.options.clip?.duration ?? job.item.duration,
            bytes: intent.entries[0].identity.bytes, date: clock.now(), source: Self.historySource(job.source),
            warnings: job.warnings, plan: job.plan
        )
        if !job.privateSession { state.history.insert(history, at: 0) }
        if !(await checkpoint()) {
            if !job.privateSession { state.history.removeAll { $0.id == id } }
            state.jobs.insert(job, at: min(index, state.jobs.count))
            throw FetchrError.storage
        }
        broadcast(.completed(history))
    }

    private static func historySource(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.fragment = nil
        if let query = parts.queryItems, !query.isEmpty {
            let allowed = ["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"]
            guard allowed.contains(parts.host ?? ""), query.allSatisfy({ ["v", "list", "index", "t"].contains($0.name)
                && $0.value.map(MediaFormat.safeID) == true }) else { return nil }
        }
        return parts.url
    }

    private func clean(_ job: DownloadJob) {
        guard let folder = try? job.destination.resolve() else { return }
        let scope = folder.startAccessingSecurityScopedResource()
        defer { if scope { folder.stopAccessingSecurityScopedResource() } }
        let name = ".fetchr-\(job.stagingID.uuidString.lowercased())"
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path),
              let stage = try? StagedFiles(destination: folder, stagingID: job.stagingID) else { return }
        stage.clean()
    }
}
