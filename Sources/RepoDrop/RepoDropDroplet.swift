//
//  RepoDropDroplet.swift
//  RepoDrop
//
//  Choose a folder, pick a repository on GitHub, push.
//

import AppKit
import Combine
import DroppyKit
import SwiftUI
import UniformTypeIdentifiers

/// The class Droppy's loader instantiates, named in the bundle's
/// `NSPrincipalClass`. Keep it empty: it runs before the host is ready.
@objc(RepoDropPrincipal)
public final class RepoDropPrincipal: NSObject, DropletPrincipal {
    public override init() { super.init() }

    @MainActor public func makeDroplet() -> AnyObject { RepoDropDroplet() }
}

/// Where the folder goes.
enum RepoDropTarget: Equatable {
    case existing(GitHubRepository)
    /// A repository that does not exist yet, made on the push.
    case new(name: String)
}

struct RepoDropSummary: Equatable {
    let repository: String
    let files: Int
    /// The commit, or the repository when nothing had to be pushed.
    let url: URL
    let isUpToDate: Bool
}

enum RepoDropPhase: Equatable {
    case idle
    case pushing(PushStage)
    case finished(RepoDropSummary)
    case failed(String)
}

/// Repo Drop.
@MainActor
public final class RepoDropDroplet: NSObject, ObservableObject, Droplet {
    /// Must equal `DroppyDropletID` in the bundle's Info.plist and `id` in
    /// droplet.json. The loader refuses the bundle if the three disagree.
    public nonisolated static let id: DropletID = "repo-drop"

    private(set) var host: DropletHost?

    /// The linked GitHub account; `nil` while none is.
    @Published private(set) var account: GitHubAccount?
    @Published private(set) var isLinking = false
    /// Why the last attempt to link failed.
    @Published private(set) var linkError: String?
    @Published private(set) var repositories: [GitHubRepository] = []
    @Published private(set) var isLoadingRepositories = false

    @Published private(set) var folder: URL?
    @Published private(set) var target: RepoDropTarget?
    @Published private(set) var mode: PushMode = .add
    @Published private(set) var phase: RepoDropPhase = .idle
    /// One line that goes away by itself ("That is a file, not a folder").
    @Published private(set) var notice: String?
    /// A folder is being dragged over the widget.
    @Published var isDropTargeted = false

    let hasGit = Tools.git() != nil
    let hasGitHubCLI = Tools.gitHubCLI() != nil

    private var token: String?
    private var pushTask: Task<Void, Never>?
    private var linkTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var lastRefresh: Date?
    private var generation = 0
    private var cancellables: Set<AnyCancellable> = []
    private let activitySubject = CurrentValueSubject<LiveActivityState?, Never>(nil)

    // MARK: Lifecycle

    public func activate(host: DropletHost) throws {
        self.host = host
        host.preferences.didChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.publishActivity()
            }
            .store(in: &cancellables)
        account = preference("account", GitHubAccount?.none)
        linkTask = Task { [weak self] in
            let stored = await Task.detached { Secrets.token() }.value
            guard let self, !Task.isCancelled else { return }
            self.token = stored
            if stored == nil { self.account = nil }
        }
        host.log.info("Repo Drop activated")
    }

    public func deactivate() {
        // Cancelling the push stops git and everything it started.
        for task in [pushTask, linkTask, refreshTask, noticeTask, settleTask] { task?.cancel() }
        pushTask = nil
        linkTask = nil
        refreshTask = nil
        noticeTask = nil
        settleTask = nil
        cancellables.removeAll()
        _ = host?.shelf.setHoldsOpen(false)
        phase = .idle
        activitySubject.send(nil)
        token = nil
        host = nil
    }

    // MARK: Preferences

    var newRepositoriesArePrivate: Bool { preference("newRepositoriesArePrivate", true) }
    var commitMessage: String { preference("commitMessage", "") }
    var showsLiveActivity: Bool { preference("showsLiveActivity", true) }
    var playsFeedback: Bool { preference("playsFeedback", true) }

    private func preference<Value: Codable>(_ key: String, _ defaultValue: Value) -> Value {
        host?.preferences.value(forKey: key, default: defaultValue) ?? defaultValue
    }

    func set<Value: Codable>(_ value: Value, for key: String) {
        host?.preferences.setValue(value, forKey: key)
        objectWillChange.send()
    }

    func binding(_ key: String, default defaultValue: Bool) -> Binding<Bool> {
        Binding(
            get: { [weak self] in self?.preference(key, defaultValue) ?? defaultValue },
            set: { [weak self] in self?.set($0, for: key) }
        )
    }

    private func feedback(_ cue: DropletFeedbackCue) {
        guard playsFeedback else { return }
        host?.feedback.play(cue)
    }

    // MARK: The account

    /// Links with a token the user pasted.
    func link(token candidate: String) {
        let candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, !isLinking else { return }
        startLinking { candidate }
    }

    /// Links with the sign-in the GitHub CLI already has.
    func linkWithGitHubCLI() {
        guard !isLinking, let tool = Tools.gitHubCLI() else { return }
        startLinking {
            let asked = try? await runTool(tool, ["auth", "token", "--hostname", "github.com"], timeout: .seconds(10))
            let token = asked?.output.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return asked?.status == 0 && !token.isEmpty ? token : nil
        }
    }

    private func startLinking(_ candidate: @escaping @Sendable () async -> String?) {
        isLinking = true
        linkError = nil
        linkTask?.cancel()
        linkTask = Task { [weak self] in
            var failure: String?
            var linked: (String, GitHubAccount)?
            if let token = await candidate() {
                do {
                    let account = try await GitHubClient(token: token).account()
                    let saved = await Task.detached { Secrets.save(token) }.value
                    if saved {
                        linked = (token, account)
                    } else {
                        failure = String(dropletLocalized: "The token could not be saved in your Keychain.")
                    }
                } catch GitHubError.unauthorized {
                    failure = String(dropletLocalized: "GitHub did not accept that token.")
                } catch GitHubError.offline {
                    failure = String(dropletLocalized: "GitHub could not be reached.")
                } catch {
                    failure = String(dropletLocalized: "GitHub did not answer as expected.")
                }
            } else {
                failure = String(dropletLocalized: "The GitHub CLI is not signed in. Run gh auth login in Terminal first.")
            }
            guard let self, !Task.isCancelled else { return }
            self.isLinking = false
            self.linkError = failure
            if let (token, account) = linked {
                self.token = token
                self.account = account
                self.set(Optional(account), for: "account")
                self.feedback(.success)
                self.refreshRepositories(force: true)
                if let folder = self.folder { self.setFolder(folder) }
            }
        }
    }

    func unlink() {
        pushTask?.cancel()
        refreshTask?.cancel()
        token = nil
        account = nil
        repositories = []
        target = nil
        lastRefresh = nil
        linkError = nil
        phase = .idle
        set(GitHubAccount?.none, for: "account")
        Task.detached { Secrets.remove() }
        publishActivity()
    }

    /// Reads the list again when it is older than a minute.
    func refreshRepositories(force: Bool = false) {
        guard let token, !isLoadingRepositories else { return }
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < 60 { return }
        isLoadingRepositories = true
        refreshTask = Task { [weak self] in
            let result = try? await GitHubClient(token: token).repositories()
            guard let self, !Task.isCancelled else { return }
            self.isLoadingRepositories = false
            guard let result else { return }
            self.lastRefresh = Date()
            // GitHub may answer with a list up to a minute old: keep a
            // repository made here that it does not know of yet.
            let fresh = Set(result.map(\.id))
            self.repositories = self.repositories.filter { self.created.contains($0.id) && !fresh.contains($0.id) } + result
            self.retarget()
        }
    }

    /// Repositories this droplet made since Droppy started.
    private var created: Set<Int> = []

    // MARK: The folder

    /// The big icon was pressed.
    func heroPressed() {
        switch phase {
        case .pushing:
            return
        case .finished, .failed:
            dismiss()
        case .idle:
            if account == nil {
                if hasGitHubCLI { linkWithGitHubCLI() } else { _ = host?.workspace.openSettings() }
            } else {
                chooseFolder()
            }
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(dropletLocalized: "Choose")
        panel.message = String(dropletLocalized: "Choose the folder to push to GitHub")
        _ = host?.shelf.setHoldsOpen(true)
        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .pushing = self.phase {} else { _ = self.host?.shelf.setHoldsOpen(false) }
                guard response == .OK, let url = panel.url else { return }
                self.setFolder(url)
                _ = self.host?.shelf.open(revealing: "repo-drop")
            }
        }
    }

    /// Something was dropped on the widget.
    func receive(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: URL.self) }) else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            Task { @MainActor [weak self] in
                guard let self, let url else { return }
                self.setFolder(url)
            }
        }
        return true
    }

    func setFolder(_ url: URL) {
        if case .pushing = phase { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            show(notice: String(dropletLocalized: "That is a file. Choose a folder."))
            return
        }
        folder = url.standardizedFileURL
        mode = .add
        phase = .idle
        target = nil
        retarget()
        feedback(.tick)
        refreshRepositories()
        publishActivity()
    }

    func clearFolder() {
        if case .pushing = phase { return }
        folder = nil
        target = nil
        phase = .idle
        publishActivity()
    }

    /// The name a new repository for the folder would get.
    var newRepositoryName: String? {
        folder.map { GitHubClient.repositoryName(for: $0.lastPathComponent) }
    }

    /// Picks the repository named like the folder, or a new one, unless the
    /// user has picked already.
    private func retarget() {
        guard let name = newRepositoryName, let account else { return }
        if case .existing(let chosen) = target {
            if repositories.contains(chosen) { return }
        }
        let own = account.login.lowercased() + "/" + name.lowercased()
        if let match = repositories.first(where: { $0.fullName.lowercased() == own }) {
            target = .existing(match)
        } else if case .existing = target {
            target = .new(name: name)
        } else if target == nil {
            target = .new(name: name)
        }
    }

    func select(_ target: RepoDropTarget) {
        guard phase == .idle else { return }
        self.target = target
        if case .new = target { mode = .add }
    }

    func setMode(_ mode: PushMode) {
        guard phase == .idle else { return }
        self.mode = mode
    }

    private func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: The push

    var canPush: Bool {
        phase == .idle && folder != nil && target != nil && token != nil && hasGit
    }

    func push() {
        guard canPush, let folder, let target, let token, let account, let git = Tools.git(), let host else { return }
        generation += 1
        let run = generation
        let mode = mode
        let isPrivate = newRepositoriesArePrivate
        let custom = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = custom.isEmpty
            ? (mode == .replace ? "Replace contents with \(folder.lastPathComponent)" : "Add files from \(folder.lastPathComponent)")
            : custom
        let workDirectory = host.environment.containerDirectory.appendingPathComponent("work", isDirectory: true)
        phase = .pushing(.preparing)
        settleTask?.cancel()
        _ = host.shelf.setHoldsOpen(true)
        feedback(.tick)
        publishActivity()

        pushTask = Task { [weak self] in
            var made: GitHubRepository?
            let result: Result<(GitHubRepository, PushOutcome), PushError>
            do {
                let repository: GitHubRepository
                switch target {
                case .existing(let existing):
                    repository = existing
                case .new(let name):
                    repository = try await GitHubClient(token: token).createRepository(name: name, isPrivate: isPrivate)
                    made = repository
                }
                let request = PushRequest(
                    folder: folder, repository: repository.fullName, branch: repository.defaultBranch, mode: mode,
                    message: message, authorName: account.commitName, authorEmail: account.commitEmail,
                    token: token, git: git, workDirectory: workDirectory
                )
                let outcome = try await PushEngine(request: request) { [weak self] stage in
                    Task { @MainActor [weak self] in self?.advance(to: stage, run: run) }
                }.run()
                result = .success((repository, outcome))
            } catch let error as PushError {
                result = .failure(error)
            } catch let error as GitHubError {
                result = .failure(.failed(Self.message(for: error)))
            } catch {
                result = .failure(Task.isCancelled ? .cancelled : .failed(String(dropletLocalized: "Something went wrong.")))
            }
            guard let self, self.generation == run else { return }
            self.finish(result, made: made)
        }
    }

    func cancel() {
        guard case .pushing = phase else { return }
        pushTask?.cancel()
    }

    /// Back to the folder and its options.
    func dismiss() {
        if case .pushing = phase { return }
        phase = .idle
        publishActivity()
    }

    private func advance(to stage: PushStage, run: Int) {
        guard run == generation, case .pushing(let current) = phase else { return }
        // Reports arrive one hop behind each other; never step back.
        if case .uploading(let old) = current {
            guard case .uploading(let new) = stage, (new ?? 0) >= (old ?? 0) else { return }
        }
        phase = .pushing(stage)
        publishActivity()
    }

    private func finish(_ result: Result<(GitHubRepository, PushOutcome), PushError>, made: GitHubRepository?) {
        _ = host?.shelf.setHoldsOpen(false)
        if let made {
            created.insert(made.id)
            if !repositories.contains(where: { $0.id == made.id }) { repositories.insert(made, at: 0) }
            target = .existing(made)
        }
        switch result {
        case .success((let repository, let outcome)):
            switch outcome {
            case .pushed(let files, let commit):
                let url = repository.htmlURL.appendingPathComponent("commit").appendingPathComponent(commit)
                phase = .finished(RepoDropSummary(repository: repository.fullName, files: files, url: url, isUpToDate: false))
            case .upToDate:
                phase = .finished(RepoDropSummary(repository: repository.fullName, files: 0, url: repository.htmlURL, isUpToDate: true))
            }
            mode = .add
            feedback(.success)
        case .failure(.cancelled):
            phase = .idle
        case .failure(let error):
            phase = .failed(Self.message(for: error))
            host?.log.info("Repo Drop push failed")
        }
        publishActivity()
        // The row in the notch goes after a few seconds; the widget keeps
        // the result until it is dismissed.
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.activitySubject.send(nil)
        }
    }

    func openResult() {
        guard case .finished(let summary) = phase else { return }
        _ = host?.workspace.open(summary.url)
    }

    static func message(for error: PushError) -> String {
        switch error {
        case .cancelled: return String(dropletLocalized: "Cancelled.")
        case .timedOut: return String(dropletLocalized: "GitHub took too long. Nothing was pushed.")
        case .emptyFolder: return String(dropletLocalized: "There is nothing in the folder to push.")
        case .notAllowed: return String(dropletLocalized: "GitHub refused. The token may not write to this repository.")
        case .repositoryMissing: return String(dropletLocalized: "GitHub could not find the repository, or the token cannot see it.")
        case .offline: return String(dropletLocalized: "GitHub could not be reached.")
        case .changedMeanwhile: return String(dropletLocalized: "Someone else pushed in the meantime. Push again.")
        case .fileTooLarge: return String(dropletLocalized: "A file is over GitHub's 100 MB limit. Nothing was pushed.")
        case .protectedBranch: return String(dropletLocalized: "The branch is protected. GitHub takes changes to it through a pull request.")
        case .workflowScope: return String(dropletLocalized: "The folder changes GitHub Actions workflows, and the token may not.")
        case .nestedRepository(let path): return String(dropletLocalized: "\(path) is a Git repository of its own. Push it by itself, or remove its .git folder.")
        case .failed(let reason): return reason.isEmpty ? String(dropletLocalized: "The push failed.") : reason
        }
    }

    static func message(for error: GitHubError) -> String {
        switch error {
        case .unauthorized: return String(dropletLocalized: "GitHub no longer accepts the token. Link the account again in settings.")
        case .forbidden: return String(dropletLocalized: "The token may not create repositories.")
        case .nameTaken: return String(dropletLocalized: "A repository with that name exists already. Pick it from the list.")
        case .invalidName: return String(dropletLocalized: "GitHub did not accept the repository's name.")
        case .offline: return String(dropletLocalized: "GitHub could not be reached.")
        case .unexpected: return String(dropletLocalized: "GitHub did not answer as expected.")
        }
    }

    // MARK: Pictures

    /// Puts the droplet in a state to draw, without an account or a push.
    func stage(account: GitHubAccount?, repositories: [GitHubRepository], folder: URL?, target: RepoDropTarget?, mode: PushMode, phase: RepoDropPhase) {
        self.account = account
        self.repositories = repositories
        self.folder = folder
        self.target = target
        self.mode = mode
        self.phase = phase
    }
}

// MARK: - Shelf widget

extension RepoDropDroplet: ShelfWidgetCompositionProviding {
    public var widgetDescriptors: [ShelfWidgetDescriptor] {
        [
            ShelfWidgetDescriptor(
                id: "repo-drop",
                title: "Repo Drop",
                systemImage: "arrow.up.doc",
                layoutTraits: ShelfWidgetLayoutTraits(
                    single: ShelfWidgetModeSize(width: 440, height: .fitting(range: 104...124)),
                    split: ShelfWidgetModeSize(width: 230, contentHeight: 72),
                    header: .standard
                ),
                searchKeywords: ["github", "git", "repository", "push", "upload", "folder", "commit"]
            )
        ]
    }

    public func makeWidgetContent(_ id: ShelfWidgetID, layout: ShelfWidgetLayout) -> AnyView {
        AnyView(RepoDropWidget(droplet: self))
    }

    public func makeWidgetSettingsPopover(_ id: ShelfWidgetID) -> AnyView? { nil }
}

// MARK: - Live activity

extension RepoDropDroplet: LiveActivityProviding {
    public var liveActivityState: AnyPublisher<LiveActivityState?, Never> {
        activitySubject.eraseToAnyPublisher()
    }

    public func makeCompactLeading() -> AnyView {
        AnyView(RepoDropCompactLeading(droplet: self))
    }

    public func makeCompactTrailing() -> AnyView {
        AnyView(RepoDropCompactTrailing(droplet: self))
    }

    fileprivate func publishActivity() {
        guard host != nil, showsLiveActivity else {
            activitySubject.send(nil)
            return
        }
        switch phase {
        case .pushing:
            activitySubject.send(
                LiveActivityState(
                    priority: .progress,
                    accessibilityTitle: String(dropletLocalized: "Pushing to GitHub"),
                    accessibilityValue: { [weak self] in self?.stageLabel ?? "" }
                )
            )
        case .finished:
            activitySubject.send(
                LiveActivityState(priority: .status, accessibilityTitle: String(dropletLocalized: "Pushed to GitHub"))
            )
        case .failed:
            activitySubject.send(
                LiveActivityState(priority: .status, accessibilityTitle: String(dropletLocalized: "The push to GitHub failed"))
            )
        case .idle:
            activitySubject.send(nil)
        }
    }

    /// What the push is doing, in a word or two.
    var stageLabel: String {
        guard case .pushing(let stage) = phase else { return "" }
        switch stage {
        case .preparing: return String(dropletLocalized: "Preparing")
        case .fetching: return String(dropletLocalized: "Fetching")
        case .staging: return String(dropletLocalized: "Reading files")
        case .committing: return String(dropletLocalized: "Committing")
        case .uploading(let progress):
            guard let progress else { return String(dropletLocalized: "Uploading") }
            return progress.formatted(.percent.precision(.fractionLength(0)))
        }
    }

    /// How far the upload is, once git says.
    var uploadProgress: Double? {
        guard case .pushing(.uploading(let progress)) = phase else { return nil }
        return progress
    }
}

// MARK: - Settings pane

extension RepoDropDroplet: SettingsPaneProviding {
    public func makeSettingsPane(context: SettingsPaneContext) -> AnyView {
        AnyView(RepoDropSettings(droplet: self))
    }

    public var settingsSearchEntries: [SettingsSearchEntry] {
        [SettingsSearchEntry(title: "Repo Drop", keywords: ["github", "git", "token", "repository", "push", "commit"])]
    }
}

// MARK: - URLs

extension RepoDropDroplet: DropletURLHandling {
    /// `droppy://droplet/repo-drop/folder?path=/full/path` puts a folder on
    /// the widget, for a script, a Shortcut or a Finder Quick Action. It
    /// only chooses the folder: nothing is pushed until Push is pressed, and
    /// anything that is not a folder on this Mac is ignored.
    public func handle(_ request: DropletURLRequest) {
        guard request.path == "folder", let path = request.query["path"],
              path.hasPrefix("/"), path.utf8.count < 2048 else { return }
        setFolder(URL(fileURLWithPath: path, isDirectory: true))
    }
}
