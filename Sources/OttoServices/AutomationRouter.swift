import Foundation
import OttoModels

/// One way to start an automation's agent: which provider, which model and effort, and why.
public struct AutomationLaunchChoice: Equatable, Sendable {
  public var provider: AgentProvider
  /// Nil keeps the provider's own default model.
  public var model: String?
  public var effort: String?
  public var tier: AutomationTaskTier
  /// One plain line for the run history, e.g. "Light task · Claude Code · haiku".
  public var note: String

  public init(
    provider: AgentProvider, model: String?, effort: String?, tier: AutomationTaskTier,
    note: String
  ) {
    self.provider = provider
    self.model = model
    self.effort = effort
    self.tier = tier
    self.note = note
  }
}

/// Decides which provider and model run an automation. Pure, so the rules are easy to test:
/// the caller supplies the settings, what is installed and which providers are unhealthy.
///
/// Judging the task is deliberately conservative and keyword based, like
/// `RoutinePermissionPreflight`: no model call is spent deciding which model to call. Anything
/// that looks like real work is heavy; only short, read-and-report tasks are light.
public enum AutomationRouter {
  static let heavyMarkers = [
    "code", "coding", "implement", "refactor", "debug", "fix the bug", "fix bugs", "pull request",
    "repo", "repository", "commit", "deploy", "build", "compile", "unit test", "test suite",
    "research", "investigate", "deep dive", "in-depth", "in depth", "analyse", "analyze",
    "analysis", "audit", "scrape", "crawl", "browse", "browser", "website", "web page",
    "log in to", "fill in", "fill out", "spreadsheet", "write a report", "write an article",
    "blog post", "edit the video", "render",
  ]
  static let lightMarkers = [
    "summary", "summarise", "summarize", "brief", "digest", "refresh", "update the card",
    "headline", "remind", "reminder", "list", "status", "check", "count", "quote", "weather",
    "what's new", "what is new", "top 3", "top three", "short", "how many", "unread",
  ]
  /// Longer than this and a task is never light; much longer and it is heavy.
  static let lightMaximumCharacters = 600
  static let heavyMinimumCharacters = 1_500

  public static func tier(for routine: Routine) -> AutomationTaskTier {
    let text = (routine.instruction + "\n" + (routine.afterApproval ?? "")).lowercased()
    let needs = RoutinePermissionPreflight.evaluate(routine).requiredCapabilities
    if needs.contains(.browser) || needs.contains(.shell)
      || routine.permissionMode == RoutinePermissionPreflight.unrestricted
      || text.count >= heavyMinimumCharacters
      || containsWord(of: heavyMarkers, in: text)
    {
      return .heavy
    }
    let reportsSomewhere: Bool
    switch routine.delivery {
    case .homeCard, .brief: reportsSomewhere = true
    default: reportsSomewhere = false
    }
    if needs.isEmpty, text.count <= lightMaximumCharacters,
      reportsSomewhere || containsWord(of: lightMarkers, in: text)
    {
      return .light
    }
    return .standard
  }

  /// Whole words only, so "report" never reads as "repo" nor "decode" as "code".
  static func containsWord(of markers: [String], in text: String) -> Bool {
    markers.contains { marker in
      var range = text.startIndex..<text.endIndex
      while let found = text.range(of: marker, range: range) {
        let before =
          found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
        let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
        if !(before?.isLetter ?? false), !(after?.isLetter ?? false) { return true }
        range = found.upperBound..<text.endIndex
      }
      return false
    }
  }

  /// The model and effort for `tier` on `provider`. Only aliases every account accepts are
  /// named; providers whose model depends on the account or key keep their default.
  public static func model(for provider: AgentProvider, tier: AutomationTaskTier)
    -> (model: String?, effort: String?)
  {
    switch (provider, tier) {
    case (.claudeCode, .light): ("haiku", "low")
    case (.claudeCode, .standard): ("sonnet", nil)
    case (.claudeCode, .heavy): ("opus", nil)
    case (.codex, .light): ("gpt-5.4-mini", "low")
    case (.codex, .standard): (nil, "medium")
    case (.codex, .heavy): (nil, "high")
    default: (nil, nil)
    }
  }

  /// Every provider worth trying for one run, best first. `excluding` holds providers this run
  /// already failed on. Providers that are out of quota, rate limited or signed out go last,
  /// so they are only tried when nothing else can take the run.
  public static func plan(
    for routine: Routine, settings: AutomationRoutingSettings, installed: Set<AgentProvider>,
    health: [AgentProvider: ProviderHealth], excluding: Set<AgentProvider> = [],
    now: Date = .now
  ) -> [AutomationLaunchChoice] {
    guard case .spawnProvider(let raw) = routine.target else { return [] }
    let pinned: AgentProvider? =
      Routine.isAutoProvider(raw)
      ? nil
      : AgentProvider.allCases.first { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame }
    if !Routine.isAutoProvider(raw), pinned == nil { return [] }

    var providers: [AgentProvider] = []
    if let pinned { providers.append(pinned) }
    if pinned == nil || settings.failoverFixedProviders {
      providers += settings.providerOrder.filter { installed.contains($0) }
    }
    var seen: Set<AgentProvider> = []
    providers = providers.filter { !excluding.contains($0) && seen.insert($0).inserted }
    let isUnhealthy = { (provider: AgentProvider) in
      health[provider]?.isActive(at: now) == true
    }
    providers = providers.filter { !isUnhealthy($0) } + providers.filter(isUnhealthy)

    let tier = tier(for: routine)
    return providers.map { provider in
      // The provider the person pinned runs exactly as they set it up: their model, or the
      // provider's default. Otto sizes the model only where it chose the provider itself.
      if provider == pinned {
        let model = routine.model.flatMap { $0.isEmpty ? nil : $0 }
        return AutomationLaunchChoice(
          provider: provider, model: model, effort: nil, tier: tier,
          note: "\(provider.rawValue) · \(model ?? "default model")")
      }
      let chosen =
        settings.smartModels ? Self.model(for: provider, tier: tier) : (model: nil, effort: nil)
      let modelName = chosen.model ?? "default model"
      return AutomationLaunchChoice(
        provider: provider, model: chosen.model, effort: chosen.effort, tier: tier,
        note: settings.smartModels
          ? "\(tier.label) · \(provider.rawValue) · \(modelName)"
          : "\(provider.rawValue) · \(modelName)")
    }
  }
}
