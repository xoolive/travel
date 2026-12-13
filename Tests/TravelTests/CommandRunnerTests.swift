import Darwin
import Foundation
import Testing
@testable import Travel

@Suite struct CommandRunnerTests {
    private static let shell = URL(fileURLWithPath: "/bin/sh")

    @Test func drainsBothPipesBeforeReturningExitStatus() async throws {
        let output = try await CommandRunner.run(Self.shell, arguments: ["-c", """
            exec 3>&2
            /bin/dd if=/dev/zero bs=65536 count=32 2>/dev/null &
            stdout=$!
            /bin/dd if=/dev/zero bs=65536 count=32 2>/dev/null >&3 &
            stderr=$!
            wait "$stdout" || exit 1
            wait "$stderr" || exit 1
            printf 'stdout end'
            printf '\\nstderr end\\n' >&2
            exit 7
            """], timeout: .seconds(10))
        #expect(output.status == 7)
        #expect(output.stdout.count == (2 << 20) + "stdout end".utf8.count)
        #expect(output.stdout.suffix(10) == Data("stdout end".utf8))
        #expect(output.stderrTail.count == 16 << 10)
        #expect(output.lastErrorLine == "stderr end")
    }

    @Test func rejectsOversizeReply() async {
        await #expect(throws: CommandRunner.Failure.stdoutTooLarge) {
            try await CommandRunner.run(URL(fileURLWithPath: "/bin/dd"),
                                        arguments: ["if=/dev/zero", "bs=65536", "count=80"], timeout: .seconds(10))
        }
    }

    @Test func timesOutACommandThatDoesNotExit() async {
        await #expect(throws: CommandRunner.Failure.timedOut) {
            try await CommandRunner.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["60"], timeout: .milliseconds(150))
        }
    }

    @Test func cancellingStopsRunningCommand() async throws {
        let pidFile = try temporaryFile("pid", "")
        defer { try? FileManager.default.removeItem(at: pidFile.deletingLastPathComponent()) }
        let task = Task {
            try await CommandRunner.run(Self.shell, arguments: ["-c", """
                trap '' TERM
                printf '%s\\n' "$$" > "$1"
                exec /bin/sleep 60
                """, "sh", pidFile.path], timeout: .seconds(10))
        }
        defer { task.cancel() }

        let clock = ContinuousClock()
        let ready = clock.now + .seconds(5)
        var pid: pid_t?
        while clock.now < ready {
            let text = try String(contentsOf: pidFile, encoding: .utf8)
            if let value = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), value > 0 {
                pid = value
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let startedPID = try #require(pid)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        let stopped = clock.now + .seconds(3)
        while clock.now < stopped, kill(startedPID, 0) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(kill(startedPID, 0) == -1)
    }

    @Test func launchErrorIsReturned() async {
        await #expect(throws: (any Error).self) {
            try await CommandRunner.run(URL(fileURLWithPath: "/no-such-command-\(UUID())"), arguments: [], timeout: .seconds(1))
        }
    }
}
