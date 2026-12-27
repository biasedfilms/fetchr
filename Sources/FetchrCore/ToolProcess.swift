import Darwin
import Foundation

public enum ToolProcessError: Error, Equatable, LocalizedError {
    case launch(Int32)
    case timeout
    case oversizedOutput
    case unreadableOutput

    public var errorDescription: String? {
        switch self {
        case .launch: "The tool could not start. Check the executable in Settings."
        case .timeout: "The tool stopped responding. Try again."
        case .oversizedOutput: "The source sent more information than fetchr can inspect."
        case .unreadableOutput: "The tool closed without a readable result."
        }
    }
}

public struct ToolResult: Sendable {
    public let status: Int32
    public let output: Data
    public let diagnostics: Data
}

public enum ToolProcess {
    public static func run(
        _ executable: URL, _ arguments: [String],
        path: [String] = [], directory: URL? = nil, timeout: Duration = .seconds(20),
        outputLimit: Int = 16 * 1_024 * 1_024,
        lines: (@Sendable (String) -> Void)? = nil
    ) async throws -> ToolResult {
        let child = ChildGroup()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try child.run(executable, arguments, path: path, directory: directory,
                                      timeout: timeout, outputLimit: outputLimit, lines: lines)
                    })
                }
            }
        } onCancel: {
            child.stop(.cancelled)
        }
    }
}

private final class ChildGroup: @unchecked Sendable {
    enum Stop: Equatable { case cancelled, timeout, oversized, unreadable }

    // The PID stays reserved until waitpid, serialized with every signal.
    private let lock = NSLock()
    private var pid: pid_t?
    private var reason: Stop?

    func stop(_ cause: Stop) {
        let signalled = lock.withLock {
            guard reason == nil else { return false }
            reason = cause
            guard let pid else { return false }
            kill(-pid, SIGINT)
            return true
        }
        if signalled {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(750)) { [self] in
                lock.withLock {
                    if let pid { kill(-pid, SIGKILL) }
                }
            }
        }
    }

    func run(
        _ executable: URL, _ arguments: [String], path: [String], directory: URL?,
        timeout: Duration, outputLimit: Int, lines: (@Sendable (String) -> Void)?
    ) throws -> ToolResult {
        let stdout = try FileDescriptorPipe()
        defer { stdout.closeReads() }
        let stderr: FileDescriptorPipe
        do { stderr = try FileDescriptorPipe() }
        catch { close(stdout.write); throw error }
        defer { stderr.closeReads() }
        let child: pid_t
        do {
            child = try spawn(executable, arguments, path: path, directory: directory,
                              stdout: stdout.write, stderr: stderr.write)
        } catch {
            close(stdout.write)
            close(stderr.write)
            throw error
        }
        close(stdout.write)
        close(stderr.write)

        let deadline = DispatchWorkItem { [self] in stop(.timeout) }
        let seconds = timeout.components
        DispatchQueue.global().asyncAfter(
            deadline: .now() + Double(seconds.seconds) + Double(seconds.attoseconds) / 1e18,
            execute: deadline
        )
        defer { deadline.cancel() }

        let drains = DispatchGroup()
        let output = Capture()
        let diagnostics = Capture()
        DispatchQueue.global(qos: .utility).async(group: drains) {
            stdout.drain { chunk in
                if let lines {
                    output.receiveLines(chunk, callback: lines)
                } else if !output.append(chunk, limit: outputLimit) {
                    self.stop(.oversized)
                }
            } failed: {
                self.stop(.unreadable)
            }
            if let lines { output.finishLines(callback: lines) }
        }
        DispatchQueue.global(qos: .utility).async(group: drains) {
            stderr.drain { chunk in
                _ = diagnostics.append(chunk, limit: 65_536)
            } failed: {
                self.stop(.unreadable)
            }
        }
        var info = siginfo_t()
        var observed: Int32
        repeat {
            observed = waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT)
        } while observed == -1 && errno == EINTR
        if observed < 0 { stop(.unreadable) }

        // A descendant can keep inherited pipes open after the group leader exits.
        if drains.wait(timeout: .now() + .seconds(1)) == .timedOut {
            lock.withLock { if let pid { kill(-pid, SIGKILL) } }
            drains.wait()
        }
        let (status, stopReason) = lock.withLock {
            var status: Int32 = 0
            kill(-child, SIGKILL)
            var reaped: pid_t
            repeat { reaped = waitpid(child, &status, 0) } while reaped == -1 && errno == EINTR
            pid = nil
            return (reaped < 0 ? 255 : ((status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)), reason)
        }
        switch stopReason {
        case .cancelled: throw CancellationError()
        case .timeout: throw ToolProcessError.timeout
        case .oversized: throw ToolProcessError.oversizedOutput
        case .unreadable: throw ToolProcessError.unreadableOutput
        case nil: return ToolResult(status: status, output: output.data, diagnostics: diagnostics.data)
        }
    }

    private func spawn(
        _ executable: URL, _ arguments: [String], path: [String], directory: URL?,
        stdout: Int32, stderr: Int32
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO))
        if let directory {
            try check(directory.path.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) })
        }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))

        let searchPath = (path + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
        let environment = ["PATH=\(searchPath)", "LC_ALL=en_US.UTF-8", "HOME=/var/empty", "PYTHONNOUSERSITE=1"]
        let arguments = ([executable.path] + arguments).map { strdup($0) }
        let variables = environment.map { strdup($0) }
        defer { (arguments + variables).forEach { free($0) } }
        guard (arguments + variables).allSatisfy({ $0 != nil }) else { throw ToolProcessError.launch(ENOMEM) }
        let argv = arguments + [nil]
        let envp = variables + [nil]

        return try lock.withLock {
            if reason != nil { throw CancellationError() }
            var spawned: pid_t = 0
            try check(posix_spawn(&spawned, executable.path, &actions, &attributes, argv, envp))
            pid = spawned
            return spawned
        }
    }

    private func check(_ error: Int32) throws {
        if error != 0 { throw ToolProcessError.launch(error) }
    }
}

private struct FileDescriptorPipe: Sendable {
    let read: Int32
    let write: Int32

    init() throws {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { throw ToolProcessError.launch(errno) }
        read = descriptors[0]
        write = descriptors[1]
    }

    func closeReads() { close(read) }

    func drain(_ body: (Data) -> Void, failed: () -> Void) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(read, &buffer, buffer.count)
            if count > 0 { body(Data(buffer.prefix(count))) }
            else if count == 0 { return }
            else if errno != EINTR { failed(); return }
        }
    }
}

// Each instance has one writer. The waiting thread reads only after the drain group finishes.
private final class Capture: @unchecked Sendable {
    var data = Data()
    private var discardingLine = false

    func append(_ chunk: Data, limit: Int) -> Bool {
        let room = max(0, limit - data.count)
        data.append(contentsOf: chunk.prefix(room))
        return chunk.count <= room
    }

    func receiveLines(_ chunk: Data, callback: (String) -> Void) {
        var start = chunk.startIndex
        while let end = chunk[start...].firstIndex(of: 10) {
            buffer(chunk[start..<end])
            finishLines(callback: callback)
            start = end + 1
        }
        buffer(chunk[start...])
    }

    private func buffer(_ chunk: Data) {
        guard !discardingLine else { return }
        if !append(chunk, limit: 65_536) {
            discardingLine = true
            data.removeAll(keepingCapacity: true)
        }
    }

    func finishLines(callback: (String) -> Void) {
        if !discardingLine, !data.isEmpty {
            if data.last == 13 { data.removeLast() }
            if let line = String(data: data, encoding: .utf8) { callback(line) }
        }
        data.removeAll(keepingCapacity: true)
        discardingLine = false
    }
}
