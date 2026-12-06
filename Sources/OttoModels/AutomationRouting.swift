import Foundation

/// How much model an automation's task needs. Otto picks the cheapest model that does the job
/// well: a card refresh or a short summary does not need the provider's strongest model.
public enum AutomationTaskTier: String, Codable, CaseIterable, Sendable, Equatable {
  /// Short reads and write-ups: refresh a card, summarise, list, check a status.
  case light
  /// Everything that is neither clearly light nor clearly heavy.
  case standard
  /// Coding, research, browser work, shell commands and long multi-step instructions.
  case heavy

  public var label: String {
    switch self {
    case .light: "Light task"
    case .standard: "Standard task"
    case .heavy: "Heavy task"
    }
  }
}

/// The one global setting behind "Auto" automations: which providers Otto may use, in order of
/// preference. Switching the main provider is a single change here; no automation needs editing.
public struct AutomationRoutingSettings: Codable, Sendable, Equatable {
  public static let defaultsKey = "automation.routing"

  /// Preferred first. Providers that are not installed are skipped when a run starts.
  public var providerOrder: [AgentProvider]
  /// Pick a cheaper model for light tasks and a stronger one for heavy tasks. When off, each
  /// provider runs its own default model.
  public var smartModels: Bool
  /// Let automations pinned to one provider move to the next provider in the order when theirs
  /// runs out of quota or is signed out. "Auto" automations always do.
  public var failoverFixedProviders: Bool

  public static let defaultProviderOrder: [AgentProvider] = [
    .claudeCode, .codex, .openAI, .openCode, .cursor, .kimi, .grok, .pi, .antigravity, .hermes,
  ]

  public init(
    providerOrder: [AgentProvider] = Self.defaultProviderOrder, smartModels: Bool = true,
    failoverFixedProviders: Bool = true
  ) {
    self.providerOrder = Self.normalized(providerOrder)
    self.smartModels = smartModels
    self.failoverFixedProviders = failoverFixedProviders
  }

  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    // Unknown provider names (from a newer Otto) are dropped rather than failing the whole file.
    let raw = (try? values.decodeIfPresent([String].self, forKey: .providerOrder))
    self.providerOrder = Self.normalized(
      raw?.compactMap(AgentProvider.init(rawValue:)) ?? Self.defaultProviderOrder)
    self.smartModels = (try? values.decodeIfPresent(Bool.self, forKey: .smartModels)) ?? true
    self.failoverFixedProviders =
      (try? values.decodeIfPresent(Bool.self, forKey: .failoverFixedProviders)) ?? true
  }

  /// No duplicates and never the plain shell, which cannot do an automation's work.
  static func normalized(_ order: [AgentProvider]) -> [AgentProvider] {
    var seen: Set<AgentProvider> = []
    return order.filter { $0 != .shell && seen.insert($0).inserted }
  }

  /// The same order with `provider` moved to the front.
  public func preferring(_ provider: AgentProvider) -> Self {
    var copy = self
    copy.providerOrder = Self.normalized([provider] + providerOrder)
    return copy
  }

  public static func load(from defaults: UserDefaults) -> Self {
    guard let data = defaults.data(forKey: defaultsKey),
      let settings = try? JSONDecoder().decode(Self.self, from: data)
    else { return Self() }
    return settings
  }

  public func save(to defaults: UserDefaults) {
    guard let data = try? JSONEncoder().encode(self) else { return }
    defaults.set(data, forKey: Self.defaultsKey)
  }
}

/// Why a provider cannot take automation runs right now.
public enum ProviderHealthProblem: String, Codable, Sendable, Equatable {
  case outOfQuota
  case rateLimited
  case signedOut

  public var label: String {
    switch self {
    case .outOfQuota: "out of quota"
    case .rateLimited: "rate limited"
    case .signedOut: "signed out"
    }
  }
}

/// A provider Otto saw fail for a reason that will fail the next run too, until it clears.
public struct ProviderHealth: Codable, Sendable, Equatable {
  public var provider: AgentProvider
  public var problem: ProviderHealthProblem
  /// The provider's own wording, trimmed.
  public var message: String
  public var since: Date
  /// When Otto tries it again first. Nil keeps it last until a run there works.
  public var until: Date?

  public init(
    provider: AgentProvider, problem: ProviderHealthProblem, message: String, since: Date = .now,
    until: Date? = nil
  ) {
    self.provider = provider
    self.problem = problem
    self.message = message
    self.since = since
    self.until = until
  }

  public func isActive(at date: Date) -> Bool { until.map { $0 > date } ?? true }

  /// "Claude Code is out of quota until 3:05 PM", for warnings.
  public var summary: String {
    let base = "\(provider.rawValue) is \(problem.label)"
    guard let until else { return base }
    let time = until.formatted(date: .omitted, time: .shortened)
    return problem == .signedOut
      ? base + ". Sign in again; Otto retries it after \(time)."
      : base + " until \(time)"
  }
}
