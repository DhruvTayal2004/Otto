import Combine
import Foundation
import OttoModels
import OttoRuntime

/// Which providers Otto recently saw run out of quota, hit a rate limit or lose their sign-in.
/// "Auto" automations route around them, and Automations shows a warning while one is unhealthy.
/// Kept in memory: after a relaunch the next failed run reports the problem again.
@MainActor
public final class ProviderHealthCenter: ObservableObject {
  @Published public private(set) var problems: [AgentProvider: ProviderHealth] = [:]

  /// How long a rate-limited provider, or one out of quota without a stated reset, is avoided.
  public nonisolated static let rateLimitCooldown: TimeInterval = 10 * 60
  public nonisolated static let quotaCooldown: TimeInterval = 60 * 60

  public init() {}

  /// Problems that still apply now, worst first.
  public func activeProblems(at date: Date = .now) -> [ProviderHealth] {
    problems.values.filter { $0.isActive(at: date) }
      .sorted { $0.since > $1.since }
  }

  public func record(_ health: ProviderHealth) { problems[health.provider] = health }

  /// A run worked on this provider, so whatever was wrong has cleared.
  public func clear(_ provider: AgentProvider) {
    if problems[provider] != nil { problems[provider] = nil }
  }

  /// Works out whether a run's failure text is a provider problem, and records it if so.
  /// Returns nil for ordinary task failures, which another provider would not fix.
  @discardableResult
  public func recordProblem(
    in text: String, provider: AgentProvider, now: Date = .now
  ) -> ProviderHealth? {
    guard let health = Self.problem(in: text, provider: provider, now: now) else { return nil }
    record(health)
    return health
  }

  public nonisolated static func problem(
    in text: String, provider: AgentProvider, now: Date = .now
  ) -> ProviderHealth? {
    if let signIn = ProviderSignInProblem.detect(in: text, provider: provider) {
      // Tried again after the cooldown, so signing in elsewhere (a chat, a terminal) is enough;
      // nobody has to come back and clear the warning.
      return ProviderHealth(
        provider: provider, problem: .signedOut, message: signIn.message, since: now,
        until: now.addingTimeInterval(quotaCooldown))
    }
    guard let limit = ProviderUsageLimit.detect(in: text, provider: provider, now: now) else {
      return nil
    }
    let lowered = limit.message.lowercased()
    let rateOnly =
      limit.resetsAt == nil
      && ["too many requests", "rate limit", "rate_limit"].contains(where: lowered.contains)
    return ProviderHealth(
      provider: provider, problem: rateOnly ? .rateLimited : .outOfQuota,
      message: limit.message, since: now,
      until: limit.resetsAt ?? now.addingTimeInterval(rateOnly ? rateLimitCooldown : quotaCooldown))
  }
}
