import Foundation

/// Refreshes rate-limit snapshots on demand and pushes results into AppState.
///
/// Codex paints an on-disk snapshot before its live request. Claude Desktop's
/// history is read directly for its account; machines without Desktop history
/// retain the Claude Code cache/probe path. CommandCode uses its live endpoint.
///
/// Codex is network-first: `CodexUsageAPI` reads the zero-quota usage endpoint
/// with the CLI's own OAuth token (a plain-file read — no prompts), falling
/// back to the session-JSONL scan when offline or logged out.
///
/// Desktop and Claude Code can be logged into different subscriptions. Their
/// snapshots must never replace one another by provider name alone.
///
/// Nothing is uploaded to the Vibe Usage backend. There is no background
/// timer — refreshes are driven by popover-open (debounced) and user-initiated
/// actions.
@MainActor
final class RateLimitCoordinator {
    private weak var appState: AppState?
    private var lastCodexFetchAt: Date?
    private var lastClaudeFetchAt: Date?
    private var lastCommandCodeFetchAt: Date?
    private var isPanelVisible = false
    private var codexRefreshTask: Task<Void, Never>?
    private var codexRefreshID: UUID?
    private var claudeRefreshTask: Task<Void, Never>?
    private var claudeRefreshID: UUID?
    private var primaryClaudeAccountID: String?
    private var codeAlongsideDesktopAccountID: String?
    private var commandCodeRefreshTask: Task<Void, Never>?
    private var commandCodeRefreshID: UUID?
    private let fetchCodexLive: @MainActor () async throws -> ProviderRateLimit
    private let loadCodexCache: @MainActor () async -> ProviderRateLimit?
    private let readCodexFallback: @MainActor () async -> ProviderRateLimit
    private let fetchClaudeLive: @MainActor () async throws -> ProviderRateLimit
    private let desktopHistoryAvailable: @MainActor () -> Bool
    private let loadClaudeDesktop: @MainActor () async -> ProviderRateLimit?
    private let fetchExtraClaudeLive: @MainActor (URL) async throws -> ProviderRateLimit
    private let extraClaudeConfigDirectory: @MainActor () -> String
    private let primaryClaudeAccount: @MainActor () -> ClaudeUsageCache.AccountInfo?
    private let loadClaudeCache: @MainActor () async -> ProviderRateLimit?
    private let fetchCommandCodeLive: @MainActor () async throws -> ProviderRateLimit

    init(
        appState: AppState,
        fetchCodexLive: @escaping @MainActor () async throws -> ProviderRateLimit = {
            try await CodexUsageAPI.fetch()
        },
        loadCodexCache: @escaping @MainActor () async -> ProviderRateLimit? = {
            await RateLimitCoordinator.loadCachedCodexSnapshot()
        },
        readCodexFallback: @escaping @MainActor () async -> ProviderRateLimit = {
            await RateLimitCoordinator.readCodexSessionFiles()
        },
        fetchClaudeLive: @escaping @MainActor () async throws -> ProviderRateLimit = {
            var snapshot = try await ClaudeUsageProbe.fetch()
            if let account = ClaudeUsageCache.accountInfo(from: ClaudeUsageCache.configFileURL) {
                snapshot.accountID = account.id
                snapshot.accountLabel = account.label
            }
            return snapshot
        },
        desktopHistoryAvailable: @escaping @MainActor () -> Bool = { false },
        loadClaudeDesktop: @escaping @MainActor () async -> ProviderRateLimit? = {
            ClaudeUsageCache.desktopHistorySnapshot()
        },
        fetchExtraClaudeLive: @escaping @MainActor (URL) async throws -> ProviderRateLimit = {
            try await ClaudeUsageProbe.fetch(configDirectory: $0)
        },
        extraClaudeConfigDirectory: @escaping @MainActor () -> String = { "" },
        primaryClaudeAccount: @escaping @MainActor () -> ClaudeUsageCache.AccountInfo? = {
            ClaudeUsageCache.accountInfo(from: ClaudeUsageCache.configFileURL)
        },
        loadClaudeCache: @escaping @MainActor () async -> ProviderRateLimit? = {
            await RateLimitCoordinator.loadClaudeDiskSnapshot()
        },
        fetchCommandCodeLive: @escaping @MainActor () async throws -> ProviderRateLimit = {
            try await CommandCodeUsageProbe.fetch()
        }
    ) {
        self.appState = appState
        self.fetchCodexLive = fetchCodexLive
        self.loadCodexCache = loadCodexCache
        self.readCodexFallback = readCodexFallback
        self.fetchClaudeLive = fetchClaudeLive
        self.desktopHistoryAvailable = desktopHistoryAvailable
        self.loadClaudeDesktop = loadClaudeDesktop
        self.fetchExtraClaudeLive = fetchExtraClaudeLive
        self.extraClaudeConfigDirectory = extraClaudeConfigDirectory
        self.primaryClaudeAccount = primaryClaudeAccount
        self.loadClaudeCache = loadClaudeCache
        self.fetchCommandCodeLive = fetchCommandCodeLive
    }

    /// Refresh Codex unconditionally: live endpoint first, JSONL fallback.
    /// Used by the manual "更新数据" path; popover-open should prefer the
    /// debounced `refreshCodexIfNeeded` to avoid repeat work on rapid open/close.
    func refreshCodex() async {
        guard let appState, appState.codexRateLimitEnabled else { return }
        if let task = codexRefreshTask {
            await task.value
            return
        }

        let refreshID = UUID()
        appState.isCodexRateLimitRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performCodexRefresh()
        }
        codexRefreshID = refreshID
        codexRefreshTask = task
        await task.value

        // A cancelled task may finish after a new refresh has already started.
        // Only the task that still owns the slot may clear it or the spinner.
        if codexRefreshID == refreshID {
            codexRefreshTask = nil
            codexRefreshID = nil
            appState.isCodexRateLimitRefreshing = false
        }
    }

    private func performCodexRefresh() async {
        guard let appState, appState.codexRateLimitEnabled else { return }

        // Instant paint: if nothing usable is on screen yet, surface the last
        // *live* snapshot (single small file, negligible read) so the card
        // doesn't sit empty for the ~1s the network round-trip takes. That
        // cache beats the session JSONL as a paint source on both axes: it is
        // at most as old as the previous successful refresh (the JSONL only
        // updates while Codex is running) and it never walks the sessions
        // tree (which can be hundreds of MB). Expired windows are filtered on
        // load; the live result replaces the paint right after.
        if currentSnapshot(.codex)?.status != .ok,
           let cached = await loadCodexCache(),
           !Task.isCancelled,
           appState.codexRateLimitEnabled,
           currentSnapshot(.codex)?.status != .ok {
            upsert(cached)
        }

        do {
            let live = try await fetchCodexLive()
            guard !Task.isCancelled, appState.codexRateLimitEnabled else { return }
            upsert(live)
        } catch is CancellationError {
            return
        } catch {
            // Offline / endpoint drift → degrade to exactly the pre-network
            // behavior: whatever the session JSONL has. If the JSONL has
            // nothing but a previous live snapshot is still on screen, keep
            // it — its 「数据截至」 note communicates the age honestly, which
            // beats collapsing the card over a transient network blip. On a
            // cold read, distinguish "Codex is not installed/logged in" from
            // an actual request failure: the latter must stay visible with a
            // retry affordance instead of silently collapsing to `.noData`.
            let failure = Self.classify(error)
            if failure == .unauthorized {
                debugLog("[rate-limit] codex live fetch unauthorized — user logged out of Codex CLI")
            } else {
                debugLog("[rate-limit] codex live fetch failed (\(error)) — falling back to session JSONL")
            }
            let fallback = await readCodexFallback()
            guard !Task.isCancelled, appState.codexRateLimitEnabled else { return }
            if fallback.status == .ok {
                upsertIfNewer(fallback)
            } else if currentSnapshot(.codex)?.status != .ok {
                let status: ProviderRateLimit.Status
                switch failure {
                case .absent, .notApplicable:
                    status = .noData
                case .unauthorized:
                    status = .unauthorized
                case .transient:
                    status = .retryableError
                }
                upsert(ProviderRateLimit(provider: .codex, status: status, fetchedAt: Date()))
            }
        }
        guard !Task.isCancelled else { return }
        lastCodexFetchAt = Date()
    }

    /// Refresh Codex only if we haven't refreshed within `maxAge` seconds.
    /// Mirrors `fetchUsageDataIfNeeded` so popover-open doesn't re-hit the
    /// endpoint when the user toggles the popover repeatedly.
    func refreshCodexIfNeeded(maxAge: TimeInterval = 60) async {
        if let last = lastCodexFetchAt, Date().timeIntervalSince(last) < maxAge {
            return
        }
        await refreshCodex()
    }

    /// Refresh Claude: paint the on-disk cache, then run the probe.
    /// Only runs while Claude monitoring is enabled.
    func refreshClaude() async {
        guard let appState, appState.claudeRateLimitEnabled else { return }
        if let task = claudeRefreshTask {
            await task.value
            return
        }

        let refreshID = UUID()
        appState.isClaudeRateLimitRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performClaudeRefresh()
        }
        claudeRefreshID = refreshID
        claudeRefreshTask = task
        await task.value

        if claudeRefreshID == refreshID {
            claudeRefreshTask = nil
            claudeRefreshID = nil
            appState.isClaudeRateLimitRefreshing = false
        }
    }

    private func performClaudeRefresh() async {
        guard let appState, appState.claudeRateLimitEnabled else { return }
        debugLog("[rate-limit] refreshClaude() entered")
        if desktopHistoryAvailable() {
            await refreshPrimaryClaudeDesktop()
            guard !Task.isCancelled else { return }
            await refreshCodeAlongsideDesktop()
            lastClaudeFetchAt = Date()
            return
        }
        let primaryAccount = primaryClaudeAccount()
        if let oldID = primaryClaudeAccountID, oldID != primaryAccount?.id {
            appState.rateLimits.removeAll {
                $0.provider == .claudeCode && $0.accountID == oldID
            }
        }
        primaryClaudeAccountID = primaryAccount?.id

        // Re-read the on-disk snapshot on every refresh. Claude Desktop can
        // keep sampling while the live Code probe is logged out, so a previous
        // `.ok` card must not suppress newer Desktop data indefinitely.
        if let cached = await loadClaudeCache(),
           !Task.isCancelled,
           appState.claudeRateLimitEnabled {
            upsertIfNewer(cached)
        }

        do {
            let live = try await fetchClaudeLive()
            guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
            upsert(live)
        } catch is CancellationError {
            return
        } catch {
            let failure = Self.classify(error)
            guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
            if failure == .notApplicable {
                // API key / Bedrock / Vertex session: this account has no plan
                // quota at all, so there is nothing to show and nothing to retry.
                // If a fresh Desktop/cache snapshot is already on screen,
                // however, this process may simply be using a different auth
                // context. Never erase a known-good card with a weaker
                // `.noData` answer from the later live leg.
                debugLog("[rate-limit] claude plan limits not applicable for this account")
                if primaryClaudeSnapshot()?.status != .ok {
                    upsert(ProviderRateLimit(
                        provider: .claudeCode,
                        accountID: primaryAccount?.id,
                        accountLabel: primaryAccount?.label,
                        status: .noData,
                        fetchedAt: Date()
                    ))
                }
            } else {
                // No binary, offline, or the binary's own usage fetch failed.
                // Keep whatever cache painted; with no cache, absence stays
                // quiet while a concrete failure remains retryable.
                debugLog("[rate-limit] claude probe failed (\(error)) — keeping cached snapshot")
                if primaryClaudeSnapshot()?.status != .ok {
                    let status: ProviderRateLimit.Status = failure == .absent
                        ? .noData
                        : .retryableError
                    upsert(ProviderRateLimit(
                        provider: .claudeCode,
                        accountID: primaryAccount?.id,
                        accountLabel: primaryAccount?.label,
                        status: status,
                        fetchedAt: Date()
                    ))
                }
            }
        }
        guard !Task.isCancelled else { return }
        await refreshExtraClaudeAccount()
        lastClaudeFetchAt = Date()
    }

    private func refreshPrimaryClaudeDesktop() async {
        guard let appState, appState.claudeRateLimitEnabled else { return }
        let snapshot = await loadClaudeDesktop()
        guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
        if let oldID = primaryClaudeAccountID, oldID != snapshot?.accountID {
            appState.rateLimits.removeAll {
                $0.provider == .claudeCode && $0.accountID == oldID
            }
        }
        primaryClaudeAccountID = snapshot?.accountID ?? "desktop:unknown"
        if let snapshot {
            upsertIfNewer(snapshot)
        } else {
            appState.rateLimits.removeAll {
                $0.provider == .claudeCode && $0.accountID == primaryClaudeAccountID
            }
            upsert(ProviderRateLimit(
                provider: .claudeCode,
                accountID: primaryClaudeAccountID,
                accountLabel: "Claude Desktop",
                status: .noData,
                fetchedAt: Date()
            ))
        }
    }

    /// The Desktop card has its own source and identity. Claude Code may be
    /// logged out today and use a different subscription tomorrow; it gets a
    /// separate card and never borrows Desktop's cache.
    private func refreshCodeAlongsideDesktop() async {
        guard let appState, appState.claudeRateLimitEnabled else { return }
        let account = primaryClaudeAccount()
        let accountID = account?.id ?? "code:pending"
        if let oldID = codeAlongsideDesktopAccountID, oldID != accountID {
            appState.rateLimits.removeAll {
                $0.provider == .claudeCode && $0.accountID == oldID
            }
        }
        codeAlongsideDesktopAccountID = accountID
        if !appState.rateLimits.contains(where: {
            $0.provider == .claudeCode && $0.accountID == accountID
        }) {
            upsert(ProviderRateLimit(
                provider: .claudeCode,
                accountID: accountID,
                accountLabel: "Claude Code",
                status: .noData
            ))
        }

        do {
            var live = try await fetchClaudeLive()
            guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
            let liveID = live.accountID ?? accountID
            if liveID != accountID {
                appState.rateLimits.removeAll {
                    $0.provider == .claudeCode && $0.accountID == accountID
                }
            }
            codeAlongsideDesktopAccountID = liveID
            live.accountID = liveID
            live.accountLabel = "Claude Code"
            upsert(live)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
            let failure = Self.classify(error)
            if failure == .notApplicable || failure == .absent
                || appState.rateLimits.first(where: {
                    $0.provider == .claudeCode && $0.accountID == accountID
                })?.status != .ok {
                upsert(ProviderRateLimit(
                    provider: .claudeCode,
                    accountID: accountID,
                    accountLabel: "Claude Code",
                    status: failure == .notApplicable || failure == .absent
                        ? .noData : .retryableError,
                    fetchedAt: Date()
                ))
            }
        }
    }

    /// An additional Claude Code profile owns its own credentials and cache.
    /// The account UUID identifies the card; the path itself is never shown as
    /// identity and no quota from one profile may overwrite the other.
    private func refreshExtraClaudeAccount() async {
        guard let appState, appState.claudeRateLimitEnabled else { return }
        let configuredPath = extraClaudeConfigDirectory()
        guard !configuredPath.isEmpty else { return }
        let directory = URL(fileURLWithPath: (configuredPath as NSString).expandingTildeInPath)
            .standardizedFileURL
        let configURL = directory.appendingPathComponent(".claude.json")
        guard configURL != ClaudeUsageCache.configFileURL.standardizedFileURL,
              let account = ClaudeUsageCache.accountInfo(from: configURL),
              account.id != primaryClaudeAccount()?.id
        else { return }

        let sharesOrganization = account.organizationID != nil
            && account.organizationID == primaryClaudeAccount()?.organizationID
        if let cached = ClaudeUsageCache.bestSnapshot(
            configURL: configURL,
            allowDesktop: !sharesOrganization
        ),
           !Task.isCancelled,
           appState.claudeRateLimitEnabled {
            upsertIfNewer(cached)
        }
        do {
            var live = try await fetchExtraClaudeLive(directory)
            guard !Task.isCancelled, appState.claudeRateLimitEnabled,
                  ClaudeUsageCache.accountInfo(from: configURL)?.id == account.id else { return }
            live.accountID = account.id
            live.accountLabel = account.label
            upsert(live)
        } catch {
            debugLog("[rate-limit] extra Claude profile probe failed (\(error)) — keeping cached snapshot")
            if !Task.isCancelled,
               appState.claudeRateLimitEnabled,
               appState.rateLimits.first(where: { $0.id == "Claude Code:\(account.id)" })?.status != .ok {
                let status: ProviderRateLimit.Status = Self.classify(error) == .notApplicable
                    ? .noData : .retryableError
                upsert(ProviderRateLimit(
                    provider: .claudeCode,
                    accountID: account.id,
                    accountLabel: account.label,
                    status: status,
                    fetchedAt: Date()
                ))
            }
        }
    }

    /// Refresh Claude only if the last read was over `maxAge` seconds ago.
    /// Mirrors `refreshCodexIfNeeded` for the debounced popover-open path.
    func refreshClaudeIfNeeded(maxAge: TimeInterval = 60) async {
        if let last = lastClaudeFetchAt, Date().timeIntervalSince(last) < maxAge {
            return
        }
        await refreshClaude()
    }

    /// Refresh CommandCode unconditionally. There is no local quota cache to
    /// paint first, so a cold card remains in its seeded loading state until
    /// this live request settles.
    func refreshCommandCode() async {
        guard let appState, appState.commandCodeRateLimitEnabled else { return }
        if let task = commandCodeRefreshTask {
            await task.value
            return
        }

        let refreshID = UUID()
        appState.isCommandCodeRateLimitRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performCommandCodeRefresh()
        }
        commandCodeRefreshID = refreshID
        commandCodeRefreshTask = task
        await task.value

        if commandCodeRefreshID == refreshID {
            commandCodeRefreshTask = nil
            commandCodeRefreshID = nil
            appState.isCommandCodeRateLimitRefreshing = false
        }
    }

    private func performCommandCodeRefresh() async {
        guard let appState, appState.commandCodeRateLimitEnabled else { return }

        do {
            let live = try await fetchCommandCodeLive()
            guard !Task.isCancelled, appState.commandCodeRateLimitEnabled else { return }
            upsert(live)
        } catch is CancellationError {
            return
        } catch {
            let failure = Self.classify(error)
            guard !Task.isCancelled, appState.commandCodeRateLimitEnabled else { return }

            // An already displayed live snapshot is more useful than replacing
            // it with a transient error after the user manually refreshes.
            // On a cold read, absent credentials/login stay quiet while network
            // and schema failures expose a retry action.
            if currentSnapshot(.commandCode)?.status != .ok {
                let status: ProviderRateLimit.Status
                switch failure {
                case .absent, .notApplicable, .unauthorized:
                    status = .noData
                case .transient:
                    status = .retryableError
                }
                upsert(ProviderRateLimit(
                    provider: .commandCode,
                    status: status,
                    fetchedAt: Date()
                ))
            }
        }
        guard !Task.isCancelled else { return }
        lastCommandCodeFetchAt = Date()
    }

    /// Refresh CommandCode only if the last read was over `maxAge` seconds ago.
    /// This is used when the popover opens repeatedly.
    func refreshCommandCodeIfNeeded(maxAge: TimeInterval = 60) async {
        if let last = lastCommandCodeFetchAt, Date().timeIntervalSince(last) < maxAge {
            return
        }
        await refreshCommandCode()
    }

    /// Refresh everything currently visible, in parallel — the Codex leg now
    /// includes a network round-trip, so serializing would double the wait.
    func refreshAll() async {
        async let codex: Void = refreshCodex()
        async let claude: Void = refreshClaude()
        async let commandCode: Void = refreshCommandCode()
        _ = await (codex, claude, commandCode)
    }

    /// Ensure every enabled provider has a placeholder entry so the card row
    /// renders its loading state on a cold open instead of appearing empty.
    func seedPlaceholders() {
        for provider in [ProviderRateLimit.Provider.codex, .claudeCode, .commandCode] {
            let enabled: Bool
            switch provider {
            case .codex:
                enabled = appState?.codexRateLimitEnabled == true
            case .claudeCode:
                enabled = appState?.claudeRateLimitEnabled == true
            case .commandCode:
                enabled = appState?.commandCodeRateLimitEnabled == true
            }
            guard enabled,
                  appState?.rateLimits.contains(where: { $0.provider == provider }) != true
            else { continue }
            upsert(ProviderRateLimit(provider: provider, status: .noData, fetchedAt: nil))
        }
    }

    // MARK: - Panel lifecycle

    /// Off-screen refreshes have no one to display them, and all live legs cost
    /// a real round trip (Codex/CommandCode over HTTP, Claude over a
    /// subprocess), so closing the panel cancels whatever is in flight.
    ///
    /// There is no live file watcher any more: the statusline capture that used
    /// to justify one is gone, and providers refresh on open instead.
    func panelVisibilityChanged(visible: Bool) {
        isPanelVisible = visible
        if !visible {
            cancelCodexRefresh()
            cancelClaudeRefresh()
            cancelCommandCodeRefresh()
        }
    }

    /// Stop an in-flight Claude probe the moment monitoring is switched off, so
    /// a subprocess started for a now-hidden card doesn't outlive it.
    func claudeMonitoringDidChange() {
        if appState?.claudeRateLimitEnabled != true {
            cancelClaudeRefresh()
        }
    }

    /// Stop an in-flight CommandCode request when its card is hidden.
    func commandCodeMonitoringDidChange() {
        if appState?.commandCodeRateLimitEnabled != true {
            cancelCommandCodeRefresh()
        }
    }

    // MARK: - Helpers

    /// Stop network work when the UI that requested it disappears. The
    /// generation id prevents a late completion from clearing a newer task.
    func cancelCodexRefresh() {
        codexRefreshTask?.cancel()
        codexRefreshTask = nil
        codexRefreshID = nil
        appState?.isCodexRateLimitRefreshing = false
    }

    func cancelClaudeRefresh() {
        claudeRefreshTask?.cancel()
        claudeRefreshTask = nil
        claudeRefreshID = nil
        appState?.isClaudeRateLimitRefreshing = false
    }

    func cancelCommandCodeRefresh() {
        commandCodeRefreshTask?.cancel()
        commandCodeRefreshTask = nil
        commandCodeRefreshID = nil
        appState?.isCommandCodeRateLimitRefreshing = false
    }

    private nonisolated static func readCodexSessionFiles() async -> ProviderRateLimit {
        let task = Task.detached(priority: .userInitiated) {
            CodexRateLimitReader.read()
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func loadCachedCodexSnapshot() async -> ProviderRateLimit? {
        let task = Task.detached(priority: .userInitiated) {
            CodexUsageAPI.cachedSnapshot()
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func loadClaudeDiskSnapshot() async -> ProviderRateLimit? {
        let task = Task.detached(priority: .userInitiated) {
            let primary = ClaudeUsageCache.accountInfo(from: ClaudeUsageCache.configFileURL)
            let extraPath = UserDefaults.standard.string(forKey: "extraClaudeConfigDirectory") ?? ""
            let extraConfig = URL(fileURLWithPath: (extraPath as NSString).expandingTildeInPath)
                .appendingPathComponent(".claude.json")
            let extra = extraPath.isEmpty ? nil : ClaudeUsageCache.accountInfo(from: extraConfig)
            let sharesOrganization = primary?.organizationID != nil
                && primary?.organizationID == extra?.organizationID
                && primary?.id != extra?.id
            return ClaudeUsageCache.bestSnapshot(allowDesktop: !sharesOrganization)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func currentSnapshot(_ provider: ProviderRateLimit.Provider) -> ProviderRateLimit? {
        appState?.rateLimits.first { $0.provider == provider }
    }

    private func primaryClaudeSnapshot() -> ProviderRateLimit? {
        appState?.rateLimits.first {
            $0.provider == .claudeCode && $0.accountID == primaryClaudeAccountID
        } ?? appState?.rateLimits.first {
            $0.provider == .claudeCode && $0.accountID == nil
        }
    }

    /// Provider adapters expose a shared semantic contract. Unknown injected
    /// errors are conservative/transient so tests and future adapters never
    /// make a concrete read failure disappear as mere absence.
    private nonisolated static func classify(_ error: Error) -> RateLimitFetchFailure {
        (error as? any RateLimitFetchError)?.rateLimitFailure ?? .transient
    }

    /// Fallback data may replace the current card only when it was produced
    /// later. This prevents a network failure from making utilization visibly
    /// jump backwards from a recent live cache to an older session event.
    @discardableResult
    private func upsertIfNewer(_ candidate: ProviderRateLimit) -> Bool {
        guard Self.isNewerSnapshot(
            candidate,
            than: appState?.rateLimits.first(where: { $0.id == candidate.id })
        ) else {
            return false
        }
        upsert(candidate)
        return true
    }

    nonisolated static func isNewerSnapshot(
        _ candidate: ProviderRateLimit,
        than current: ProviderRateLimit?
    ) -> Bool {
        guard candidate.status == .ok else { return false }
        guard let current, current.status == .ok else { return true }

        let candidateDate = candidate.dataAsOf ?? candidate.fetchedAt
        let currentDate = current.dataAsOf ?? current.fetchedAt
        switch (candidateDate, currentDate) {
        case let (candidateDate?, currentDate?): return candidateDate > currentDate
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return false
        }
    }

    private func upsert(_ snapshot: ProviderRateLimit) {
        guard let appState else { return }
        var current = appState.rateLimits
        if snapshot.provider == .claudeCode, snapshot.accountID != nil {
            current.removeAll { $0.provider == .claudeCode && $0.accountID == nil }
        }
        if let i = current.firstIndex(where: { $0.id == snapshot.id }) {
            current[i] = snapshot
        } else {
            current.append(snapshot)
        }
        appState.rateLimits = current
    }
}
