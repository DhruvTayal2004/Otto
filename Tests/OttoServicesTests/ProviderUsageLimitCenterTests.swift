import Foundation
import OttoModels
import OttoRuntime
import Testing

@testable import OttoServices

@Suite("ProviderUsageLimitCenter expiry and recovery (#183)")
struct ProviderUsageLimitCenterTests {
  private func makeNotice(
    provider: AgentProvider = .openCode,
    accountID: UUID? = nil,
    resetsAt: Date? = nil
  ) -> ProviderUsageLimitNotice {
    ProviderUsageLimitNotice(
      nodeID: UUID(),
      limit: ProviderUsageLimit(
        provider: provider,
        message: "Usage limit reached",
        resetsAt: resetsAt
      ),
      accountID: accountID,
      accountName: "Default",
      prompt: "Help me",
      alternatives: [],
      projectName: nil
    )
  }

  @MainActor
  @Test("clearExpired removes notices whose reset time has passed and keeps active ones")
  func clearExpiredRemovesPastResetNotices() {
    let center = ProviderUsageLimitCenter()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let expired = makeNotice(provider: .openCode, resetsAt: now.addingTimeInterval(-60))
    let future = makeNotice(provider: .claudeCode, resetsAt: now.addingTimeInterval(3_600))
    let unknownReset = makeNotice(provider: .codex, resetsAt: nil)

    center.set(expired)
    center.set(future)
    center.set(unknownReset)

    #expect(center.activeNotice(for: .openCode, now: now) == nil)
    #expect(center.activeNotice(for: .claudeCode, now: now) == future)
    #expect(center.activeNotice(for: .codex, now: now) == unknownReset)

    center.clearExpired(now: now)
    #expect(center.notices[expired.nodeID] == nil)
    #expect(center.notices[future.nodeID] == future)
    #expect(center.notices[unknownReset.nodeID] == unknownReset)
  }

  @MainActor
  @Test("clearMatching clears stale notices for the same provider and account on successful run")
  func clearMatchingClearsStaleOpenCodeNotice() {
    let center = ProviderUsageLimitCenter()
    let accountA = UUID()
    let accountB = UUID()
    let staleOpenCode = makeNotice(provider: .openCode, accountID: accountA, resetsAt: nil)
    let otherAccount = makeNotice(provider: .openCode, accountID: accountB, resetsAt: nil)
    let otherProvider = makeNotice(provider: .claudeCode, accountID: accountA, resetsAt: nil)

    center.set(staleOpenCode)
    center.set(otherAccount)
    center.set(otherProvider)

    center.clearMatching(provider: .openCode, accountID: accountA)
    #expect(center.notices[staleOpenCode.nodeID] == nil)
    #expect(center.notices[otherAccount.nodeID] == otherAccount)
    #expect(center.notices[otherProvider.nodeID] == otherProvider)
  }
}
