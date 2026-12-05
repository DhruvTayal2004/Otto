import Foundation

/// How much one tool or model costs to run and how capable it is, for choosing where work goes.
/// Values are coarse on purpose: people tune them to their own plans and keys.
public struct RoutingCostEntry: Codable, Equatable, Sendable {
  public var provider: AgentProvider
  /// A model ID, a prefix ending in `*` (`gemini/*`), or nil for the tool's default model.
  public var model: String?
  /// 0 free, 1 low, 2 medium, 3 high, 4 premium.
  public var cost: Int
  /// 1 basic, 2 light work, 3 solid, 4 strong, 5 best available.
  public var ability: Int
  /// Why the values are what they are, shown in the editable file.
  public var note: String?

  public init(
    provider: AgentProvider, model: String? = nil, cost: Int, ability: Int, note: String? = nil
  ) {
    self.provider = provider
    self.model = model
    self.cost = min(max(cost, 0), 4)
    self.ability = min(max(ability, 1), 5)
    self.note = note
  }

  func matches(provider: AgentProvider, model: String?) -> Bool {
    guard self.provider == provider else { return false }
    guard let pattern = self.model else { return true }
    guard let model else { return false }
    if pattern.hasSuffix("*") { return model.hasPrefix(String(pattern.dropLast())) }
    return pattern == model
  }

  /// Exact models beat prefixes, and prefixes beat the tool's default entry.
  var specificity: Int {
    guard let model else { return 0 }
    return model.hasSuffix("*") ? 1 : 2
  }
}

/// The table "Automatic" routing weighs. Built-in estimates, overridden by the person's own file.
public struct RoutingCostTable: Codable, Equatable, Sendable {
  public var entries: [RoutingCostEntry]

  public init(entries: [RoutingCostEntry]) { self.entries = entries }

  /// Used for anything the table does not list.
  public static let unlistedCost = 2
  public static let unlistedAbility = 3

  /// Starting estimates only. Real costs depend on each person's plans and keys, which is why
  /// the table is editable.
  public static let defaults = RoutingCostTable(entries: [
    .init(
      provider: .claudeCode, cost: 3, ability: 5, note: "Default Claude model; subscription or API"),
    .init(provider: .claudeCode, model: "opus", cost: 4, ability: 5),
    .init(provider: .claudeCode, model: "sonnet", cost: 2, ability: 4),
    .init(provider: .claudeCode, model: "haiku", cost: 1, ability: 3),
    .init(provider: .codex, cost: 2, ability: 4),
    .init(
      provider: .openCode, cost: 1, ability: 3, note: "Depends on the model OpenCode is set to"),
    .init(provider: .antigravity, cost: 1, ability: 4),
    .init(provider: .cursor, cost: 2, ability: 4),
    .init(provider: .grok, cost: 2, ability: 4),
    .init(provider: .pi, cost: 1, ability: 3),
    .init(provider: .hermes, cost: 1, ability: 3),
    .init(provider: .openAI, cost: 2, ability: 3, note: "Otto's harness on a paid API key"),
    .init(provider: .openAI, model: "local/*", cost: 0, ability: 2, note: "Your own local server"),
    .init(
      provider: .openAI, model: "gemini/*", cost: 0, ability: 3, note: "Free tier, rate-limited"),
    .init(provider: .openAI, model: "groq/*", cost: 0, ability: 2, note: "Free tier, rate-limited"),
  ])

  /// The most specific entry for a tool and model.
  public func entry(provider: AgentProvider, model: String?) -> RoutingCostEntry? {
    entries.filter { $0.matches(provider: provider, model: model) }
      .max { $0.specificity < $1.specificity }
  }

  /// `overrides` replace entries for the same tool and model, and add new ones.
  public func merging(_ overrides: RoutingCostTable) -> RoutingCostTable {
    var merged = entries
    for override in overrides.entries {
      merged.removeAll { $0.provider == override.provider && $0.model == override.model }
      merged.append(override)
    }
    return RoutingCostTable(entries: merged)
  }

  /// The built-in table with the person's file applied. A missing or unreadable file leaves
  /// the defaults in place.
  public static func load(overridesAt url: URL) -> RoutingCostTable {
    guard let data = try? Data(contentsOf: url),
      let overrides = try? JSONDecoder().decode(RoutingCostTable.self, from: data)
    else { return defaults }
    return defaults.merging(overrides)
  }
}
