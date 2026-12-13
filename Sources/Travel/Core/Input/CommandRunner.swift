import Darwin
import Foundation

/// Runs a command with a small machine-readable reply on stdout and diagnostics on stderr.
enum CommandRunner {
    struct Output: Sendable {
        let status: Int32
        let stdout: Data
        let stderrTail: Data

        var lastErrorLine: String {
            String(decoding: stderrTail, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
                ?? "exit \(status)"
        }
    }

    enum Failure: LocalizedError, Equatable {
        case timedOut
        case stdoutTooLarge

        var errorDescription: String? {
            switch self {
            case .timedOut: "Command timed out"
            case .stdoutTooLarge: "Command output exceeded 4 MiB"
            }
        }
    }

    static func run(_ executable: URL, arguments: [String], directory: URL? = nil,
                    environment: [String: String]? = nil, timeout: DispatchTimeInterval) async throws -> Output {
        try Task.checkCancellation()
        let command = Command(executable: executable, arguments: arguments, directory: directory,
                              environment: environment, timeout: timeout)
        let output = try await withTaskCancellationHandler {
            try await command.run()
        } onCancel: {
            command.cancel()
        }
        try Task.checkCancellation()
        return output
    }

    /// Process exit, pipe readiness, timeout and cancellation are serialized on `queue`.
    /// A successful reply needs both EOFs as well as an exit status.
    private final class Command: @unchecked Sendable {
        private enum Stream { case stdout, stderr }
        private static let stdoutLimit = 4 << 20
        private static let stderrLimit = 16 << 10

        private let queue = DispatchQueue(label: "travel.command")
        private let executable: URL
        private let arguments: [String]
        private let directory: URL?
        private let environment: [String: String]?
        private let timeout: DispatchTimeInterval

        private var reply: CheckedContinuation<Output, Error>?
        private var cancelled = false
        private var process: Process?
        private var processGroup: pid_t?
        private var timer: DispatchSourceTimer?
        private var readers: [Stream: DispatchSourceRead] = [:]
        private var status: Int32?
        private var stdout = Data(), stderrTail = Data()

        init(executable: URL, arguments: [String], directory: URL?, environment: [String: String]?,
             timeout: DispatchTimeInterval) {
            self.executable = executable
            self.arguments = arguments
            self.directory = directory
            self.environment = environment
            self.timeout = timeout
        }

        func run() async throws -> Output {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.cancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.reply = continuation
                    do { try self.launch() } catch { self.finish(.failure(error)) }
                }
            }
        }

        func cancel() {
            queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }

        private func launch() throws {
            let output = Pipe(), errors = Pipe()
            for handle in [output.fileHandleForReading, errors.fileHandleForReading] {
                let fd = handle.fileDescriptor
                let flags = fcntl(fd, F_GETFL)
                guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else { throw Self.ioError() }
            }
            let child = Process()
            child.executableURL = executable
            child.arguments = arguments
            child.currentDirectoryURL = directory
            child.environment = environment
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = output
            child.standardError = errors
            child.terminationHandler = { [weak self] child in
                let status = child.terminationStatus
                guard let self else { return }
                self.queue.async {
                    self.status = status
                    self.completeIfReady()
                }
            }
            try child.run()
            process = child
            // Foundation gives the child its own group on macOS. Verify before
            // using a group signal so uv's child can be stopped too.
            let pid = child.processIdentifier
            if getpgid(pid) == pid { processGroup = pid }
            watch(output.fileHandleForReading, stream: .stdout)
            watch(errors.fileHandleForReading, stream: .stderr)

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { [weak self] in self?.finish(.failure(Failure.timedOut)) }
            self.timer = timer
            timer.resume()
        }

        private func watch(_ handle: FileHandle, stream: Stream) {
            let fd = handle.fileDescriptor
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            reader.setEventHandler { [weak self] in self?.drain(fd, stream: stream) }
            reader.setCancelHandler { try? handle.close() }
            readers[stream] = reader
            reader.resume()
        }

        private func drain(_ fd: Int32, stream: Stream) {
            guard reply != nil, readers[stream] != nil else { return }
            // Limit each read so a busy pipe cannot starve the other stream or the timer.
            var bytes = [UInt8](repeating: 0, count: 32 << 10)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 {
                readers.removeValue(forKey: stream)?.cancel()
                completeIfReady()
            } else if count < 0 {
                if errno != EAGAIN && errno != EINTR { finish(.failure(Self.ioError())) }
            } else {
                switch stream {
                case .stdout:
                    guard stdout.count + count <= Self.stdoutLimit else {
                        finish(.failure(Failure.stdoutTooLarge))
                        return
                    }
                    stdout.append(contentsOf: bytes[..<count])
                case .stderr:
                    stderrTail.append(contentsOf: bytes[..<count])
                    if stderrTail.count > Self.stderrLimit { stderrTail = Data(stderrTail.suffix(Self.stderrLimit)) }
                }
            }
        }

        private static func ioError() -> POSIXError {
            POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        private func completeIfReady() {
            guard let status, readers.isEmpty else { return }
            finish(.success(Output(status: status, stdout: stdout, stderrTail: stderrTail)))
        }

        private func finish(_ result: Result<Output, Error>) {
            guard let reply else { return }
            self.reply = nil
            timer?.cancel()
            timer = nil
            for reader in readers.values { reader.cancel() }
            readers.removeAll()
            if case .failure = result, let process { Self.stop(process, group: processGroup) }
            process = nil
            reply.resume(with: result)
        }

        private static func stop(_ child: Process, group: pid_t?) {
            if let group {
                _ = kill(-group, SIGTERM)
            } else if child.isRunning {
                child.terminate()
            }
            // A child that ignores SIGTERM must not keep running indefinitely.
            // Do not wait for it (or for descendants holding a pipe) before replying.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) {
                guard child.isRunning else { return }
                _ = kill(group.map { -$0 } ?? child.processIdentifier, SIGKILL)
            }
        }
    }
}
