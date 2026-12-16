import AppKit
import Darwin
import Foundation

/// Hook-driven tasks only (Cursor/Claude agent-state + zsh task-state). No `ps` / `lsof` scans.
@MainActor
final class TerminalTaskMonitor: ObservableObject {
    @Published private(set) var tasks: [TerminalTask] = []
    @Published private(set) var lastCompletion: TaskCompletionEvent?
    /// Frontmost iTerm/Ghostty tty (normalized). Used to prefer that session's title in the notch.
    @Published private(set) var frontmostTTY: String?

    private var known: [String: TrackedTask] = [:]
    private var completionClearWork: DispatchWorkItem?
    private var refreshTask: Task<Void, Never>?
    private var refreshGeneration: UInt64 = 0
    private var refreshPending = false
    private var pendingRefreshWork: DispatchWorkItem?
    private var sessionNameCache: [String: String] = [:]
    /// Last known good chat title per conversation / session (survives resume).
    private var titlesByConversationId: [String: String] = [:]
    private var titleRefreshTask: Task<Void, Never>?
    /// After empty/useless osascript, wait before retrying the same candidates.
    private var titleRefreshCooldownUntil = Date.distantPast
    private var titleRefreshLastCandidateKeys: Set<String> = []
    private var watchers: [DirectoryWatcher] = []
    /// Per-session `meta.json` dirs under `~/.grok/agent-host/sessions/<id>/`.
    /// Keyed by lowercased conversation id so we can add/remove without tearing all watchers.
    private var sessionTitleWatchersById: [String: DirectoryWatcher] = [:]
    /// Session ids we still need to watch but whose directory was missing at last sync.
    private var pendingSessionWatchIds: Set<String> = []
    private var aliveCheckTimer: Timer?
    private var frontmostPollTimer: Timer?
    /// Skip overlapping AppleScript probes when a poll is still in flight.
    private var frontmostProbeTask: Task<Void, Never>?
    /// In-flight refresh should still honor a later `force` with a near-immediate follow-up.
    private var forceRefreshPending = false
    /// Last observed mtimes of `pid-*.json` under agent-state (ignore hook.log-only noise).
    private var lastAgentPidStateMtimes: [String: Date] = [:]
    /// Generation token so overlapping meta-title loads don't apply stale results.
    private var metaTitleLoadGeneration: UInt64 = 0

    private let aliveCheckInterval: TimeInterval = 45
    /// Poll focused tab so switching Cursor ↔ Claude updates the compact title.
    private let frontmostPollInterval: TimeInterval = 1.5
    /// Coalesce hook FS bursts (agent can write many times per turn).
    private let hookDebounceInterval: TimeInterval = 0.5
    private let hookFollowUpInterval: TimeInterval = 0.2
    /// When a forced refresh arrives during an in-flight collect, retry almost immediately.
    private let forceFollowUpInterval: TimeInterval = 0.05
    /// osascript empty / Automation denied.
    private let titleRefreshFailureCooldown: TimeInterval = 60
    /// Terminal still has a placeholder name — chat title usually appears within a few seconds.
    private let titleRefreshPlaceholderCooldown: TimeInterval = 3
    /// After resume, ignore the tab's pre-existing name until it changes (or this timeout).
    private let titleStaleAcceptAfter: TimeInterval = 15

    private var workspaceObservers: [NSObjectProtocol] = []
    private var terminalsWereRunning = false

    private struct TrackedTask {
        var pid: Int32
        var kind: TerminalTaskKind
        var provider: AgentProvider?
        var command: String
        var title: String
        var tty: String?
        var conversationId: String?
        /// iTerm name present when this conversation bound — likely the *previous* chat on that tab.
        var ignoredSessionTitle: String?
        var titleGuardStartedAt: Date?
        var workingDirectory: URL?
        var startedAt: Date
        var wasBusy: Bool
        var state: TerminalTaskState
        var completionEmitted: Bool
    }

    private final class DirectoryWatcher {
        let source: DispatchSourceFileSystemObject
        let fd: CInt
        init(source: DispatchSourceFileSystemObject, fd: CInt) {
            self.source = source
            self.fd = fd
        }
    }

    func start() {
        pause()
        startDirectoryWatchers()
        startAliveCheckTimer()
        startFrontmostPollTimer()
        startTerminalPresenceObserver()
        refresh(force: true)
        refreshFrontmostTTY()
    }

    func pause() {
        aliveCheckTimer?.invalidate()
        aliveCheckTimer = nil
        frontmostPollTimer?.invalidate()
        frontmostPollTimer = nil
        frontmostProbeTask?.cancel()
        frontmostProbeTask = nil
        stopTerminalPresenceObserver()
        pendingRefreshWork?.cancel()
        pendingRefreshWork = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration &+= 1
        refreshPending = false
        forceRefreshPending = false
        metaTitleLoadGeneration &+= 1
        stopDirectoryWatchers()
        titleRefreshTask?.cancel()
        titleRefreshTask = nil
        titleRefreshCooldownUntil = Date.distantPast
        titleRefreshLastCandidateKeys = []
        lastAgentPidStateMtimes = [:]
    }

    func resume() {
        start()
    }

    func clearCompletionBanner() {
        lastCompletion = nil
        completionClearWork?.cancel()
    }

    func refresh(force: Bool = false) {
        if refreshTask != nil {
            refreshPending = true
            if force { forceRefreshPending = true }
            return
        }

        if !force {
            refreshPending = true
            schedulePendingRefresh(after: hookDebounceInterval)
            return
        }

        forceRefreshPending = false

        // Quit terminals must stay quit: no osascript, and no leftover notch tasks.
        let running = TerminalController.anySupportedTerminalRunning()
        terminalsWereRunning = running
        if !running {
            clearTasksBecauseTerminalsGone()
            return
        }

        let generation = refreshGeneration

        refreshTask = Task { [weak self] in
            let collected = await Task.detached(priority: .utility) {
                AgentHookService.pruneStaleStateFiles()
                ShellHookService.pruneStaleStateFiles()
                let snapshot = Self.collectFromHooks()
                let mtimes = Self.agentPidStateMtimes()
                return (snapshot, mtimes)
            }.value

            guard let self else { return }
            guard generation == self.refreshGeneration else { return }
            if Task.isCancelled {
                self.finishRefresh(runAgain: false, generation: generation)
                return
            }
            // Terminal may have quit while we were collecting.
            if !TerminalController.anySupportedTerminalRunning() {
                self.terminalsWereRunning = false
                self.clearTasksBecauseTerminalsGone()
                self.finishRefresh(runAgain: false, generation: generation)
                return
            }
            self.lastAgentPidStateMtimes = collected.1
            self.apply(collected.0)
            self.finishRefresh(runAgain: true, generation: generation)
            self.scheduleTitleRefreshIfNeeded()
        }
    }

    // MARK: - Timers / watchers

    private func startAliveCheckTimer() {
        aliveCheckTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: aliveCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(force: true) }
        }
        timer.tolerance = 5
        aliveCheckTimer = timer
    }

    private func startFrontmostPollTimer() {
        frontmostPollTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: frontmostPollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshFrontmostTTY() }
        }
        timer.tolerance = 0.4
        frontmostPollTimer = timer
    }

    private func refreshFrontmostTTY() {
        guard TerminalController.anySupportedTerminalRunning() else {
            if frontmostTTY != nil { frontmostTTY = nil }
            return
        }
        // Only poll while something is in the notch — stop AppleScript when idle.
        let activeCount = known.values.filter { $0.state.isActiveInNotch }.count
        guard activeCount >= 1 else {
            if frontmostTTY != nil { frontmostTTY = nil }
            return
        }
        // Don't stack osascript if the previous probe is still running.
        guard frontmostProbeTask == nil else { return }

        frontmostProbeTask = Task { [weak self] in
            let tty = await Task.detached(priority: .utility) {
                TerminalController.frontmostTTY()
            }.value
            guard let self else { return }
            self.frontmostProbeTask = nil
            guard !Task.isCancelled else { return }
            // nil = frontmost is not a terminal; keep last known so Cursor/IDE focus
            // doesn't reshuffle the compact title to a wrong session.
            guard let tty else { return }
            let normalized = TerminalController.normalizedTTY(tty)
            if self.frontmostTTY != normalized {
                self.frontmostTTY = normalized
                // Re-sort / re-pick compact title without re-reading hook files.
                self.publishTasks()
            }
        }
    }

    private func startTerminalPresenceObserver() {
        stopTerminalPresenceObserver()
        terminalsWereRunning = TerminalController.anySupportedTerminalRunning()

        let center = NSWorkspace.shared.notificationCenter
        let supported = Set(TerminalController.App.allCases.map(\.bundleIdentifier))

        let launch = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let bid = Self.bundleID(from: note), supported.contains(bid) else { return }
            // queue: .main → already on the main actor; avoid an extra Task hop.
            MainActor.assumeIsolated {
                self?.checkTerminalPresence()
            }
        }

        let terminate = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let bid = Self.bundleID(from: note), supported.contains(bid) else { return }
            if let app = TerminalController.App.from(bundleIdentifier: bid) {
                TerminalController.forget(app: app)
            }
            MainActor.assumeIsolated {
                self?.checkTerminalPresence()
            }
        }

        workspaceObservers = [launch, terminate]
    }

    private func stopTerminalPresenceObserver() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers = []
    }

    private nonisolated static func bundleID(from note: Notification) -> String? {
        (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
            .bundleIdentifier
    }

    private func checkTerminalPresence() {
        let running = TerminalController.anySupportedTerminalRunning()
        defer { terminalsWereRunning = running }
        if !running {
            if terminalsWereRunning || !known.isEmpty || !tasks.isEmpty || lastCompletion != nil {
                clearTasksBecauseTerminalsGone()
            }
            return
        }
        if !terminalsWereRunning {
            // Terminal just came back — rebuild from hooks.
            refresh(force: true)
        }
    }

    /// Drop notch tasks/banners when iTerm and Ghostty are both gone.
    private func clearTasksBecauseTerminalsGone() {
        let hadTitleRefresh = titleRefreshTask != nil
            || titleRefreshCooldownUntil != Date.distantPast
            || !titleRefreshLastCandidateKeys.isEmpty
        let hadState = !known.isEmpty || !sessionNameCache.isEmpty || !tasks.isEmpty || lastCompletion != nil
        guard hadTitleRefresh || hadState else { return }

        titleRefreshTask?.cancel()
        titleRefreshTask = nil
        titleRefreshCooldownUntil = Date.distantPast
        titleRefreshLastCandidateKeys = []
        sessionNameCache = [:]
        known = [:]
        if !tasks.isEmpty {
            tasks = []
        }
        clearCompletionBanner()
    }

    private func startDirectoryWatchers() {
        stopDirectoryWatchers()
        let agentDir = AgentHookService.stateDirectory
        for dir in [agentDir, ShellHookService.stateDirectory] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let isAgentState = dir.path == agentDir.path
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .extend],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if isAgentState {
                    // Only skip debounce when a pid-*.json actually changed — not hook.log.
                    self.handleAgentStateDirectoryEvent()
                } else {
                    self.refresh(force: false)
                }
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            watchers.append(DirectoryWatcher(source: source, fd: fd))
        }

        // New session folders under agent-host/sessions (attach watchers; do not re-read all metas).
        let sessionsRoot = GrokSessionTitleStore.sessionsRoot
        try? FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)
        let sessionsFd = open(sessionsRoot.path, O_EVTONLY)
        if sessionsFd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: sessionsFd,
                eventMask: [.write, .rename, .delete, .extend],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if self.syncSessionTitleWatchers() {
                    self.scheduleGrokMetaTitlesFromDisk()
                }
            }
            source.setCancelHandler {
                close(sessionsFd)
            }
            source.resume()
            watchers.append(DirectoryWatcher(source: source, fd: sessionsFd))
        }
        _ = syncSessionTitleWatchers()
    }

    /// Force-refresh only when `pid-*.json` mtimes/set changed (idle→running must stay fast).
    private func handleAgentStateDirectoryEvent() {
        let current = Self.agentPidStateMtimes()
        if current == lastAgentPidStateMtimes {
            // Likely log / tmp noise inside the directory — ignore.
            return
        }
        // Update signature optimistically so bursty duplicate events don't stack work;
        // refresh() will refresh the signature again after collect.
        lastAgentPidStateMtimes = current
        refresh(force: true)
    }

    nonisolated private static func agentPidStateMtimes() -> [String: Date] {
        let dir = AgentHookService.stateDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }

        var result: [String: Date] = [:]
        for url in files {
            let name = url.lastPathComponent
            guard name.hasPrefix("pid-"), url.pathExtension == "json" else { continue }
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))
                .flatMap(\.contentModificationDate) ?? .distantPast
            result[name] = mtime
        }
        return result
    }

    private func stopDirectoryWatchers() {
        for watcher in watchers {
            watcher.source.cancel()
        }
        watchers = []
        stopSessionTitleWatchers()
    }

    private func stopSessionTitleWatchers() {
        for watcher in sessionTitleWatchersById.values {
            watcher.source.cancel()
        }
        sessionTitleWatchersById = [:]
        pendingSessionWatchIds = []
    }

    /// Watch each known session dir so `meta.json` title writes update the notch.
    /// Returns true when at least one new watcher was successfully attached.
    @discardableResult
    private func syncSessionTitleWatchers() -> Bool {
        let desired = Set(
            known.values.compactMap { tracked -> String? in
                guard tracked.kind == .agent, tracked.provider == .grok,
                      let conv = tracked.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !conv.isEmpty
                else { return nil }
                return conv.lowercased()
            }
        )

        var attachedNew = false

        // Drop watchers for sessions we no longer track.
        for id in sessionTitleWatchersById.keys where !desired.contains(id) {
            sessionTitleWatchersById[id]?.source.cancel()
            sessionTitleWatchersById.removeValue(forKey: id)
        }
        pendingSessionWatchIds = pendingSessionWatchIds.intersection(desired)

        let missing = desired
            .subtracting(sessionTitleWatchersById.keys)
            .union(pendingSessionWatchIds)

        for id in missing {
            let dir = GrokSessionTitleStore.sessionsRoot.appendingPathComponent(id, isDirectory: true)
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else {
                // Directory may not exist yet — retry on the next sessions-root event / apply.
                pendingSessionWatchIds.insert(id)
                continue
            }
            pendingSessionWatchIds.remove(id)
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .extend],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                self?.scheduleGrokMetaTitlesFromDisk()
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            sessionTitleWatchersById[id] = DirectoryWatcher(source: source, fd: fd)
            attachedNew = true
        }
        return attachedNew
    }

    /// Prefer Grok `meta.json` titles over placeholders / tab leftovers (async read).
    private func scheduleGrokMetaTitlesFromDisk() {
        let ids = known.values.compactMap { tracked -> String? in
            guard tracked.kind == .agent, tracked.provider == .grok else { return nil }
            return tracked.conversationId
        }
        guard !ids.isEmpty else { return }
        metaTitleLoadGeneration &+= 1
        let generation = metaTitleLoadGeneration
        Task { [weak self] in
            let titles = await Task.detached(priority: .utility) {
                GrokSessionTitleStore.titles(for: ids)
            }.value
            guard let self else { return }
            guard generation == self.metaTitleLoadGeneration else { return }
            self.applyGrokMetaTitles(titles)
        }
    }

    private func applyGrokMetaTitles(_ titles: [String: String]) {
        guard !titles.isEmpty else { return }
        var changed = false
        for id in known.keys {
            guard var tracked = known[id], tracked.kind == .agent,
                  tracked.provider == .grok,
                  let conv = tracked.conversationId?.lowercased(),
                  let meta = titles[conv],
                  !Self.isPlaceholderAgentTitle(meta)
            else { continue }
            rememberAgentTitle(meta, conversationId: conv)
            if tracked.title != meta {
                tracked.title = meta
                tracked.ignoredSessionTitle = nil
                tracked.titleGuardStartedAt = nil
                known[id] = tracked
                changed = true
            }
        }
        if changed {
            publishTasks()
        }
    }

    private func schedulePendingRefresh(after delay: TimeInterval) {
        pendingRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRefreshWork = nil
            guard self.refreshPending, self.refreshTask == nil else { return }
            self.refreshPending = false
            self.refresh(force: true)
        }
        pendingRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, delay), execute: work)
    }

    private func finishRefresh(runAgain: Bool, generation: UInt64) {
        guard generation == refreshGeneration else { return }
        refreshTask = nil
        let again = runAgain && refreshPending
        let urgent = forceRefreshPending
        refreshPending = false
        guard again else {
            forceRefreshPending = false
            return
        }
        // Preserve urgency across the follow-up scheduling hop.
        forceRefreshPending = urgent
        schedulePendingRefresh(after: urgent ? forceFollowUpInterval : hookFollowUpInterval)
        refreshPending = true
    }

    /// Terminal tab titles for active agents that still need a confirmed chat name.
    private func scheduleTitleRefreshIfNeeded() {
        guard titleRefreshTask == nil else { return }
        guard TerminalController.anySupportedTerminalRunning() else { return }

        let candidates = known.values.filter { tracked in
            guard tracked.kind == .agent, tracked.state.isActiveInNotch else { return false }
            guard let tty = tracked.tty, !tty.isEmpty else { return false }
            let needsFallbackTitle = Self.isPlaceholderAgentTitle(tracked.title)
            let awaitingFreshName = tracked.ignoredSessionTitle != nil
            let missingCache = sessionNameCache[tty] == nil
            return needsFallbackTitle || awaitingFreshName || missingCache
        }
        guard !candidates.isEmpty else { return }

        let keys = Set(candidates.map { "\($0.pid):\($0.tty ?? "")" })
        // Same set still unresolved → honor cooldown (empty Automation result, etc.).
        if Date() < titleRefreshCooldownUntil, keys.isSubset(of: titleRefreshLastCandidateKeys) {
            return
        }
        titleRefreshLastCandidateKeys = keys

        titleRefreshTask = Task { [weak self] in
            let names = await Task.detached(priority: .utility) {
                guard TerminalController.anySupportedTerminalRunning() else { return [String: String]() }
                return Self.uniqueTTYNames(TerminalController.listSessionSummaries())
            }.value
            guard let self else { return }
            defer { self.titleRefreshTask = nil }
            guard !Task.isCancelled else { return }

            if !TerminalController.anySupportedTerminalRunning() {
                self.clearTasksBecauseTerminalsGone()
                return
            }

            if names.isEmpty {
                // Automation denied / no sessions — don't hammer osascript.
                self.titleRefreshCooldownUntil = Date().addingTimeInterval(self.titleRefreshFailureCooldown)
                return
            }

            if names != self.sessionNameCache {
                self.sessionNameCache = names
            }
            self.scheduleGrokMetaTitlesFromDisk()
            self.applyTitlesFromCache()

            let stillNeed = self.known.values.contains { tracked in
                guard tracked.kind == .agent, tracked.state.isActiveInNotch else { return false }
                guard let tty = tracked.tty, !tty.isEmpty else { return false }
                return Self.isPlaceholderAgentTitle(tracked.title) || tracked.ignoredSessionTitle != nil
            }
            if stillNeed {
                // Placeholder / stale tab name — retry soon until the title catches up.
                self.titleRefreshCooldownUntil = Date().addingTimeInterval(self.titleRefreshPlaceholderCooldown)
                let keysSnapshot = self.titleRefreshLastCandidateKeys
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + self.titleRefreshPlaceholderCooldown + 0.05
                ) { [weak self] in
                    guard let self else { return }
                    // Only re-kick if we are still waiting on the same placeholders.
                    if self.titleRefreshLastCandidateKeys == keysSnapshot {
                        self.scheduleTitleRefreshIfNeeded()
                    }
                }
            } else {
                self.titleRefreshCooldownUntil = Date.distantPast
            }
        }
    }

    private func applyTitlesFromCache() {
        var changed = false
        for id in known.keys {
            guard var tracked = known[id], tracked.kind == .agent,
                  let tty = tracked.tty,
                  let name = sessionNameCache[tty],
                  !name.isEmpty
            else { continue }
            let cleaned = Self.cleanedSessionTitle(name)
            guard !cleaned.isEmpty else { continue }
            if Self.isPlaceholderAgentTitle(cleaned) {
                // Don't lock onto job leftovers ("Cursor Agent（Python）"); keep refreshing.
                let fallback = tracked.provider?.defaultTitle ?? AgentProvider.cursor.defaultTitle
                if Self.isPlaceholderAgentTitle(tracked.title), tracked.title != fallback {
                    tracked.title = fallback
                    known[id] = tracked
                    changed = true
                }
                continue
            }

            let ignored = tracked.ignoredSessionTitle
            let isStaleBaseline = ignored != nil && cleaned == ignored
            if isStaleBaseline {
                let waited = tracked.titleGuardStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                if waited < titleStaleAcceptAfter {
                    // Tab still shows the pre-resume name — don't adopt it yet.
                    continue
                }
                // Same-tab resume: name never changed; accept after timeout.
            }

            // Grok: once we have a real meta/memory title, don't let OSC/tab noise overwrite it.
            if tracked.provider == .grok, !Self.isPlaceholderAgentTitle(tracked.title) {
                if tracked.ignoredSessionTitle != nil || tracked.titleGuardStartedAt != nil {
                    tracked.ignoredSessionTitle = nil
                    tracked.titleGuardStartedAt = nil
                    known[id] = tracked
                    changed = true
                }
                continue
            }

            // iTerm moved on from the baseline, or stale timeout elapsed.
            tracked.ignoredSessionTitle = nil
            tracked.titleGuardStartedAt = nil
            if tracked.title != cleaned {
                tracked.title = cleaned
            }
            rememberAgentTitle(cleaned, conversationId: tracked.conversationId)
            known[id] = tracked
            changed = true
        }
        if changed {
            publishTasks()
        }
    }

    /// Snapshot the tab name at bind time and prefer session / remembered title for this conversation.
    private func bindAgentTitleGuard(
        _ tracked: inout TrackedTask,
        sessionTitle: String?,
        grokMetaTitles: [String: String]
    ) {
        let baseline: String? = {
            guard let tty = tracked.tty, let name = sessionNameCache[tty], !name.isEmpty else { return nil }
            let cleaned = Self.cleanedSessionTitle(name)
            guard !cleaned.isEmpty, !Self.isPlaceholderAgentTitle(cleaned) else { return nil }
            return cleaned
        }()
        tracked.ignoredSessionTitle = baseline
        tracked.titleGuardStartedAt = Date()
        let fallback = tracked.provider?.defaultTitle ?? AgentProvider.cursor.defaultTitle
        if let sessionTitle, !sessionTitle.isEmpty, !Self.isPlaceholderAgentTitle(sessionTitle) {
            tracked.title = sessionTitle
            rememberAgentTitle(sessionTitle, conversationId: tracked.conversationId)
            tracked.ignoredSessionTitle = nil
            tracked.titleGuardStartedAt = nil
        } else if tracked.provider == .grok,
                  let conv = tracked.conversationId, !conv.isEmpty,
                  let meta = grokMetaTitles[conv.lowercased()] ?? grokMetaTitles[conv],
                  !Self.isPlaceholderAgentTitle(meta) {
            tracked.title = meta
            rememberAgentTitle(meta, conversationId: conv)
            tracked.ignoredSessionTitle = nil
            tracked.titleGuardStartedAt = nil
        } else if let conv = tracked.conversationId, !conv.isEmpty,
                  let remembered = titlesByConversationId[conv.lowercased()]
                    ?? titlesByConversationId[conv],
                  !Self.isPlaceholderAgentTitle(remembered) {
            tracked.title = remembered
        } else {
            tracked.title = fallback
        }
        titleRefreshCooldownUntil = Date.distantPast
        titleRefreshLastCandidateKeys = []
    }

    private func rememberAgentTitle(_ title: String, conversationId: String?) {
        guard let conversationId, !conversationId.isEmpty else { return }
        guard !Self.isPlaceholderAgentTitle(title) else { return }
        titlesByConversationId[conversationId.lowercased()] = title
        // Soft cap so a long-lived process doesn't grow forever.
        if titlesByConversationId.count > 80 {
            let drop = titlesByConversationId.count - 60
            for key in titlesByConversationId.keys.prefix(drop) {
                titlesByConversationId.removeValue(forKey: key)
            }
        }
    }

    nonisolated private static func uniqueTTYNames(_ sessions: [TerminalSession]) -> [String: String] {
        var names: [String: String] = [:]
        for session in sessions where !session.tty.isEmpty {
            names[session.tty] = session.name
        }
        return names
    }

    /// Strip job markers / decorative glyphs from terminal titles.
    nonisolated private static func cleanedSessionTitle(_ sessionName: String) -> String {
        sessionName
            .replacingOccurrences(
                of: #"\s*\(agent\)\s*"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            // Ghostty often prefixes with ✳ / ● / emoji.
            .replacingOccurrences(
                of: #"^[✳✱*●•◆◇★☆➤›>]+\s*"#,
                with: "",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// New chats often show "Cursor Agent（Python）" / bare job names before the real title exists.
    /// "Claude Code" is a normal Ghostty surface title — keep it (do not treat as placeholder).
    /// Bare "grok"/"Grok" is Grok's default OSC title before `meta.json` has a real name.
    nonisolated private static func isPlaceholderAgentTitle(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        if t.caseInsensitiveCompare("Cursor Agent") == .orderedSame { return true }
        // Bare "Claude" / "Grok" are our own fallback labels, not real chat titles yet.
        if t.caseInsensitiveCompare("Claude") == .orderedSame { return true }
        if t.caseInsensitiveCompare("Grok") == .orderedSame { return true }
        if t.caseInsensitiveCompare("agent") == .orderedSame { return true }
        // Grok idle OSC: "grok" or " - grok"
        if t.range(of: #"^(?:-\s*)?grok$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        if t.range(
            of: #"^Cursor Agent\s*[（(][^）)]*[）)]$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
        let bare: Set<String> = [
            "python", "python3", "node", "nodejs", "zsh", "bash", "sh", "fish", "ruby", "java"
        ]
        return bare.contains(t.lowercased())
    }

    // MARK: - Collect

    private struct HookSnapshot: Sendable {
        let rows: [HookRow]
        /// Prefetched off the main actor: lowercased conversationId → meta title.
        let grokMetaTitles: [String: String]
    }

    private struct HookRow: Sendable {
        let pid: Int32
        let kind: TerminalTaskKind
        let provider: AgentProvider?
        let state: String
        let command: String
        let title: String
        let cwd: String?
        let tty: String?
        let conversationId: String?
        let sessionTitle: String?
        let alive: Bool
    }

    nonisolated private static func collectFromHooks() -> HookSnapshot {
        var rows: [HookRow] = []

        for (pid, hook) in AgentHookService.loadStatesByPID() {
            let alive = kill(pid, 0) == 0
            let tty = hook.tty.map(TerminalController.normalizedTTY)
            let command: String
            switch hook.provider {
            case .claude:
                command = hook.conversationId.map { "claude --resume \($0)" } ?? "claude"
            case .cursor:
                command = hook.conversationId.map { "agent --resume \($0)" } ?? "agent"
            case .grok:
                command = hook.conversationId.map { "grok --resume \($0)" } ?? "grok"
            }
            // Never trust terminal tab names at collect time — title is often from a
            // previous chat on `--resume`. Titles are applied on the main actor with
            // a stale-baseline guard + per-conversation memory.
            rows.append(
                HookRow(
                    pid: pid,
                    kind: .agent,
                    provider: hook.provider,
                    state: hook.state.rawValue,
                    command: command,
                    title: hook.provider.defaultTitle,
                    cwd: hook.cwd,
                    tty: tty,
                    conversationId: hook.conversationId,
                    sessionTitle: hook.sessionTitle,
                    alive: alive
                )
            )
        }

        for (pid, task) in ShellHookService.loadStatesByPID() {
            let alive = kill(pid, 0) == 0
            let tty = task.tty.map(TerminalController.normalizedTTY)
            rows.append(
                HookRow(
                    pid: pid,
                    kind: task.kind,
                    provider: nil,
                    state: task.state.rawValue,
                    command: task.command,
                    title: task.title.isEmpty ? task.kind.title : task.title,
                    cwd: task.cwd,
                    tty: tty,
                    conversationId: nil,
                    sessionTitle: nil,
                    alive: alive
                )
            )
        }

        let grokIds = rows.compactMap { row -> String? in
            guard row.provider == .grok, let conv = row.conversationId, !conv.isEmpty else { return nil }
            return conv
        }
        let grokMetaTitles = GrokSessionTitleStore.titles(for: grokIds)
        return HookSnapshot(rows: rows, grokMetaTitles: grokMetaTitles)
    }

    // MARK: - Apply

    private func apply(_ snapshot: HookSnapshot) {
        var nextKnown: [String: TrackedTask] = [:]
        var completions: [TaskCompletionEvent] = []
        let now = Date()

        for row in snapshot.rows {
            let id = "\(row.kind.rawValue)-\(row.pid)"
            let parsedState = TerminalTaskState(rawValue: row.state)
            let isBusy = row.kind == .agent
                ? (parsedState?.isActiveInNotch == true)
                : row.state == "running"

            if !row.alive {
                if let previous = known[id], previous.wasBusy, !previous.completionEmitted {
                    completions.append(
                        TaskCompletionEvent(
                            id: UUID(),
                            taskID: id,
                            title: previous.title,
                            subtitle: previous.kind == .agent ? "Agent session ended" : "Finished",
                            kind: previous.kind,
                            tty: previous.tty
                        )
                    )
                }
                continue
            }

            // git/npm: idle means the command finished — emit DONE, don't keep tracking.
            if row.kind != .agent, !isBusy {
                if let previous = known[id], previous.wasBusy, !previous.completionEmitted {
                    completions.append(
                        TaskCompletionEvent(
                            id: UUID(),
                            taskID: id,
                            title: previous.title.isEmpty ? row.title : previous.title,
                            subtitle: "Finished",
                            kind: previous.kind,
                            tty: previous.tty ?? row.tty
                        )
                    )
                }
                continue
            }

            let isNew = known[id] == nil
            var tracked = known[id] ?? TrackedTask(
                pid: row.pid,
                kind: row.kind,
                provider: row.provider,
                command: row.command,
                title: row.title,
                tty: row.tty,
                conversationId: row.conversationId,
                ignoredSessionTitle: nil,
                titleGuardStartedAt: nil,
                workingDirectory: row.cwd.map { URL(fileURLWithPath: $0, isDirectory: true) },
                startedAt: now,
                wasBusy: false,
                state: row.kind == .agent ? .idle : .running,
                completionEmitted: false
            )

            tracked.kind = row.kind
            tracked.provider = row.provider ?? tracked.provider
            tracked.command = row.command
            tracked.pid = row.pid
            tracked.tty = row.tty ?? tracked.tty
            if row.kind == .agent {
                let newConv = row.conversationId
                var needsTitleGuard = isNew
                if let newConv, !newConv.isEmpty, newConv != tracked.conversationId {
                    // New / resumed chat (same or new PID) — don't keep the prior title.
                    tracked.conversationId = newConv
                    needsTitleGuard = true
                } else if tracked.conversationId == nil {
                    tracked.conversationId = newConv
                    if isNew { needsTitleGuard = true }
                }
                if needsTitleGuard {
                    bindAgentTitleGuard(
                        &tracked,
                        sessionTitle: row.sessionTitle,
                        grokMetaTitles: snapshot.grokMetaTitles
                    )
                } else if let sessionTitle = row.sessionTitle,
                          !sessionTitle.isEmpty,
                          !Self.isPlaceholderAgentTitle(sessionTitle),
                          tracked.title != sessionTitle {
                    tracked.title = sessionTitle
                    rememberAgentTitle(sessionTitle, conversationId: tracked.conversationId)
                } else if tracked.provider == .grok,
                          let conv = tracked.conversationId, !conv.isEmpty,
                          let meta = snapshot.grokMetaTitles[conv.lowercased()]
                            ?? snapshot.grokMetaTitles[conv],
                          !Self.isPlaceholderAgentTitle(meta) {
                    if tracked.title != meta {
                        tracked.title = meta
                        rememberAgentTitle(meta, conversationId: conv)
                        tracked.ignoredSessionTitle = nil
                        tracked.titleGuardStartedAt = nil
                    }
                } else if Self.isPlaceholderAgentTitle(tracked.title),
                          let conv = tracked.conversationId,
                          let remembered = titlesByConversationId[conv.lowercased()]
                            ?? titlesByConversationId[conv],
                          !Self.isPlaceholderAgentTitle(remembered) {
                    tracked.title = remembered
                }
            } else {
                tracked.title = row.title
            }
            if let cwd = row.cwd {
                tracked.workingDirectory = URL(fileURLWithPath: cwd, isDirectory: true)
            }

            if isBusy {
                let nextState = parsedState ?? .running
                if !tracked.state.isActiveInNotch {
                    tracked.startedAt = now
                }
                tracked.wasBusy = true
                tracked.state = nextState
                tracked.completionEmitted = false
                nextKnown[id] = tracked
            } else {
                // Agent idle: keep internally for DONE, hide from tabs via publish filter.
                let becomingIdle = tracked.state != .idle
                tracked.state = .idle
                if tracked.wasBusy, becomingIdle, !tracked.completionEmitted {
                    tracked.completionEmitted = true
                    completions.append(
                        TaskCompletionEvent(
                            id: UUID(),
                            taskID: id,
                            title: tracked.title,
                            subtitle: "Agent finished output",
                            kind: .agent,
                            tty: tracked.tty
                        )
                    )
                }
                nextKnown[id] = tracked
            }
        }

        for (id, previous) in known where nextKnown[id] == nil {
            // Still present as idle git/npm file handled above; true drop = process gone / pruned.
            if previous.wasBusy,
               !previous.completionEmitted,
               previous.kind == .agent || previous.state.isActiveInNotch
            {
                let already = completions.contains { $0.taskID == id }
                if !already {
                    completions.append(
                        TaskCompletionEvent(
                            id: UUID(),
                            taskID: id,
                            title: previous.title,
                            subtitle: previous.kind == .agent ? "Agent session ended" : "Finished",
                            kind: previous.kind,
                            tty: previous.tty
                        )
                    )
                }
            }
        }

        known = nextKnown
        let attachedSessionWatchers = syncSessionTitleWatchers()
        // Prefer titles already fetched off-main during collect; avoid a sync disk hit here.
        applyGrokMetaTitles(snapshot.grokMetaTitles)
        if attachedSessionWatchers {
            scheduleGrokMetaTitlesFromDisk()
        }
        publishTasks()

        if let event = completions.first {
            present(event)
        }
    }

    private func publishTasks() {
        let next = known.values
            .filter { $0.state.isActiveInNotch }
            .map { tracked -> TerminalTask in
                let elapsed = Self.formatElapsed(since: tracked.startedAt)
                let subtitle: String
                switch tracked.state {
                case .awaitingQuestion:
                    subtitle = "有提问 · \(elapsed)"
                case .awaitingPermission:
                    subtitle = "等待确认 · \(elapsed)"
                default:
                    subtitle = "Running · \(elapsed)"
                }
                return TerminalTask(
                    id: "\(tracked.kind.rawValue)-\(tracked.pid)",
                    pid: tracked.pid,
                    kind: tracked.kind,
                    title: tracked.title,
                    subtitle: subtitle,
                    command: tracked.command,
                    tty: tracked.tty,
                    workingDirectory: tracked.workingDirectory,
                    state: tracked.state,
                    elapsed: elapsed,
                    startedAt: tracked.startedAt,
                    provider: tracked.provider
                )
            }
            .sorted { lhs, rhs in
                if lhs.state.attentionRank != rhs.state.attentionRank {
                    return lhs.state.attentionRank < rhs.state.attentionRank
                }
                // Prefer the frontmost terminal's task so switching tabs updates the title.
                if let front = frontmostTTY, !front.isEmpty {
                    let lFront = lhs.tty.map(TerminalController.normalizedTTY) == front
                    let rFront = rhs.tty.map(TerminalController.normalizedTTY) == front
                    if lFront != rFront { return !lFront && rFront }
                }
                if lhs.startedAt != rhs.startedAt {
                    return lhs.startedAt < rhs.startedAt
                }
                return lhs.pid < rhs.pid
            }

        if next != tasks {
            tasks = next
        }
    }

    nonisolated private static func formatElapsed(since start: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(start)))
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    private func present(_ event: TaskCompletionEvent) {
        completionClearWork?.cancel()
        lastCompletion = event
        let work = DispatchWorkItem { [weak self] in
            if self?.lastCompletion?.id == event.id {
                self?.lastCompletion = nil
            }
        }
        completionClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: work)
    }
}

enum ShellCommand {
    static func run(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval = 2.0
    ) -> String {
        String(data: runData(executable, arguments, timeout: timeout), encoding: .utf8) ?? ""
    }

    static func runData(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval = 2.0
    ) -> Data {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return Data() }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let stdout = output.fileHandleForReading
        let box = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { group.leave() }
            var chunks = Data()
            do {
                while true {
                    guard let chunk = try stdout.read(upToCount: 64 * 1024) else { break }
                    if chunk.isEmpty { break }
                    chunks.append(chunk)
                }
            } catch {}
            box.append(chunks)
        }

        do {
            try process.run()
        } catch {
            try? stdout.close()
            _ = group.wait(timeout: .now() + 0.2)
            return box.data
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.015)
        }

        if process.isRunning {
            process.terminate()
            let grace = Date().addingTimeInterval(0.2)
            while process.isRunning, Date() < grace {
                Thread.sleep(forTimeInterval: 0.015)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                let hard = Date().addingTimeInterval(0.2)
                while process.isRunning, Date() < hard {
                    Thread.sleep(forTimeInterval: 0.015)
                }
            }
        }

        if group.wait(timeout: .now() + 0.25) == .timedOut {
            try? stdout.close()
            _ = group.wait(timeout: .now() + 0.25)
        }
        return box.data
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()

        func append(_ data: Data) {
            lock.lock()
            defer { lock.unlock() }
            storage.append(data)
        }

        var data: Data {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }
}
