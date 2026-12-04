import Foundation
import OttoTools

/// Keeps the tool list sent with each request short. The built-in local tools, the two catalog
/// tools and a core set of high-frequency Otto tools are always offered; every other Otto tool
/// appears only as a one-line catalog entry in the system prompt until the model loads it with
/// `load_otto_tools` or `search_otto_tools`, or simply calls it. Loaded tools join the list from
/// the next round of the same turn.
public actor HarnessToolCatalog: HarnessToolSet {
  public static let searchToolName = "search_otto_tools"
  public static let loadToolName = "load_otto_tools"
  public static let metaToolNames: Set<String> = [searchToolName, loadToolName]

  static let coreNames: Set<String> = [
    "agent.ask_user", "browser.open", "browser.inspect", "browser.click", "browser.type",
    "browser.screenshot", "memory.search", "memory.fetch", "skill.list", "skill.read",
    "terminal.run", "terminal.wait",
  ]

  /// Otto tools every request carries: the core set and all `docs.*` tools.
  public static func isCore(actualName: String) -> Bool {
    coreNames.contains(actualName) || actualName.hasPrefix("docs.")
  }

  /// Otto tools that only read, judged by their verb. Unknown tools are treated as mutating.
  public static func isReadOnly(actualName: String) -> Bool {
    let verb = actualName.split(separator: ".").last.map(String.init) ?? actualName
    if ["search", "fetch", "inspect", "recall", "status", "providers", "budget"].contains(verb) {
      return true
    }
    return ["get", "list", "read"].contains { verb == $0 || verb.hasPrefix($0 + "_") }
  }

  public static var metaTools: [HarnessTool] {
    [
      HarnessTool(
        name: searchToolName,
        description:
          "Find Otto tools by keyword in the catalog listed in your instructions. Matching tools are loaded so you can call them from your next step.",
        inputSchema: .object([
          "type": .string("object"),
          "properties": .object([
            "query": .object([
              "type": .string("string"), "description": .string("Words describing the task."),
            ])
          ]),
          "required": .array([.string("query")]),
        ])),
      HarnessTool(
        name: loadToolName,
        description:
          "Load the full definitions of Otto tools from the catalog by name so you can call them from your next step.",
        inputSchema: .object([
          "type": .string("object"),
          "properties": .object([
            "names": .object([
              "type": .string("array"), "items": .object(["type": .string("string")]),
              "description": .string("Tool names from the catalog, e.g. routine_create."),
            ])
          ]),
          "required": .array([.string("names")]),
        ])),
    ]
  }

  private let fixed: [HarnessTool]
  private let tools: [String: HarnessTool]
  /// Exposed (provider-safe) name to Otto's actual name.
  private let actualNames: [String: String]
  private var active: Set<String>
  /// One line per deferred tool, for the system prompt.
  public nonisolated let catalogText: String

  /// `tools` carry exposed names; `actualNames` maps them back to Otto's dotted names.
  public init(fixed: [HarnessTool], tools: [HarnessTool], actualNames: [String: String]) {
    self.fixed = fixed
    self.tools = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    self.actualNames = actualNames
    let core = Set(
      tools.map(\.name).filter { Self.isCore(actualName: actualNames[$0] ?? $0) })
    self.active = core
    self.catalogText =
      tools
      .filter { !core.contains($0.name) }
      .sorted { $0.name < $1.name }
      .map { "- \($0.name): \(Self.summary($0.description))" }
      .joined(separator: "\n")
  }

  public func activeTools() -> [HarnessTool] {
    fixed + active.sorted().compactMap { tools[$0] }
  }

  public func isActive(_ exposedName: String) -> Bool { active.contains(exposedName) }

  /// Loads tools by exposed or actual name. Returns the exposed names loaded and names unknown.
  @discardableResult
  public func activate(_ names: [String]) -> (loaded: [String], unknown: [String]) {
    var loaded: [String] = []
    var unknown: [String] = []
    for name in names {
      guard let exposed = exposedName(for: name) else {
        unknown.append(name)
        continue
      }
      active.insert(exposed)
      loaded.append(exposed)
    }
    return (loaded, unknown)
  }

  public func search(_ query: String, limit: Int = 8) -> [HarnessTool] {
    let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    guard !words.isEmpty else { return [] }
    let scored = tools.values.compactMap { tool -> (HarnessTool, Int)? in
      let name = (actualNames[tool.name] ?? tool.name).lowercased()
      let description = tool.description.lowercased()
      let score = words.reduce(0) { total, word in
        total + (name.contains(word) ? 3 : 0) + (description.contains(word) ? 1 : 0)
      }
      return score > 0 ? (tool, score) : nil
    }
    return
      scored
      .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.name < $1.0.name }
      .prefix(limit).map(\.0)
  }

  /// Runs `search_otto_tools` or `load_otto_tools`.
  public func handleMetaCall(_ call: HarnessToolCall) throws -> String {
    guard case .object(let arguments) = call.arguments else {
      throw HarnessLocalToolError.invalidArguments("\(call.name) needs an arguments object.")
    }
    switch call.name {
    case Self.searchToolName:
      guard case .string(let query) = arguments["query"] else {
        throw HarnessLocalToolError.invalidArguments("Missing required argument: query")
      }
      let matches = search(query)
      guard !matches.isEmpty else { return "No Otto tools match \"\(query)\"." }
      activate(matches.map(\.name))
      return "Loaded \(matches.count) matching Otto tools; call them by these names:\n"
        + matches.map { "- \($0.name): \(Self.summary($0.description))" }.joined(separator: "\n")
    case Self.loadToolName:
      let names: [String]
      switch arguments["names"] {
      case .array(let values): names = values.compactMap(\.stringValue)
      case .string(let value): names = [value]
      default: throw HarnessLocalToolError.invalidArguments("Missing required argument: names")
      }
      let result = activate(names)
      var lines: [String] = []
      if !result.loaded.isEmpty {
        lines.append("Loaded; call them by these names: " + result.loaded.joined(separator: ", "))
      }
      if !result.unknown.isEmpty {
        lines.append("Not found: " + result.unknown.joined(separator: ", "))
      }
      return lines.joined(separator: "\n")
    default:
      throw HarnessLocalToolError.invalidArguments("Unknown catalog tool: \(call.name)")
    }
  }

  private func exposedName(for name: String) -> String? {
    if tools[name] != nil { return name }
    return actualNames.first { $0.value == name }?.key
  }

  static func summary(_ description: String) -> String {
    let firstLine =
      description.split(whereSeparator: \.isNewline).first.map(String.init) ?? description
    let sentence =
      firstLine.range(of: ". ").map { String(firstLine[..<$0.lowerBound]) + "." }
      ?? firstLine
    return sentence.count > 110 ? String(sentence.prefix(107)) + "…" : sentence
  }
}

/// Routes a call to the built-in local tools, the catalog tools, or Otto. A cataloged Otto tool
/// called before it was loaded still runs, and is loaded for the rest of the turn.
public struct HarnessCompositeExecutor: HarnessToolExecutor {
  public let local: HarnessLocalTools
  public let catalog: HarnessToolCatalog
  public let remote: (any HarnessToolExecutor)?
  /// Exposed name to Otto's actual name, for read-only checks.
  public let actualNames: [String: String]

  public init(
    local: HarnessLocalTools,
    catalog: HarnessToolCatalog,
    remote: (any HarnessToolExecutor)?,
    actualNames: [String: String]
  ) {
    self.local = local
    self.catalog = catalog
    self.remote = remote
    self.actualNames = actualNames
  }

  public func execute(_ call: HarnessToolCall) async throws -> String {
    if local.handles(call.name) { return try await local.execute(call) }
    if HarnessToolCatalog.metaToolNames.contains(call.name) {
      return try await catalog.handleMetaCall(call)
    }
    guard let remote else {
      throw HarnessLocalToolError.failed("Otto tools are unavailable: \(call.name)")
    }
    let output = try await remote.execute(call)
    if actualNames[call.name] != nil { await catalog.activate([call.name]) }
    return output
  }

  public func isParallelSafe(_ call: HarnessToolCall) -> Bool {
    if local.handles(call.name) { return local.isParallelSafe(call) }
    if HarnessToolCatalog.metaToolNames.contains(call.name) { return false }
    guard let actual = actualNames[call.name] else { return false }
    return HarnessToolCatalog.isReadOnly(actualName: actual)
  }
}
