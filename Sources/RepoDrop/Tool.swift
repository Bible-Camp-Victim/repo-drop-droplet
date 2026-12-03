//
//  Tool.swift
//  RepoDrop
//
//  Runs a command-line tool with a deadline, and finds the two this droplet
//  uses: git, and the GitHub CLI when it is installed.
//

import Foundation

struct ToolResult: Sendable {
    let status: Int32
    let output: String
    let errors: String
}

enum ToolError: Error {
    /// Stopped by the deadline or by a cancelled task.
    case stopped
    case notStarted
}

enum Tools {
    /// A real git, never the stub in /usr/bin that asks to install one.
    static func git() -> URL? {
        var candidates: [String] = []
        if let developer = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") {
            candidates.append(developer + "/usr/bin/git")
        }
        candidates += [
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
        ]
        return firstExecutable(candidates)
    }

    static func gitHubCLI() -> URL? {
        firstExecutable(["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"])
    }

    private static func firstExecutable(_ paths: [String]) -> URL? {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }
}

/// Builds the termination closure outside any actor: Foundation calls it on
/// a background queue, where a main-actor closure traps.
nonisolated func makeTerminationHandler(
    continuation: AsyncStream<Process.TerminationReason>.Continuation
) -> @Sendable (Process) -> Void {
    { finished in
        finished.terminationHandler = nil
        continuation.yield(finished.terminationReason)
        continuation.finish()
    }
}

/// What a pipe said, the last quarter megabyte of it.
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        if data.count > 262_144 { data.removeFirst(data.count - 262_144) }
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private func drain(_ handle: FileHandle, into collector: Collector, each: (@Sendable (String) -> Void)?) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                collector.append(chunk)
                each?(String(decoding: chunk, as: UTF8.self))
            }
            continuation.resume()
        }
    }
}

/// Runs a tool and returns what it printed. Never blocks the calling actor,
/// gives up after `timeout`, and takes everything the tool started with it,
/// on the deadline or when the calling task is cancelled.
func runTool(
    _ tool: URL,
    _ arguments: [String],
    in directory: URL? = nil,
    environment: [String: String] = [:],
    timeout: Duration = .seconds(30),
    onErrorOutput: (@Sendable (String) -> Void)? = nil
) async throws -> ToolResult {
    let process = Process()
    process.executableURL = tool
    process.arguments = arguments
    if let directory { process.currentDirectoryURL = directory }
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    let outputPipe = Pipe()
    let errorPipe = Pipe()
    process.standardOutput = outputPipe
    process.standardError = errorPipe
    process.standardInput = FileHandle.nullDevice

    let (exits, exit) = AsyncStream.makeStream(of: Process.TerminationReason.self)
    process.terminationHandler = makeTerminationHandler(continuation: exit)
    do {
        try process.run()
    } catch {
        throw ToolError.notStarted
    }

    // Process starts the tool in a process group of its own, so a negative
    // pid signals the tool and everything it started, and never Droppy.
    let group = -process.processIdentifier
    let expired = Flag()
    let deadline = Task {
        try await Task.sleep(for: timeout)
        expired.set()
        kill(group, SIGTERM)
        try await Task.sleep(for: .seconds(2))
        kill(group, SIGKILL)
    }
    defer { deadline.cancel() }

    let output = Collector()
    let errors = Collector()
    let outputHandle = outputPipe.fileHandleForReading
    let errorHandle = errorPipe.fileHandleForReading
    let reading = Task.detached {
        async let first: Void = drain(outputHandle, into: output, each: nil)
        async let second: Void = drain(errorHandle, into: errors, each: onErrorOutput)
        _ = await (first, second)
    }

    return try await withTaskCancellationHandler {
        await reading.value
        var signalled = false
        for await reason in exits where reason == .uncaughtSignal { signalled = true }
        // A tool that catches the signal exits by itself with a failure of
        // its own; it was still stopped.
        if signalled || expired.isSet || Task.isCancelled { throw ToolError.stopped }
        return ToolResult(status: process.terminationStatus, output: output.text, errors: errors.text)
    } onCancel: {
        kill(group, SIGTERM)
    }
}
