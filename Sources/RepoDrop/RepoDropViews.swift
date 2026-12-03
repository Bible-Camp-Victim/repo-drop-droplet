//
//  RepoDropViews.swift
//  RepoDrop
//
//  The shelf widget, the row in the notch and the settings pane.
//

import AppKit
import DroppyKit
import SwiftUI
import UniformTypeIdentifiers

extension Color {
    /// A colour with a value for dark surfaces and one for light ones.
    static func repoDrop(dark: (Double, Double, Double), light: (Double, Double, Double)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let value = isDark ? dark : light
            return NSColor(srgbRed: value.0, green: value.1, blue: value.2, alpha: 1)
        })
    }

    /// The droplet's own colour: a push on its way.
    static let repoDropAccent = repoDrop(dark: (0.66, 0.62, 1.00), light: (0.36, 0.30, 0.86))
    /// Replacing what is there.
    static let repoDropReplace = repoDrop(dark: (1.00, 0.66, 0.34), light: (0.78, 0.38, 0.04))
    /// Pushed.
    static let repoDropDone = repoDrop(dark: (0.40, 0.88, 0.58), light: (0.10, 0.56, 0.30))
    /// The tick on the solid green disc.
    static let repoDropOnDone = repoDrop(dark: (0.02, 0.13, 0.07), light: (1.00, 1.00, 1.00))
}

extension RepoDropDroplet {
    var tint: Color {
        switch phase {
        case .finished: return .repoDropDone
        case .failed: return .repoDropReplace
        case .idle, .pushing: return mode == .replace ? .repoDropReplace : .repoDropAccent
        }
    }

    var isPushing: Bool {
        if case .pushing = phase { return true }
        return false
    }

    /// "name" for the account's own repositories, "owner/name" for others.
    func title(of repository: GitHubRepository) -> String {
        guard let account, repository.fullName.lowercased().hasPrefix(account.login.lowercased() + "/") else {
            return repository.fullName
        }
        return repository.name
    }

    var targetTitle: String {
        switch target {
        case .existing(let repository): return title(of: repository)
        case .new(let name): return name
        case nil: return ""
        }
    }
}

// MARK: - Widget

struct RepoDropWidget: View {
    @ObservedObject var droplet: RepoDropDroplet

    var body: some View {
        DropletWidgetComposition {
            ShelfWidgetScaffold("Repo Drop", systemImage: "arrow.up.doc") {
                headerControls
            } content: {
                HStack(alignment: .center, spacing: DroppySpacing.md) {
                    RepoDropHero(droplet: droplet, showsCaption: true)
                    RepoDropDivider()
                    pane
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .animation(DroppyAnimation.state, value: droplet.phase)
                        .animation(DroppyAnimation.state, value: droplet.folder)
                        .animation(DroppyAnimation.state, value: droplet.account)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        } split: {
            ShelfWidgetScaffold("Repo Drop", systemImage: "arrow.up.doc") {
                headerControls
            } content: {
                HStack(alignment: .center, spacing: DroppySpacing.sm) {
                    RepoDropHero(droplet: droplet, showsCaption: false)
                    compactPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .animation(DroppyAnimation.state, value: droplet.phase)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $droplet.isDropTargeted) { providers in
            droplet.receive(providers)
        }
        .task { droplet.refreshRepositories() }
    }

    @ViewBuilder private var headerControls: some View {
        if droplet.isPushing {
            Button(String(dropletLocalized: "Cancel"), systemImage: "xmark") {
                droplet.cancel()
            }
            .labelStyle(.iconOnly)
            .help(String(dropletLocalized: "Cancel the push"))
        } else {
            if droplet.folder != nil, droplet.phase == .idle {
                Button(String(dropletLocalized: "Remove folder"), systemImage: "xmark") {
                    droplet.clearFolder()
                }
                .labelStyle(.iconOnly)
                .help(String(dropletLocalized: "Remove the folder"))
            }
            Button(String(dropletLocalized: "Settings"), systemImage: "gearshape") {
                _ = droplet.host?.workspace.openSettings()
            }
            .labelStyle(.iconOnly)
            .help(String(dropletLocalized: "Repo Drop settings"))
        }
    }

    // MARK: Alone on the shelf

    @ViewBuilder private var pane: some View {
        if !droplet.hasGit {
            message(
                String(dropletLocalized: "Git is not installed"),
                String(dropletLocalized: "Run xcode-select --install in Terminal, then restart Droppy.")
            )
            .transition(DroppyTransition.element)
        } else if droplet.account == nil {
            unlinked.transition(DroppyTransition.element)
        } else {
            switch droplet.phase {
            case .pushing:
                pushing.transition(DroppyTransition.element)
            case .finished(let summary):
                result(
                    summary.isUpToDate
                        ? String(dropletLocalized: "Already up to date")
                        : (summary.files == 1
                            ? String(dropletLocalized: "Pushed 1 file")
                            : String(dropletLocalized: "Pushed \(summary.files) files")),
                    summary.isUpToDate
                        ? String(dropletLocalized: "\(summary.repository) has everything in the folder.")
                        : summary.repository,
                    pills: [
                        RepoDropPill(
                            id: "open", title: String(dropletLocalized: "Open on GitHub"), systemImage: "arrow.up.right",
                            tint: .repoDropDone, isOn: true,
                            help: String(dropletLocalized: "Open it in your browser")
                        ) { droplet.openResult() },
                        RepoDropPill(
                            id: "done", title: String(dropletLocalized: "Done"), systemImage: "checkmark",
                            tint: .repoDropDone, isOn: false,
                            help: String(dropletLocalized: "Back to the folder")
                        ) { droplet.dismiss() },
                    ]
                )
                .transition(DroppyTransition.element)
            case .failed(let reason):
                result(
                    String(dropletLocalized: "Nothing was pushed"),
                    reason,
                    pills: [
                        RepoDropPill(
                            id: "back", title: String(dropletLocalized: "Back"), systemImage: "arrow.uturn.backward",
                            tint: .repoDropReplace, isOn: true,
                            help: String(dropletLocalized: "Back to the folder")
                        ) { droplet.dismiss() },
                    ]
                )
                .transition(DroppyTransition.element)
            case .idle:
                if droplet.folder == nil {
                    message(
                        droplet.isDropTargeted
                            ? String(dropletLocalized: "Let go to add it")
                            : String(dropletLocalized: "Drop a folder here"),
                        droplet.notice ?? String(dropletLocalized: "Or press the icon to choose one. You pick the repository before anything is pushed.")
                    )
                    .transition(DroppyTransition.element)
                } else {
                    bars.transition(DroppyTransition.element)
                }
            }
        }
    }

    private func message(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .droppyWidgetText(.title)
                .lineLimit(1)
            Text(detail)
                .droppyWidgetText(.secondary)
                .lineLimit(2)
        }
    }

    private func result(_ title: String, _ detail: String, pills: [RepoDropPill]) -> some View {
        VStack(alignment: .leading, spacing: DroppySpacing.xsm) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .droppyWidgetText(.title)
                    .lineLimit(1)
                Text(detail)
                    .droppyWidgetText(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            RepoDropPillBar(pills: pills, selection: nil)
        }
    }

    private var unlinked: some View {
        VStack(alignment: .leading, spacing: DroppySpacing.xsm) {
            message(
                droplet.isLinking
                    ? String(dropletLocalized: "Linking")
                    : String(dropletLocalized: "Link your GitHub account"),
                droplet.linkError ?? (droplet.hasGitHubCLI
                    ? String(dropletLocalized: "Use the GitHub CLI's sign-in, or paste a token.")
                    : String(dropletLocalized: "Paste a personal access token in settings."))
            )
            RepoDropPillBar(pills: linkPills, selection: nil)
                .disabled(droplet.isLinking)
        }
    }

    private var linkPills: [RepoDropPill] {
        var pills: [RepoDropPill] = []
        if droplet.hasGitHubCLI {
            pills.append(RepoDropPill(
                id: "cli", title: String(dropletLocalized: "Use GitHub CLI sign-in"), systemImage: "terminal",
                tint: .repoDropAccent, isOn: true,
                help: String(dropletLocalized: "Link with the account gh is signed in to")
            ) { droplet.linkWithGitHubCLI() })
        }
        pills.append(RepoDropPill(
            id: "token", title: String(dropletLocalized: "Paste a token"), systemImage: "key",
            tint: .repoDropAccent, isOn: !droplet.hasGitHubCLI,
            help: String(dropletLocalized: "Open Repo Drop's settings")
        ) { _ = droplet.host?.workspace.openSettings() })
        return pills
    }

    private var pushing: some View {
        VStack(alignment: .leading, spacing: DroppySpacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(dropletLocalized: "Pushing to \(droplet.targetTitle)"))
                    .droppyWidgetText(.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(droplet.stageLabel)
                    .droppyWidgetText(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .contentTransition(.numericText())
            }
            RepoDropProgressBar(progress: droplet.uploadProgress ?? 0, tint: droplet.tint)
        }
    }

    /// Two bars: where the folder goes, then how, with the push at the end.
    private var bars: some View {
        VStack(alignment: .leading, spacing: DroppySpacing.xsm) {
            RepoDropPillBar(pills: repositoryPills, selection: selectionID)
            HStack(spacing: DroppySpacing.xsm) {
                RepoDropPillBar(pills: optionPills, selection: nil)
                pushButton
            }
        }
    }

    private var selectionID: String? {
        switch droplet.target {
        case .existing(let repository): return "repo-\(repository.id)"
        case .new: return "new"
        case nil: return nil
        }
    }

    private var repositoryPills: [RepoDropPill] {
        var pills: [RepoDropPill] = []
        let name = droplet.newRepositoryName ?? ""
        let own = (droplet.account?.login.lowercased() ?? "") + "/" + name.lowercased()
        let match = droplet.repositories.first { $0.fullName.lowercased() == own }
        if match == nil, !name.isEmpty {
            pills.append(RepoDropPill(
                id: "new", title: String(dropletLocalized: "New: \(name)"), systemImage: "plus",
                tint: .repoDropAccent, isOn: droplet.target == .new(name: name),
                help: String(dropletLocalized: "Make a new repository named \(name)")
            ) { droplet.select(.new(name: name)) })
        }
        // The one named like the folder first, then the most recently pushed.
        let ordered = (match.map { [$0] } ?? []) + droplet.repositories.filter { $0 != match }
        for repository in ordered {
            pills.append(RepoDropPill(
                id: "repo-\(repository.id)", title: droplet.title(of: repository),
                systemImage: repository.isPrivate ? "lock.fill" : "book.closed.fill",
                tint: .repoDropAccent, isOn: droplet.target == .existing(repository),
                help: repository.isPrivate
                    ? String(dropletLocalized: "\(repository.fullName), private")
                    : String(dropletLocalized: "\(repository.fullName), public")
            ) { droplet.select(.existing(repository)) })
        }
        return pills
    }

    private var optionPills: [RepoDropPill] {
        if case .new = droplet.target {
            let isPrivate = droplet.newRepositoriesArePrivate
            return [
                RepoDropPill(
                    id: "private", title: String(dropletLocalized: "Private"), systemImage: "lock.fill",
                    tint: .repoDropAccent, isOn: isPrivate,
                    help: String(dropletLocalized: "Only you see the new repository")
                ) { droplet.set(true, for: "newRepositoriesArePrivate") },
                RepoDropPill(
                    id: "public", title: String(dropletLocalized: "Public"), systemImage: "globe",
                    tint: .repoDropAccent, isOn: !isPrivate,
                    help: String(dropletLocalized: "Anyone sees the new repository")
                ) { droplet.set(false, for: "newRepositoriesArePrivate") },
            ]
        }
        return [
            RepoDropPill(
                id: "add", title: String(dropletLocalized: "Add files"), systemImage: "plus.square.on.square",
                tint: .repoDropAccent, isOn: droplet.mode == .add,
                help: String(dropletLocalized: "Add the folder's files; nothing in the repository is removed")
            ) { droplet.setMode(.add) },
            RepoDropPill(
                id: "replace", title: String(dropletLocalized: "Replace all"), systemImage: "arrow.triangle.2.circlepath",
                tint: .repoDropReplace, isOn: droplet.mode == .replace,
                help: String(dropletLocalized: "The repository's files become exactly the folder's; its history keeps the old ones")
            ) { droplet.setMode(.replace) },
        ]
    }

    private var pushTitle: String {
        if case .new = droplet.target { return String(dropletLocalized: "Create and push") }
        return droplet.mode == .replace ? String(dropletLocalized: "Replace") : String(dropletLocalized: "Push")
    }

    private var pushButton: some View {
        Button {
            droplet.push()
        } label: {
            Label(pushTitle, systemImage: "arrow.up")
        }
        .buttonStyle(RepoDropActionButtonStyle(tint: droplet.tint))
        .disabled(!droplet.canPush)
        .help(String(dropletLocalized: "Push the folder to \(droplet.targetTitle)"))
    }

    // MARK: In a row

    @ViewBuilder private var compactPane: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(compactTitle)
                .droppyWidgetText(.title)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(compactDetail)
                .droppyWidgetText(.secondary)
                .monospacedDigit()
                .lineLimit(2)
                .truncationMode(.middle)
            if droplet.phase == .idle, droplet.folder != nil, droplet.account != nil {
                pushButton
            }
        }
    }

    private var compactTitle: String {
        switch droplet.phase {
        case .pushing: return String(dropletLocalized: "Pushing")
        case .finished(let summary):
            return summary.isUpToDate ? String(dropletLocalized: "Up to date") : String(dropletLocalized: "Pushed")
        case .failed: return String(dropletLocalized: "Not pushed")
        case .idle:
            if droplet.account == nil { return String(dropletLocalized: "Link GitHub") }
            return droplet.folder?.lastPathComponent ?? String(dropletLocalized: "Drop a folder")
        }
    }

    private var compactDetail: String {
        switch droplet.phase {
        case .pushing: return droplet.stageLabel
        case .finished(let summary): return summary.repository
        case .failed(let reason): return reason
        case .idle:
            if droplet.account == nil { return String(dropletLocalized: "Press the icon") }
            return droplet.folder == nil ? String(dropletLocalized: "Or press the icon") : droplet.targetTitle
        }
    }
}

// MARK: - The icon

/// The big icon: where a folder lands, and what the push is doing.
struct RepoDropHero: View {
    @ObservedObject var droplet: RepoDropDroplet
    let showsCaption: Bool

    @State private var isHovered = false
    private let diameter: CGFloat = 58

    var body: some View {
        Button {
            droplet.heroPressed()
        } label: {
            VStack(spacing: DroppySpacing.xs) {
                mark
                    .scaleEffect(droplet.isDropTargeted ? 1 : (isHovered && !droplet.isPushing ? 1 : 0.94))
                    .aspectRatio(1, contentMode: .fit)
                    .frame(minWidth: 36, idealWidth: diameter, maxWidth: diameter, minHeight: 36, idealHeight: diameter, maxHeight: diameter)
                if showsCaption {
                    Text(caption)
                        .droppyWidgetText(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: 104)
                        .fixedSize()
                        .layoutPriority(1)
                }
            }
        }
        .buttonStyle(RepoDropHeroButtonStyle(isHovered: isHovered))
        .onHover { isHovered = $0 }
        .disabled(droplet.isPushing)
        .help(help)
        .accessibilityLabel(help)
    }

    @ViewBuilder private var mark: some View {
        ZStack {
            switch droplet.phase {
            case .finished:
                Circle()
                    .fill(Color.repoDropDone)
                    .padding(6)
                Image(systemName: "checkmark")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(Color.repoDropOnDone)
            case .failed:
                tile
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.repoDropReplace)
            case .pushing:
                RepoDropRing(progress: droplet.uploadProgress, tint: droplet.tint, lineWidth: 3, isCompact: false)
                    .padding(6)
                Image(systemName: "arrow.up")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(droplet.tint)
            case .idle:
                tile
                Image(systemName: glyph)
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(droplet.tint)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .animation(DroppyAnimation.state, value: droplet.phase)
    }

    private var tile: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(droplet.tint.opacity(droplet.isDropTargeted ? 0.34 : (isHovered ? 0.22 : 0.14)))
            .animation(DroppyAnimation.state, value: droplet.isDropTargeted)
    }

    private var glyph: String {
        if droplet.account == nil { return "link" }
        if droplet.isDropTargeted { return "arrow.down" }
        return droplet.folder == nil ? "folder.badge.plus" : "folder.fill"
    }

    private var caption: String {
        switch droplet.phase {
        case .pushing: return droplet.stageLabel
        case .finished: return String(dropletLocalized: "Done")
        case .failed: return String(dropletLocalized: "Back")
        case .idle:
            if droplet.account == nil { return String(dropletLocalized: "Link") }
            return droplet.folder?.lastPathComponent ?? String(dropletLocalized: "Choose")
        }
    }

    private var help: String {
        switch droplet.phase {
        case .pushing: return String(dropletLocalized: "Pushing")
        case .finished, .failed: return String(dropletLocalized: "Back to the folder")
        case .idle:
            if droplet.account == nil { return String(dropletLocalized: "Link your GitHub account") }
            return droplet.folder == nil
                ? String(dropletLocalized: "Choose a folder")
                : String(dropletLocalized: "Choose another folder")
        }
    }
}

private struct RepoDropHeroButtonStyle: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .contentShape(Rectangle())
            .animation(.spring(response: 0.32, dampingFraction: 0.58), value: configuration.isPressed)
            .animation(.spring(response: 0.36, dampingFraction: 0.7), value: isHovered)
    }
}

/// A ring that fills with the upload, and turns while there is no number yet.
struct RepoDropRing: View {
    let progress: Double?
    let tint: Color
    let lineWidth: CGFloat
    /// In the notch, where Droppy's compact clock drives what moves.
    let isCompact: Bool

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.2), lineWidth: lineWidth)
            if let progress {
                Circle()
                    .trim(from: 0, to: max(0.03, min(1, progress)))
                    .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.3), value: progress)
            } else if isCompact {
                DroppyCompactClock(every: 0.1) { date in arc(at: date) }
            } else {
                DroppyWidgetTimeline(every: 0.1) { date in arc(at: date) }
            }
        }
    }

    private func arc(at date: Date) -> some View {
        let turns = (date.timeIntervalSinceReferenceDate + 0.1).truncatingRemainder(dividingBy: 9000) / 1.1
        return Circle()
            .trim(from: 0, to: 0.3)
            .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .rotationEffect(.degrees(turns * 360))
            .animation(.linear(duration: 0.1), value: turns)
    }
}

/// The short rule between the icon and the bars.
private struct RepoDropDivider: View {
    var body: some View {
        Capsule()
            .fill(AdaptiveColors.notchSurfaceCardHoverFill)
            .frame(width: 1.5)
            .padding(.vertical, DroppySpacing.md)
    }
}

private struct RepoDropProgressBar: View {
    let progress: Double
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.18))
                Capsule()
                    .fill(tint)
                    .frame(width: max(5, proxy.size.width * min(1, max(0, progress))))
                    .animation(.easeOut(duration: 0.3), value: progress)
            }
        }
        .frame(height: 5)
    }
}

// MARK: - Pills

struct RepoDropPill: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    let tint: Color
    let isOn: Bool
    let help: String
    let action: @MainActor () -> Void
}

/// One bar of pills that scrolls sideways. A pill fades and shrinks as it
/// leaves either end, and the bar itself fades on the edge that has more.
private struct RepoDropPillBar: View {
    let pills: [RepoDropPill]
    /// The pill to keep in view.
    let selection: String?

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DroppySpacing.xsm) {
                    ForEach(pills) { pill in
                        Button {
                            pill.action()
                        } label: {
                            Label(pill.title, systemImage: pill.systemImage)
                        }
                        .buttonStyle(RepoDropPillButtonStyle(tint: pill.tint, isOn: pill.isOn))
                        .help(pill.help)
                        .accessibilityAddTraits(pill.isOn ? .isSelected : [])
                        .id(pill.id)
                        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                            content
                                .opacity(phase.isIdentity ? 1 : 0.3)
                                .scaleEffect(phase.isIdentity ? 1 : 0.92)
                        }
                    }
                }
            }
            .droppyScrollEdgeFade(.horizontal)
            .onChange(of: selection) { _, selected in
                guard let selected else { return }
                withAnimation(DroppyAnimation.state) { reader.scrollTo(selected, anchor: .center) }
            }
        }
    }
}

/// A pill is the widget's content: an option's glyph and its name, lit in
/// its colour while it is the one chosen.
private struct RepoDropPillButtonStyle: ButtonStyle {
    let tint: Color
    let isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        Pill(configuration: configuration, tint: tint, isOn: isOn)
    }

    private struct Pill: View {
        let configuration: Configuration
        let tint: Color
        let isOn: Bool
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        private var wash: Double {
            if configuration.isPressed { return 0.36 }
            if isOn { return isHovered ? 0.34 : 0.26 }
            return isHovered ? 0.14 : 0.07
        }

        var body: some View {
            HStack(spacing: DroppySpacing.xs) {
                configuration.label
                    .labelStyle(.iconOnly)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isOn ? AnyShapeStyle(tint) : AnyShapeStyle(.secondary))
                    .symbolEffect(.bounce, value: isOn)
                configuration.label
                    .labelStyle(.titleOnly)
                    .droppyWidgetText(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .opacity(isOn ? 1 : 0.7)
            }
            .padding(.horizontal, DroppySpacing.smd)
            .padding(.vertical, DroppySpacing.xsm)
            .background((isOn ? tint : Color.primary).opacity(wash), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.93 : (isHovered ? 1.03 : 1))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
            .animation(.spring(response: 0.3, dampingFraction: 0.68), value: isHovered)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isOn)
            .animation(.spring(response: 0.26, dampingFraction: 0.55), value: configuration.isPressed)
        }
    }
}

/// The one action the widget is for: solid in its colour.
private struct RepoDropActionButtonStyle: ButtonStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        Action(configuration: configuration, tint: tint)
    }

    private struct Action: View {
        let configuration: Configuration
        let tint: Color
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            HStack(spacing: DroppySpacing.xs) {
                configuration.label
                    .labelStyle(.iconOnly)
                    .font(.system(size: 11, weight: .bold))
                configuration.label
                    .labelStyle(.titleOnly)
                    .droppyWidgetText(.secondary)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(colorScheme == .dark ? Color.black.opacity(0.85) : Color.white)
            .padding(.horizontal, DroppySpacing.smd)
            .padding(.vertical, DroppySpacing.xsm)
            .background(tint.opacity(configuration.isPressed ? 0.75 : (isHovered ? 1 : 0.92)), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.93 : (isHovered ? 1.03 : 1))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
            .animation(.spring(response: 0.3, dampingFraction: 0.68), value: isHovered)
            .animation(.spring(response: 0.26, dampingFraction: 0.55), value: configuration.isPressed)
        }
    }
}

// MARK: - Notch row

/// The running icon: an arrow in a ring that fills with the upload.
struct RepoDropCompactLeading: View {
    @ObservedObject var droplet: RepoDropDroplet

    var body: some View {
        ZStack {
            if droplet.isPushing {
                RepoDropRing(progress: droplet.uploadProgress, tint: droplet.tint, lineWidth: 1.8, isCompact: true)
            }
            Image(systemName: glyph)
                .font(.system(size: droplet.isPushing ? 8.5 : DroppyLiveActivityMetrics.iconSize, weight: .bold))
                .foregroundStyle(droplet.tint)
                .contentTransition(.symbolEffect(.replace))
        }
        .aspectRatio(1, contentMode: .fit)
        .padding(.vertical, DroppySpacing.xs)
        .accessibilityLabel(String(dropletLocalized: "Push to GitHub"))
    }

    private var glyph: String {
        switch droplet.phase {
        case .pushing: return "arrow.up"
        case .finished: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .idle: return "arrow.up.doc.fill"
        }
    }
}

struct RepoDropCompactTrailing: View {
    @ObservedObject var droplet: RepoDropDroplet

    var body: some View {
        Text(label)
            .font(.system(size: DroppyLiveActivityMetrics.labelFontSize, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(AdaptiveColors.notchSurfacePrimaryText)
            .lineLimit(1)
            .contentTransition(.numericText())
            .animation(DroppyAnimation.state, value: label)
    }

    private var label: String {
        switch droplet.phase {
        case .pushing:
            if let progress = droplet.uploadProgress {
                return progress.formatted(.percent.precision(.fractionLength(0)))
            }
            return String(dropletLocalized: "Push")
        case .finished(let summary):
            return summary.isUpToDate ? String(dropletLocalized: "No change") : String(dropletLocalized: "Pushed")
        case .failed: return String(dropletLocalized: "Failed")
        case .idle: return ""
        }
    }
}

// MARK: - Settings pane

struct RepoDropSettings: View {
    @ObservedObject var droplet: RepoDropDroplet
    @State private var token = ""
    @State private var message = ""

    var body: some View {
        DropletSettingsPane {
            DropletSettingsSection {
                settingsSectionHeader("GitHub account")
            } content: {
                DropletSettingsCard {
                    DropletControlRow(
                        title: "Account",
                        infoTip: "The token is kept in your Keychain and is sent only to GitHub."
                    ) {
                        HStack(spacing: DroppySpacing.sm) {
                            if let account = droplet.account {
                                Text(account.login)
                                    .font(.subheadline)
                                    .foregroundStyle(.green)
                                Button(String(dropletLocalized: "Unlink")) { droplet.unlink() }
                                    .controlSize(.small)
                            } else {
                                Text(droplet.isLinking
                                     ? String(dropletLocalized: "Linking")
                                     : String(dropletLocalized: "Not linked"))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if droplet.account == nil {
                        if droplet.hasGitHubCLI {
                            DropletControlRow(
                                title: "GitHub CLI",
                                infoTip: "Asks the gh command for the sign-in it already has."
                            ) {
                                Button(String(dropletLocalized: "Use its sign-in")) { droplet.linkWithGitHubCLI() }
                                    .controlSize(.small)
                                    .disabled(droplet.isLinking)
                            }
                        }
                        DropletControlRow(
                            title: "Personal access token",
                            infoTip: "A classic token with the repo scope, or a fine-grained one with read and write access to Contents. Add the workflow scope to push GitHub Actions files."
                        ) {
                            HStack(spacing: DroppySpacing.sm) {
                                SecureField("", text: $token, prompt: Text(String(dropletLocalized: "Token")))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 190)
                                    .onSubmit { link() }
                                Button(String(dropletLocalized: "Link")) { link() }
                                    .controlSize(.small)
                                    .disabled(token.isEmpty || droplet.isLinking)
                            }
                        }
                        if let error = droplet.linkError {
                            DropletControlRow(title: error) { EmptyView() }
                        }
                    }
                }
            }

            DropletSettingsSection {
                settingsSectionHeader("Pushing")
            } content: {
                DropletSettingsCard {
                    DropletToggleRow(
                        title: "New repositories are private",
                        subtitle: "You can still choose for each one on the shelf.",
                        isOn: droplet.binding("newRepositoriesArePrivate", default: true)
                    )
                    DropletControlRow(
                        title: "Commit message",
                        infoTip: "Left empty, the message names the folder: Add files from Website."
                    ) {
                        TextField("", text: $message, prompt: Text(String(dropletLocalized: "Add files from the folder")))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 240)
                            .onSubmit { droplet.set(message, for: "commitMessage") }
                            .onChange(of: message) { _, value in droplet.set(value, for: "commitMessage") }
                    }
                }
            }

            DropletSettingsSection {
                settingsSectionHeader("Notch")
            } content: {
                DropletSettingsCard {
                    DropletToggleRow(
                        title: "Show the push in the notch",
                        subtitle: "A running icon and how far the upload is, while the shelf is closed.",
                        isOn: droplet.binding("showsLiveActivity", default: true)
                    )
                    DropletToggleRow(
                        title: "Feedback",
                        subtitle: "Droppy's tick when a push starts and its cue when it lands.",
                        isOn: droplet.binding("playsFeedback", default: true)
                    )
                }
            }
        }
        .onAppear { message = droplet.commitMessage }
    }

    private func link() {
        droplet.link(token: token)
        token = ""
    }
}
