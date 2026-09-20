import Foundation
import Testing
@testable import VibeUsage

@MainActor
struct RateLimitCardViewTests {
    private func snapshot(
        provider: ProviderRateLimit.Provider,
        status: ProviderRateLimit.Status
    ) -> ProviderRateLimit {
        ProviderRateLimit(provider: provider, status: status)
    }

    /// Regression for the Settings mismatch: Claude is enabled, but its
    /// settled `.noData` result used to make the card disappear whenever Codex
    /// had data, leaving the dashboard looking Codex-only.
    @Test
    func enabledClaudeRemainsVisibleBesideAvailableCodex() {
        let visible = RateLimitCardView.visibleProviders(
            codex: snapshot(provider: .codex, status: .ok),
            claude: snapshot(provider: .claudeCode, status: .noData),
            codexEnabled: true,
            claudeEnabled: true,
            codexRefreshing: false,
            claudeRefreshing: false
        )

        #expect(visible == [.codex, .claudeCode])
    }

    /// Preserve the intentionally compact empty state when neither provider
    /// has anything useful to show.
    @Test
    func twoSettledEmptyProvidersUseTheNoticeBar() {
        let visible = RateLimitCardView.visibleProviders(
            codex: snapshot(provider: .codex, status: .noData),
            claude: snapshot(provider: .claudeCode, status: .noData),
            codexEnabled: true,
            claudeEnabled: true,
            codexRefreshing: false,
            claudeRefreshing: false
        )

        #expect(visible.isEmpty)
    }

    @Test
    func onlyEnabledProviderIsVisible() {
        let visible = RateLimitCardView.visibleProviders(
            codex: snapshot(provider: .codex, status: .ok),
            claude: snapshot(provider: .claudeCode, status: .ok),
            codexEnabled: false,
            claudeEnabled: true,
            codexRefreshing: false,
            claudeRefreshing: false
        )

        #expect(visible == [.claudeCode])
    }

    @Test
    func refreshingClaudeKeepsBothEnabledProvidersVisible() {
        let visible = RateLimitCardView.visibleProviders(
            codex: snapshot(provider: .codex, status: .noData),
            claude: snapshot(provider: .claudeCode, status: .noData),
            codexEnabled: true,
            claudeEnabled: true,
            codexRefreshing: false,
            claudeRefreshing: true
        )

        #expect(visible == [.codex, .claudeCode])
    }

    @Test
    func disabledRefreshingProviderIsNotVisible() {
        let visible = RateLimitCardView.visibleProviders(
            codex: snapshot(provider: .codex, status: .ok),
            claude: snapshot(provider: .claudeCode, status: .noData),
            codexEnabled: true,
            claudeEnabled: false,
            codexRefreshing: false,
            claudeRefreshing: true
        )

        #expect(visible == [.codex])
    }

    @Test
    func commandCodeRemainsVisibleWithCodexAndClaude() {
        let visible = RateLimitCardView.visibleProviders(
            codex: snapshot(provider: .codex, status: .ok),
            claude: snapshot(provider: .claudeCode, status: .ok),
            commandCode: ProviderRateLimit(provider: .commandCode, status: .ok),
            codexEnabled: true,
            claudeEnabled: true,
            commandCodeEnabled: true,
            codexRefreshing: false,
            claudeRefreshing: false,
            commandCodeRefreshing: false
        )

        #expect(visible == [.codex, .claudeCode, .commandCode])
    }

    @Test
    func onlyCommandCodeProviderIsFullWidthCandidate() {
        let visible = RateLimitCardView.visibleProviders(
            codex: snapshot(provider: .codex, status: .noData),
            claude: snapshot(provider: .claudeCode, status: .noData),
            commandCode: ProviderRateLimit(provider: .commandCode, status: .ok),
            codexEnabled: false,
            claudeEnabled: false,
            commandCodeEnabled: true,
            codexRefreshing: false,
            claudeRefreshing: false,
            commandCodeRefreshing: false
        )

        #expect(visible == [.commandCode])
    }

    @Test
    func commandCodeRefreshingKeepsItsEnabledCardVisible() {
        let visible = RateLimitCardView.visibleProviders(
            codex: snapshot(provider: .codex, status: .noData),
            claude: snapshot(provider: .claudeCode, status: .noData),
            commandCode: ProviderRateLimit(provider: .commandCode, status: .noData),
            codexEnabled: false,
            claudeEnabled: false,
            commandCodeEnabled: true,
            codexRefreshing: false,
            claudeRefreshing: false,
            commandCodeRefreshing: true
        )

        #expect(visible == [.commandCode])
    }

    @Test
    func desktopStaysInTopRowWhenCodeHasDataButDesktopDoesNot() {
        let desktop = ProviderRateLimit(
            provider: .claudeCode,
            accountID: "desktop:organization-1",
            accountLabel: "Claude Desktop",
            status: .noData
        )
        let code = ProviderRateLimit(
            provider: .claudeCode,
            accountID: "code-account-2",
            accountLabel: "Claude Code",
            status: .ok
        )

        #expect(RateLimitCardView.primaryClaudeSnapshot(in: [code, desktop]).id == desktop.id)
    }

    @Test
    func twoClaudeAccountsAndCommandCodeFillTwoRows() {
        let codex = snapshot(provider: .codex, status: .ok)
        let desktop = ProviderRateLimit(provider: .claudeCode, accountID: "desktop:org", status: .ok)
        let code = ProviderRateLimit(provider: .claudeCode, accountID: "code:other", status: .noData)
        let commandCode = snapshot(provider: .commandCode, status: .ok)

        let rows = RateLimitCardView.cardRows(
            codex: codex,
            claude: desktop,
            otherClaudeAccounts: [code],
            commandCode: commandCode
        )

        #expect(rows.map { $0.map(\.id) } == [
            [codex.id, desktop.id],
            [code.id, commandCode.id]
        ])
    }

    @Test
    func finalCardSpansOneRowWhenOnlyThreeCardsExist() {
        let codex = snapshot(provider: .codex, status: .ok)
        let desktop = ProviderRateLimit(provider: .claudeCode, accountID: "desktop:org", status: .ok)
        let commandCode = snapshot(provider: .commandCode, status: .ok)

        let rows = RateLimitCardView.cardRows(
            codex: codex,
            claude: desktop,
            otherClaudeAccounts: [],
            commandCode: commandCode
        )

        #expect(rows.map(\.count) == [2, 1])
        #expect(rows[1][0].id == commandCode.id)
    }
}
