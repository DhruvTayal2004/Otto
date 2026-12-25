import Foundation
import OttoApplicationTools
import OttoModels
import OttoRuntime
import Testing

@testable import OttoApp

@Suite("Onboarding & Shell Simulations")
@MainActor
struct OnboardingFlowTests {
  @Test func ranksSupportedThenOutdatedThenPopularExcludingShell() throws {
    let providers = try JSONDecoder().decode(
      [AgentProviderInfo].self,
      from: Data(
        """
        [
          {"provider":"Shell","installed":true,"compatibility":"supported"},
          {"provider":"Cursor","installed":false},
          {"provider":"Pi","installed":true,"version":"1.4.0","compatibility":"unsupported"},
          {"provider":"Claude Code","installed":true,"version":"2.1.0","compatibility":"supported"},
          {"provider":"Codex","installed":true,"version":"0.114.0","compatibility":"unsupported"},
          {"provider":"Antigravity","installed":false},
          {"provider":"OpenCode","installed":false}
        ]
        """.utf8))

    let ranked = FirstRunWelcomeView.rankProviders(providers)
    #expect(!ranked.contains(where: { $0.provider == .shell }))
    #expect(ranked.map(\.provider) == [.claudeCode, .codex, .pi, .antigravity, .cursor, .openCode])
    #expect(FirstRunWelcomeView.defaultSelection(from: providers) == .claudeCode)
  }

  @Test func fallsBackToCodexWhenNothingIsInstalled() throws {
    let providers = try JSONDecoder().decode(
      [AgentProviderInfo].self,
      from: Data(
        """
        [
          {"provider":"Cursor","installed":false},
          {"provider":"Claude Code","installed":false},
          {"provider":"Codex","installed":false},
          {"provider":"Pi","installed":false}
        ]
        """.utf8))

    let ranked = FirstRunWelcomeView.rankProviders(providers)
    #expect(Array(ranked.prefix(3).map(\.provider)) == [.codex, .claudeCode, .pi])
    #expect(FirstRunWelcomeView.defaultSelection(from: providers) == .codex)
  }

  @Test func usageWindowFormatsCountdownsAndThresholds() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let weekly = ProviderUsageWindow(
      id: "weekly",
      label: "Weekly",
      remainingFraction: 0.96,
      resetsAt: now.addingTimeInterval(5 * 86_400 + 11 * 3_600)
    )
    #expect(weekly.remainingPercent == 96)
    #expect(weekly.formattedCountdown(now: now) == "5d 11h")

    let fiveHour = ProviderUsageWindow(
      id: "5h",
      label: "5-hour",
      remainingFraction: 0.25,
      resetsAt: now.addingTimeInterval(3 * 3_600 + 20 * 60)
    )
    #expect(fiveHour.remainingPercent == 25)
    #expect(fiveHour.formattedCountdown(now: now) == "3h 20m")

    let expired = ProviderUsageWindow(
      id: "expired",
      label: "Limit",
      remainingFraction: 0.0,
      resetsAt: now.addingTimeInterval(-10)
    )
    #expect(expired.remainingPercent == 0)
    #expect(expired.formattedCountdown(now: now) == "now")
  }

  @Test func usageWindowWithoutAReadingIsNotShownAsFull() {
    // Issue #223: a provider with no quota reading used to be drawn as a full green ring.
    let unknown = ProviderUsageWindow.unreported(id: "pi-weekly", label: "Weekly")
    #expect(!unknown.reported)
    #expect(unknown.remainingFraction == 0)
    #expect(unknown.formattedCountdown() == nil)
    let measured = ProviderUsageWindow(
      id: "claude-weekly", label: "Weekly", remainingFraction: 0.4, resetsAt: nil)
    #expect(measured.reported)
  }

  @Test func usageRingsReadTheAccountsOwnClaudeLogin() {
    // Issue #223: Otto runs Claude with a relocated CLAUDE_CONFIG_DIR, whose login Claude Code
    // keeps in a keychain item named after the directory; the rings read only the default item.
    #expect(
      ProviderLiveUsageStore.claudeKeychainService(
        configDirectory: "/Users/example/Library/Application Support/Otto/Accounts/abc/claude-code")
        == "Claude Code-credentials-7cc6b0aa")
  }

  @Test func desktopControlSetupModelRefreshesCleanly() async {
    let model = DesktopControlSetupModel()
    await model.refresh()
    #expect(model.accessibility == DesktopControlReadiness.hasAccessibility)
    #expect(model.screenRecording == DesktopControlReadiness.hasScreenRecording)
  }

  @Test func sideDockStateStartsCleanAndSupportsEdgeFlip() {
    let state = SideAgentDockState()
    #expect(state.openSeat == nil)
    #expect(!state.isPinned)
    state.edge = .left
    #expect(state.edge == .left)
    state.edge = .right
    #expect(state.edge == .right)
  }
}
