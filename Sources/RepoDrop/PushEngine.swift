//
//  PushEngine.swift
//  RepoDrop
//
//  Pushes a folder to a repository as one commit on top of what is there.
//  It drives git with a repository of its own in the droplet's container, so
//  nothing is written into the folder, and it never forces a push: the
//  repository's history always keeps what was there before.
//

import Foundation

enum PushMode: String, Codable, Sendable {
    /// The folder's files are added to the repository; nothing is removed.
    case add
    /// The repository's files become exactly the folder's.
    case replace
}

enum PushStage: Sendable, Equatable {
    case preparing
    case fetching
    case staging
    case committing
    /// How far the upload is, 0 to 1, once git says.
    case uploading(Double?)
}

struct PushRequest: Sendable {
    var folder: URL
    /// "owner/name".
    var repository: String
    var branch: String
    var mode: PushMode
    var message: String
    var authorName: String
    var authorEmail: String
    var token: String
    var git: URL
    /// Where the temporary repository goes; removed when the push ends.
    var workDirectory: URL
}

enum PushOutcome: Sendable, Equatable {
    case pushed(files: Int, commit: String)
    /// The repository already has everything in the folder.
    case upToDate
}

enum PushError: Error, Equatable {
    case cancelled
    case timedOut
    /// Nothing in the folder to push (or everything in it is ignored).
    case emptyFolder
    /// GitHub refused the token for this repository.
    case notAllowed
    case repositoryMissing
    case offline
    /// Someone pushed between the fetch and the push.
    case changedMeanwhile
    case fileTooLarge
    case protectedBranch
    /// The token may not change files under .github/workflows.
    case workflowScope
    /// A folder inside the folder is a Git repository of its own.
    case nestedRepository(String)
    case failed(String)
}

struct PushEngine: Sendable {
    let request: PushRequest
    let progress: @Sendable (PushStage) -> Void

    private static let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    func run() async throws -> PushOutcome {
        let gitDirectory = request.workDirectory.appendingPathComponent(UUID().uuidString + ".git", isDirectory: true)
        try? FileManager.default.createDirectory(at: request.workDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: gitDirectory) }
        do {
            return try await push(in: gitDirectory)
        } catch ToolError.stopped {
            throw Task.isCancelled ? PushError.cancelled : PushError.timedOut
        } catch ToolError.notStarted {
            throw PushError.failed("git could not be started")
        } catch is CancellationError {
            throw PushError.cancelled
        }
    }

    private func push(in gitDirectory: URL) async throws -> PushOutcome {
        let url = "https://github.com/\(request.repository).git"
        let branch = request.branch
        let head = "refs/heads/\(branch)"

        progress(.preparing)
        try await git(gitDirectory, ["init", "-q"]).orThrow()
        try await git(gitDirectory, ["symbolic-ref", "HEAD", head]).orThrow()
        // Finder's own files never belong in a repository.
        try? Data(".DS_Store\n".utf8).write(to: gitDirectory.appendingPathComponent("info/exclude"))

        let remote = try await git(gitDirectory, ["ls-remote", "--heads", url, head], timeout: .seconds(45))
        guard remote.status == 0 else { throw Self.reason(for: remote.errors) }
        let hasParent = !remote.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if hasParent {
            progress(.fetching)
            let fetch = try await git(
                gitDirectory,
                ["fetch", "-q", "--depth", "1", "--no-tags", url, "+\(head):refs/remotes/origin/\(branch)"],
                timeout: .seconds(600)
            )
            guard fetch.status == 0 else { throw Self.reason(for: fetch.errors) }
            try await git(gitDirectory, ["update-ref", head, "refs/remotes/origin/\(branch)"]).orThrow()
        }

        progress(.staging)
        if hasParent, request.mode == .add {
            // Start from what the repository has, so nothing in it is removed.
            try await git(gitDirectory, ["read-tree", head]).orThrow()
            try await git(gitDirectory, ["add", "--ignore-removal", "--", "."], timeout: .seconds(900)).orThrow()
        } else {
            try await git(gitDirectory, ["add", "-A", "--", "."], timeout: .seconds(900)).orThrow()
        }

        // What the commit would change, and whether a folder in it is a
        // repository of its own (git would record a link to it, not its files).
        let base = hasParent ? head : Self.emptyTree
        let staged = try await git(gitDirectory, ["diff", "--cached", "--raw", "--no-renames", "-z", base]).orThrow()
        let fields = staged.output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var changed = 0
        var index = 0
        while index + 1 < fields.count {
            let meta = fields[index].split(separator: " ")
            if meta.count >= 2, meta[1] == "160000" { throw PushError.nestedRepository(fields[index + 1]) }
            changed += 1
            index += 2
        }
        if changed == 0 {
            if hasParent { return .upToDate }
            throw PushError.emptyFolder
        }
        if request.mode == .replace || !hasParent {
            let listed = try await git(gitDirectory, ["ls-files", "-z"]).orThrow()
            if listed.output.isEmpty { throw PushError.emptyFolder }
        }

        progress(.committing)
        try await git(gitDirectory, ["commit", "-q", "--no-verify", "-m", request.message]).orThrow()
        let commit = try await git(gitDirectory, ["rev-parse", "HEAD"]).orThrow()
            .output.trimmingCharacters(in: .whitespacesAndNewlines)

        progress(.uploading(nil))
        let progress = progress
        let upload = try await git(
            gitDirectory,
            ["push", "--progress", url, "HEAD:\(head)"],
            timeout: .seconds(3600),
            onErrorOutput: { text in
                // "Writing objects:  45% (9/20), 1.2 MiB | 800 KiB/s"
                guard let range = text.range(of: #"Writing objects:\s+(\d+)%"#, options: [.regularExpression, .backwards]) else { return }
                let digits = text[range].filter(\.isNumber)
                if let percent = Double(digits) { progress(.uploading(min(1, percent / 100))) }
            }
        )
        guard upload.status == 0 else { throw Self.reason(for: upload.errors) }
        return .pushed(files: changed, commit: commit)
    }

    // MARK: git

    private func git(
        _ gitDirectory: URL,
        _ arguments: [String],
        timeout: Duration = .seconds(60),
        onErrorOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> ToolResult {
        try Task.checkCancellation()
        // The token travels in the environment, never in the arguments, where
        // every process on the Mac could read it.
        let basic = Data("x-access-token:\(request.token)".utf8).base64EncodedString()
        let config: [(String, String)] = [
            ("http.https://github.com/.extraheader", "Authorization: Basic \(basic)"),
            ("credential.helper", ""),
            ("commit.gpgsign", "false"),
            ("core.hooksPath", "/dev/null"),
            ("user.name", request.authorName),
            ("user.email", request.authorEmail),
            ("gc.auto", "0"),
            ("core.fsmonitor", "false"),
            ("core.quotePath", "false"),
            ("advice.addEmbeddedRepo", "false"),
        ]
        var environment: [String: String] = [
            "GIT_DIR": gitDirectory.path,
            "GIT_WORK_TREE": request.folder.path,
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ASKPASS": "/usr/bin/false",
            "GIT_SSH_COMMAND": "ssh -oBatchMode=yes",
            "GIT_OPTIONAL_LOCKS": "0",
            "LC_ALL": "C",
            "GIT_CONFIG_COUNT": String(config.count),
        ]
        for (offset, entry) in config.enumerated() {
            environment["GIT_CONFIG_KEY_\(offset)"] = entry.0
            environment["GIT_CONFIG_VALUE_\(offset)"] = entry.1
        }
        return try await runTool(
            request.git, arguments, in: request.folder, environment: environment,
            timeout: timeout, onErrorOutput: onErrorOutput
        )
    }

    /// Why git gave up, from what it and GitHub said.
    static func reason(for errors: String) -> PushError {
        let text = errors.lowercased()
        if text.contains("gh001") || text.contains("file size limit") || text.contains("large files detected") { return .fileTooLarge }
        if text.contains("gh006") || text.contains("protected branch") { return .protectedBranch }
        if text.contains("workflow") && text.contains("scope") { return .workflowScope }
        if text.contains("fetch first") || text.contains("non-fast-forward") { return .changedMeanwhile }
        if text.contains("repository not found") { return .repositoryMissing }
        if text.contains("could not resolve host") || text.contains("failed to connect") || text.contains("timed out") { return .offline }
        if text.contains("authentication failed") || text.contains("could not read username") || text.contains("403") || text.contains("permission") && text.contains("denied") { return .notAllowed }
        let lines = errors.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let line = lines.last { $0.hasPrefix("remote: error:") || $0.hasPrefix("fatal:") || $0.hasPrefix("error:") } ?? lines.last ?? ""
        return .failed(String(line.prefix(140)))
    }
}

private extension ToolResult {
    /// The result, or the reason the command failed.
    @discardableResult
    func orThrow() throws -> ToolResult {
        guard status == 0 else { throw PushEngine.reason(for: errors) }
        return self
    }
}
