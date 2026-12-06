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

/// Editing support, so people can change the table in a form instead of a JSON file.
extension RoutingCostTable {
  /// Names for each cost level, 0 to 4.
  public static let costNames = ["Free", "Low", "Medium", "High", "Premium"]
  /// Names for each ability level, 1 to 5.
  public static let abilityNames = ["Basic", "Light work", "Solid", "Strong", "Best available"]

  /// Whether Otto ships a row for this tool and model. Saved files only override built-in rows,
  /// so removing one would bring it straight back.
  public static func isBuiltIn(_ entry: RoutingCostEntry) -> Bool {
    defaults.entries.contains { $0.provider == entry.provider && $0.model == entry.model }
  }

  /// Blank models and notes become nil and surrounding spaces are dropped.
  public func normalized() -> RoutingCostTable {
    RoutingCostTable(
      entries: entries.map { entry in
        var next = entry
        next.model = Self.trimmed(entry.model)
        next.note = Self.trimmed(entry.note)
        return next
      })
  }

  /// Everything that stops the table from being saved, in plain English. Rows count from 1.
  public func problems(title: (AgentProvider) -> String = \.rawValue) -> [String] {
    var found: [String] = []
    var seen: [String: Int] = [:]
    for (index, entry) in normalized().entries.enumerated() {
      let row = "Row \(index + 1) (\(title(entry.provider)))"
      if entry.provider == .shell { found.append("\(row): Shell can't take work. Pick a tool.") }
      if let model = entry.model {
        if model.dropLast().contains("*") || model == "*" {
          found.append(
            "\(row): a * can only go at the end of a model name, like gemini/*. Leave the model empty to cover every model."
          )
        }
        if model.contains(where: \.isWhitespace) {
          found.append("\(row): model names can't contain spaces.")
        }
      }
      if !(0...4).contains(entry.cost) {
        found.append("\(row): cost must be from 0 (free) to 4 (premium).")
      }
      if !(1...5).contains(entry.ability) {
        found.append("\(row): ability must be from 1 (basic) to 5 (best available).")
      }
      let key = "\(entry.provider.rawValue)\u{0}\(entry.model ?? "")"
      if let first = seen[key] {
        let model = entry.model.map { "model \"\($0)\"" } ?? "the tool's default model"
        found.append(
          "Rows \(first) and \(index + 1) both set \(title(entry.provider)) with \(model). Remove one."
        )
      } else {
        seen[key] = index + 1
      }
    }
    return found
  }

  /// The table as the JSON people can edit by hand.
  public func jsonText() throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(self), as: UTF8.self)
  }

  /// Reads hand-edited JSON, explaining what is wrong in plain words when it can't.
  public static func parse(jsonText text: String) throws -> RoutingCostTable {
    do {
      return try JSONDecoder().decode(RoutingCostTable.self, from: Data(text.utf8))
    } catch let error as DecodingError {
      throw RoutingCostTableError.unreadable(Self.explain(error))
    }
  }

  /// Checks the table and writes it where `load(overridesAt:)` reads it.
  public func save(to url: URL, title: (AgentProvider) -> String = \.rawValue) throws {
    let table = normalized()
    let problems = table.problems(title: title)
    guard problems.isEmpty else { throw RoutingCostTableError.invalid(problems) }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(try table.jsonText().utf8).write(to: url, options: .atomic)
  }

  private static func trimmed(_ text: String?) -> String? {
    let value = text?.trimmingCharacters(in: .whitespacesAndNewlines)
    return value?.isEmpty == false ? value : nil
  }

  private static func explain(_ error: DecodingError) -> String {
    func place(_ path: [CodingKey]) -> String {
      let row = path.first { $0.intValue != nil }?.intValue.map { "row \($0 + 1)" }
      let field = path.last { $0.intValue == nil && $0.stringValue != "entries" }?.stringValue
      return [row, field.map { "\"\($0)\"" }].compactMap { $0 }.joined(separator: ", ")
    }
    switch error {
    case .dataCorrupted(let context) where context.codingPath.isEmpty:
      return "This isn't valid JSON. Check for a missing comma, quote or bracket."
    case .dataCorrupted(let context):
      let spot = place(context.codingPath)
      if context.codingPath.last?.stringValue == "provider" {
        return
          "In \(spot), that tool name isn't one Otto knows. Use a name like \"Claude Code\" or \"OpenCode\"."
      }
      return "In \(spot), the value isn't valid."
    case .keyNotFound(let key, let context):
      let spot = place(context.codingPath)
      return spot.isEmpty
        ? "The \"\(key.stringValue)\" list is missing."
        : "In \(spot), \"\(key.stringValue)\" is missing."
    case .typeMismatch(_, let context), .valueNotFound(_, let context):
      return
        "In \(place(context.codingPath)), the value has the wrong type. Costs and abilities are whole numbers; models and notes are text in quotes."
    @unknown default:
      return "The file couldn't be read."
    }
  }
}

public enum RoutingCostTableError: LocalizedError, Equatable {
  case unreadable(String)
  case invalid([String])

  public var errorDescription: String? {
    switch self {
    case .unreadable(let reason): reason
    case .invalid(let problems): problems.joined(separator: "\n")
    }
  }
}
