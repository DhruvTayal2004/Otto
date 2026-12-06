import Foundation
import OttoModels

/// A provider run that stopped because the CLI is signed out, its login expired or its API key
/// was rejected. Like `ProviderUsageLimit`, detection is provider-neutral and must only be given
/// a run's failure text or a short result, never a whole conversation.
public struct ProviderSignInProblem: Equatable, Sendable {
  public var provider: AgentProvider
  public var message: String

  public init(provider: AgentProvider, message: String) {
    self.provider = provider
    self.message = message
  }

  /// Phrases providers use when their credentials are missing or no longer accepted (lowercased).
  static let signals = [
    "not logged in", "not signed in", "please log in", "please login", "please sign in",
    "please run /login", "run /login", "claude login", "codex login", "login required",
    "log in again", "sign in again", "re-authenticate", "reauthenticate",
    "authentication_error", "authentication failed", "authentication required",
    "invalid api key", "invalid x-api-key", "invalid_api_key", "incorrect api key",
    "api key not valid", "no api key", "missing api key", "oauth token has expired",
    "token has expired", "token expired", "session expired", "credentials have expired",
    "invalid authentication credentials", "401 unauthorized", "status 401", "error 401",
  ]

  public static func detect(in text: String, provider: AgentProvider) -> ProviderSignInProblem? {
    let lowered = text.lowercased()
    guard let signal = signals.first(where: { lowered.contains($0) }) else { return nil }
    let line =
      text.split(whereSeparator: \.isNewline).map(String.init)
      .last { $0.lowercased().contains(signal) } ?? text
    return ProviderSignInProblem(
      provider: provider,
      message: String(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240)))
  }
}
