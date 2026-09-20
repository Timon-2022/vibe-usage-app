import Foundation
import Testing
@testable import VibeUsage

struct RateLimitCoordinatorTests {
    private func snapshot(
        utilization: Double,
        dataAsOf: Date?,
        fetchedAt: Date? = nil,
        status: ProviderRateLimit.Status = .ok
    ) -> ProviderRateLimit {
        ProviderRateLimit(
            provider: .codex,
            sevenDay: RateLimitWindow(utilization: utilization),
            status: status,
            fetchedAt: fetchedAt,
            dataAsOf: dataAsOf
        )
    }

    @Test
    func newerFallbackMayReplaceCurrentSnapshot() {
        let current = snapshot(
            utilization: 40,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )
        let fallback = snapshot(
            utilization: 50,
            dataAsOf: Date(timeIntervalSince1970: 200)
        )

        #expect(RateLimitCoordinator.isNewerSnapshot(fallback, than: current))
    }

    @Test
    func olderFallbackCannotMakeDisplayedDataGoBackwards() {
        let current = snapshot(
            utilization: 50,
            dataAsOf: Date(timeIntervalSince1970: 200)
        )
        let fallback = snapshot(
            utilization: 40,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )

        #expect(!RateLimitCoordinator.isNewerSnapshot(fallback, than: current))
    }

    @Test
    func fetchedAtIsUsedOnlyWhenDataAsOfIsUnavailable() {
        let current = snapshot(
            utilization: 40,
            dataAsOf: nil,
            fetchedAt: Date(timeIntervalSince1970: 100)
        )
        let fallback = snapshot(
            utilization: 50,
            dataAsOf: nil,
            fetchedAt: Date(timeIntervalSince1970: 200)
        )

        #expect(RateLimitCoordinator.isNewerSnapshot(fallback, than: current))
    }

    @Test
    func nonOkFallbackNeverReplacesCurrentData() {
        let fallback = snapshot(
            utilization: 0,
            dataAsOf: Date(timeIntervalSince1970: 200),
            status: .noData
        )

        #expect(!RateLimitCoordinator.isNewerSnapshot(fallback, than: nil))
    }

    @Test @MainActor
    func concurrentCodexRefreshesShareOneLiveRequest() async {
        let appState = AppState()
        var fetchCount = 0
        let producedAt = Date(timeIntervalSince1970: 200)
        let live = snapshot(utilization: 50, dataAsOf: producedAt)
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                fetchCount += 1
                try await Task.sleep(for: .milliseconds(50))
                return live
            },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(provider: .codex, status: .noData)
            }
        )

        let first = Task { @MainActor in await coordinator.refreshCodex() }
        let second = Task { @MainActor in await coordinator.refreshCodex() }
        await first.value
        await second.value

        #expect(fetchCount == 1)
        #expect(appState.rateLimits.first(where: { $0.provider == .codex }) == live)
        #expect(!appState.isCodexRateLimitRefreshing)
    }

    @Test @MainActor
    func closingPanelCancelsCodexRefreshWithoutPublishingLateData() async {
        let appState = AppState()
        var requestStarted = false
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                requestStarted = true
                try await Task.sleep(for: .seconds(30))
                return self.snapshot(
                    utilization: 99,
                    dataAsOf: Date(timeIntervalSince1970: 300)
                )
            },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(provider: .codex, status: .noData)
            }
        )

        let refresh = Task { @MainActor in await coordinator.refreshCodex() }
        while !requestStarted { await Task.yield() }
        #expect(appState.isCodexRateLimitRefreshing)

        coordinator.panelVisibilityChanged(visible: false)
        await refresh.value

        #expect(!appState.isCodexRateLimitRefreshing)
        #expect(appState.rateLimits.first(where: { $0.provider == .codex }) == nil)
    }

    /// A genuine endpoint failure with no usable fallback must remain visible;
    /// treating it as `.noData` hides the card and makes retry unreachable.
    @Test @MainActor
    func codexTransportFailureWithoutFallbackSurfacesRetryableError() async {
        let appState = AppState()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                throw CodexUsageAPI.FetchError.transport(URLError(.notConnectedToInternet))
            },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(provider: .codex, status: .noData)
            }
        )

        await coordinator.refreshCodex()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .codex })?.status
                == .retryableError
        )
    }

    /// A machine with no Codex OAuth login and no sessions is an absent feature,
    /// not a noisy network error; preserve the compact `.noData` treatment.
    @Test @MainActor
    func missingCodexLoginWithoutFallbackStaysQuiet() async {
        let appState = AppState()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: { throw CodexUsageAPI.FetchError.notLoggedIn },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(provider: .codex, status: .noData)
            }
        )

        await coordinator.refreshCodex()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .codex })?.status == .noData
        )
    }

    private func claudeSnapshot(
        utilization: Double,
        dataAsOf: Date?
    ) -> ProviderRateLimit {
        ProviderRateLimit(
            provider: .claudeCode,
            fiveHour: RateLimitWindow(utilization: utilization),
            status: .ok,
            fetchedAt: dataAsOf,
            dataAsOf: dataAsOf
        )
    }

    /// The cold-open contract: the on-disk cache paints first so the card is
    /// never blank during the probe's ~2.5s round trip, then the live reading
    /// replaces it.
    @Test @MainActor
    func claudeCachePaintsBeforeLiveProbeReplacesIt() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        var paintedWhileProbing: ProviderRateLimit?

        let cached = claudeSnapshot(
            utilization: 10,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )
        let live = claudeSnapshot(
            utilization: 42,
            dataAsOf: Date(timeIntervalSince1970: 200)
        )

        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: {
                paintedWhileProbing = appState.rateLimits.first { $0.provider == .claudeCode }
                return live
            },
            loadClaudeCache: { cached }
        )

        await coordinator.refreshClaude()

        #expect(paintedWhileProbing == cached)
        #expect(appState.rateLimits.first { $0.provider == .claudeCode } == live)
        #expect(!appState.isClaudeRateLimitRefreshing)
    }

    /// A failing probe must not blank a card the cache already filled — the
    /// 「数据截至」 footer states the age honestly instead.
    @Test @MainActor
    func claudeProbeFailureKeepsCachedSnapshot() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let cached = claudeSnapshot(
            utilization: 10,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )

        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.noBinary },
            loadClaudeCache: { cached }
        )

        await coordinator.refreshClaude()

        #expect(appState.rateLimits.first { $0.provider == .claudeCode } == cached)
    }

    @Test @MainActor
    func newerClaudeDesktopCacheReplacesPreviouslyDisplayedSnapshot() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let old = claudeSnapshot(
            utilization: 10,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )
        let newer = claudeSnapshot(
            utilization: 42,
            dataAsOf: Date(timeIntervalSince1970: 200)
        )
        appState.rateLimits = [old]
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.limitsNotApplicable },
            loadClaudeCache: { newer }
        )

        await coordinator.refreshClaude()

        #expect(appState.rateLimits.first { $0.provider == .claudeCode } == newer)
    }

    @Test @MainActor
    func separateClaudeProfilesKeepSeparateCardsAndLiveUpdates() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeProfileTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let config: [String: Any] = [
            "oauthAccount": [
                "accountUuid": "second-account",
                "organizationUuid": "second-organization",
                "emailAddress": "second@example.com",
            ],
            "cachedUsageUtilization": [
                "fetchedAtMs": now.timeIntervalSince1970 * 1000,
                "accountUuid": "second-account",
                "utilization": [
                    "five_hour": ["utilization": 25],
                    "seven_day": ["utilization": 30],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: config).write(
            to: directory.appendingPathComponent(".claude.json")
        )

        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        var primary = claudeSnapshot(utilization: 10, dataAsOf: now)
        primary.accountID = "first-account"
        primary.accountLabel = "first@example.com"
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.limitsNotApplicable },
            fetchExtraClaudeLive: { _ in
                self.claudeSnapshot(utilization: 42, dataAsOf: now.addingTimeInterval(1))
            },
            extraClaudeConfigDirectory: { directory.path },
            primaryClaudeAccount: {
                ClaudeUsageCache.AccountInfo(
                    id: "first-account",
                    label: "first@example.com",
                    organizationID: "first-organization"
                )
            },
            loadClaudeCache: { primary }
        )

        await coordinator.refreshClaude()

        let claudeCards = appState.rateLimits.filter { $0.provider == .claudeCode }
        #expect(claudeCards.count == 2)
        #expect(claudeCards.first { $0.accountID == "first-account" }?.fiveHour?.utilization == 10)
        #expect(claudeCards.first { $0.accountID == "second-account" }?.fiveHour?.utilization == 42)
        #expect(claudeCards.first { $0.accountID == "second-account" }?.accountLabel == "second@example.com")
    }

    @Test @MainActor
    func switchingPrimaryClaudeAccountRemovesItsPreviousCard() async {
        @MainActor final class Selection {
            var id = "first-account"
        }
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let selection = Selection()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.limitsNotApplicable },
            primaryClaudeAccount: {
                ClaudeUsageCache.AccountInfo(
                    id: selection.id,
                    label: selection.id,
                    organizationID: selection.id
                )
            },
            loadClaudeCache: {
                ProviderRateLimit(
                    provider: .claudeCode,
                    accountID: selection.id,
                    accountLabel: selection.id,
                    fiveHour: RateLimitWindow(utilization: 20),
                    status: .ok,
                    dataAsOf: Date()
                )
            }
        )

        await coordinator.refreshClaude()
        selection.id = "second-account"
        await coordinator.refreshClaude()

        let ids = appState.rateLimits.filter { $0.provider == .claudeCode }
            .compactMap(\.accountID)
        #expect(ids == ["second-account"])
    }

    @Test @MainActor
    func desktopQuotaRefreshIsIndependentOfClaudeCodeLogin() async {
        @MainActor final class DesktopSample {
            var fiveHour = 31.0
            var sevenDay = 77.0
            var sampledAt = Date(timeIntervalSince1970: 100)
            var codeProbeCalls = 0
        }
        let sample = DesktopSample()
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: {
                sample.codeProbeCalls += 1
                throw ClaudeUsageProbe.ProbeError.limitsNotApplicable
            },
            desktopHistoryAvailable: { true },
            loadClaudeDesktop: {
                ProviderRateLimit(
                    provider: .claudeCode,
                    accountID: "desktop:organization-1",
                    accountLabel: "Claude Desktop",
                    fiveHour: RateLimitWindow(utilization: sample.fiveHour),
                    sevenDay: RateLimitWindow(utilization: sample.sevenDay),
                    status: .ok,
                    dataAsOf: sample.sampledAt
                )
            }
        )

        await coordinator.refreshClaude()
        sample.fiveHour = 50
        sample.sevenDay = 79
        sample.sampledAt = Date(timeIntervalSince1970: 200)
        await coordinator.refreshClaude()

        let desktop = appState.rateLimits.first { $0.accountID == "desktop:organization-1" }
        let code = appState.rateLimits.first { $0.accountLabel == "Claude Code" }
        #expect(desktop?.fiveHour?.utilization == 50)
        #expect(desktop?.sevenDay?.utilization == 79)
        #expect(code?.status == .noData)
        #expect(sample.codeProbeCalls == 2)
        #expect(appState.rateLimits.filter { $0.provider == .claudeCode }.count == 2)
    }

    @Test @MainActor
    func desktopAndDifferentClaudeCodeSubscriptionStaySeparate() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: {
                ProviderRateLimit(
                    provider: .claudeCode,
                    accountID: "code-account-2",
                    fiveHour: RateLimitWindow(utilization: 12),
                    sevenDay: RateLimitWindow(utilization: 34),
                    status: .ok,
                    dataAsOf: Date()
                )
            },
            desktopHistoryAvailable: { true },
            loadClaudeDesktop: {
                ProviderRateLimit(
                    provider: .claudeCode,
                    accountID: "desktop:organization-1",
                    accountLabel: "Claude Desktop",
                    fiveHour: RateLimitWindow(utilization: 50),
                    sevenDay: RateLimitWindow(utilization: 79),
                    status: .ok,
                    dataAsOf: Date()
                )
            }
        )

        await coordinator.refreshClaude()

        let cards = appState.rateLimits.filter { $0.provider == .claudeCode }
        #expect(cards.count == 2)
        #expect(cards.first { $0.accountID == "desktop:organization-1" }?.sevenDay?.utilization == 79)
        #expect(cards.first { $0.accountID == "code-account-2" }?.sevenDay?.utilization == 34)
        #expect(cards.first { $0.accountID == "code-account-2" }?.accountLabel == "Claude Code")
    }

    @Test @MainActor
    func desktopAndCodeCardsAppearBeforeCodeProbeFinishes() async {
        @MainActor final class ProbeGate {
            var continuation: CheckedContinuation<ProviderRateLimit, Error>?
        }
        let gate = ProbeGate()
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: {
                try await withCheckedThrowingContinuation { gate.continuation = $0 }
            },
            desktopHistoryAvailable: { true },
            loadClaudeDesktop: {
                ProviderRateLimit(
                    provider: .claudeCode,
                    accountID: "desktop:organization-1",
                    accountLabel: "Claude Desktop",
                    fiveHour: RateLimitWindow(utilization: 54),
                    status: .ok,
                    dataAsOf: Date()
                )
            }
        )
        coordinator.seedPlaceholders()
        let refresh = Task { await coordinator.refreshClaude() }
        for _ in 0..<100 where gate.continuation == nil {
            await Task.yield()
        }

        let cards = appState.rateLimits.filter { $0.provider == .claudeCode }
        #expect(cards.count == 2)
        #expect(cards.first { $0.accountLabel == "Claude Desktop" }?.fiveHour?.utilization == 54)
        #expect(cards.first { $0.accountLabel == "Claude Code" }?.status == .noData)
        #expect(cards.allSatisfy { $0.accountID != nil })

        gate.continuation?.resume(throwing: ClaudeUsageProbe.ProbeError.limitsNotApplicable)
        await refresh.value
    }

    /// If a Claude executable exists but the live probe fails and no cache can
    /// paint, surface the retryable card instead of collapsing it as no data.
    @Test @MainActor
    func claudeProbeFailureWithoutCacheSurfacesRetryableError() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.timedOut },
            loadClaudeCache: { nil }
        )

        await coordinator.refreshClaude()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .claudeCode })?.status
                == .retryableError
        )
    }

    /// Not having Claude installed is expected on many Macs and should retain
    /// the quiet capability notice rather than looking like an app failure.
    @Test @MainActor
    func missingClaudeInstallationWithoutCacheStaysQuiet() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.noBinary },
            loadClaudeCache: { nil }
        )

        await coordinator.refreshClaude()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .claudeCode })?.status == .noData
        )
    }

    /// A cached subscription snapshot must survive a later `.notApplicable`
    /// probe result. Claude Desktop can have a fresh plan-usage cache while
    /// the Claude Code process reports `rate_limits_available: false` (for
    /// example when its auth context is different). The live result must not
    /// erase the data already painted from disk.
    @Test @MainActor
    func claudeNotApplicableAfterFreshCacheKeepsCachedSnapshot() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let cached = self.claudeSnapshot(
            utilization: 10,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.limitsNotApplicable },
            loadClaudeCache: { cached }
        )

        await coordinator.refreshClaude()

        #expect(appState.rateLimits.first { $0.provider == .claudeCode } == cached)
    }

    private func commandCodeSnapshot(
        utilization: Double,
        dataAsOf: Date?
    ) -> ProviderRateLimit {
        ProviderRateLimit(
            provider: .commandCode,
            fiveHour: RateLimitWindow(
                utilization: utilization,
                resetsAt: Date(timeIntervalSince1970: 500),
                windowDuration: 5 * 60 * 60
            ),
            sevenDay: RateLimitWindow(
                utilization: utilization,
                resetsAt: Date(timeIntervalSince1970: 500),
                windowDuration: 7 * 24 * 60 * 60
            ),
            planLabel: "GOAT",
            status: .ok,
            fetchedAt: dataAsOf,
            dataAsOf: dataAsOf
        )
    }

    @Test @MainActor
    func concurrentCommandCodeRefreshesShareOneLiveRequest() async {
        let appState = AppState()
        appState.commandCodeRateLimitEnabled = true
        var fetchCount = 0
        let live = commandCodeSnapshot(
            utilization: 42,
            dataAsOf: Date(timeIntervalSince1970: 200)
        )
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCommandCodeLive: {
                fetchCount += 1
                try await Task.sleep(for: .milliseconds(50))
                return live
            }
        )

        let first = Task { @MainActor in await coordinator.refreshCommandCode() }
        let second = Task { @MainActor in await coordinator.refreshCommandCode() }
        await first.value
        await second.value

        #expect(fetchCount == 1)
        #expect(appState.rateLimits.first { $0.provider == .commandCode } == live)
        #expect(!appState.isCommandCodeRateLimitRefreshing)
    }

    @Test @MainActor
    func commandCodeMissingCredentialsStaysQuietWithoutCache() async {
        let appState = AppState()
        appState.commandCodeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCommandCodeLive: { throw CommandCodeUsageProbe.FetchError.noCredentials }
        )

        await coordinator.refreshCommandCode()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .commandCode })?.status == .noData
        )
    }

    @Test @MainActor
    func commandCodeNetworkFailureWithoutCacheSurfacesRetryableError() async {
        let appState = AppState()
        appState.commandCodeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCommandCodeLive: { throw CommandCodeUsageProbe.FetchError.transport }
        )

        await coordinator.refreshCommandCode()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .commandCode })?.status
                == .retryableError
        )
    }

    @Test @MainActor
    func closingPanelCancelsCommandCodeRefreshWithoutPublishingLateData() async {
        let appState = AppState()
        appState.commandCodeRateLimitEnabled = true
        var requestStarted = false
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCommandCodeLive: {
                requestStarted = true
                try await Task.sleep(for: .seconds(30))
                return self.commandCodeSnapshot(
                    utilization: 99,
                    dataAsOf: Date(timeIntervalSince1970: 300)
                )
            }
        )

        let refresh = Task { @MainActor in await coordinator.refreshCommandCode() }
        while !requestStarted { await Task.yield() }
        #expect(appState.isCommandCodeRateLimitRefreshing)

        coordinator.panelVisibilityChanged(visible: false)
        await refresh.value

        #expect(!appState.isCommandCodeRateLimitRefreshing)
        #expect(appState.rateLimits.first(where: { $0.provider == .commandCode }) == nil)
    }
}
