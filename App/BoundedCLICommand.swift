import Foundation
import Darwin
import SwitcherCore

/// Bounds only this newly spawned helper. Never captures raw output in persistent logs.
enum BoundedCLICommand {
    struct Output: Sendable { let status: Int32; let text: String; let timedOut: Bool }
    private static let ownLock = NSLock()
    private static var own: Set<Int32> = []
    /// Helpers this app spawned (status, renewal, usage). They are not user terminals.
    static func ownProcessIDs() -> Set<Int32> { ownLock.lock(); defer { ownLock.unlock() }; return own }
    private static func track(_ pid: Int32) { ownLock.lock(); own.insert(pid); ownLock.unlock() }
    static func track(_ pid: Int32, _ running: Bool) { if running { track(pid) } else { untrack(pid) } }
    private static func untrack(_ pid: Int32) { ownLock.lock(); own.remove(pid); ownLock.unlock() }
    static func run(home: URL, executable: URL, arguments: [String], inherited: [String: String],
                                timeoutSeconds: TimeInterval, graceSeconds: TimeInterval, combineStderr: Bool = true,
                                input: Data? = nil, workingDirectory: URL? = nil, observeStatus: Bool = false) async throws -> Output {
        try await Task.detached(priority: .utility) {
            let temporaryDirectory: URL?
            let directory: URL
            if let workingDirectory {
                temporaryDirectory = nil
                directory = workingDirectory
            } else {
                let created = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-current-cli-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                temporaryDirectory = created
                directory = created
            }
            defer { if let temporaryDirectory { try? FileManager.default.removeItem(at: temporaryDirectory) } }
            let process = Process(), output = Pipe()
            process.executableURL = executable; process.arguments = arguments
            process.environment = inherited
            process.currentDirectoryURL = directory
            process.standardInput = FileHandle.nullDevice
            if let input {
                let pipe = Pipe()
                let writer = pipe.fileHandleForWriting
                // A bounded, nonblocking write before launch keeps a request
                // header out of the process arguments and off disk.
                guard input.count <= 4096, fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
                    throw SafetyError("额度请求输入不可用。")
                }
                try writer.write(contentsOf: input)
                try writer.close()
                process.standardInput = pipe
            }
            process.standardOutput = output; process.standardError = combineStderr ? output : FileHandle.nullDevice
            let fd = output.fileHandleForReading.fileDescriptor
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw SafetyError("官方 CLI 输出通道不可用。") }
            let queue = DispatchQueue(label: "switcher.current-cli-output")
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            // Drain on a single queue. Keep bounded diagnostic text in memory
            // only, and return a classification rather than the raw output.
            let capture = RenewalOutputCapture()
            source.setEventHandler { capture.drain(fd) }
            source.setCancelHandler { try? output.fileHandleForReading.close() }
            source.resume()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Output, Error>) in
                let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
                let terminate = DispatchWorkItem { if process.isRunning { process.terminate() } }
                let forceStop = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
                process.terminationHandler = { child in
                    terminate.cancel(); forceStop.cancel(); child.terminationHandler = nil
                    untrack(child.processIdentifier)
                    queue.async {
                        capture.drain(fd); source.cancel()
                        let result = Output(status: child.terminationStatus, text: capture.text,
                                            timedOut: ProcessInfo.processInfo.systemUptime >= deadline)
                        continuation.resume(returning: result)
                    }
                }
                do {
                    try process.run()
                    track(process.processIdentifier)
                    try? output.fileHandleForWriting.close()
                    // auth status may itself be finishing an official login refresh. CLIStatusReader
                    // times out its observer separately. Never interrupt that write for a UI deadline.
                    let statusProbe = arguments == ["auth", "status"] && observeStatus
                    // A hung helper must not occupy its per-directory slot forever. This
                    // infrastructure watchdog only owns our noninteractive status child.
                    let watchdog = statusProbe ? max(180, timeoutSeconds) : timeoutSeconds
                    DispatchQueue.global().asyncAfter(deadline: .now() + watchdog, execute: terminate)
                    DispatchQueue.global().asyncAfter(deadline: .now() + watchdog + graceSeconds, execute: forceStop)
                } catch {
                    process.terminationHandler = nil
                    terminate.cancel(); forceStop.cancel()
                    try? output.fileHandleForWriting.close()
                    queue.async { source.cancel(); continuation.resume(throwing: error) }
                }
            }
        }.value
    }
}

private final class RenewalOutputCapture: @unchecked Sendable {
    private var data = Data()
    var text: String { String(decoding: data, as: UTF8.self) }
    func drain(_ fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 {
                data.append(contentsOf: bytes.prefix(count))
                if data.count > 65536 { data.removeFirst(data.count - 65536) }
            } else if count < 0 && errno == EINTR { continue }
            else { return }
        }
    }
}
