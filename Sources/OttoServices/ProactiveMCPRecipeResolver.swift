import CryptoKit
import Foundation
import OttoModels
import OttoTools

// Proactive Engine v2.2: work out on its own how to watch an MCP server the person already
// configured, with zero setup.
//
// The resolver reads each tool's input schema and fills safe, bounded defaults for feed
// parameters (a small `limit`, open state, no archived items). When the feed tool needs a
// container id (a Slack channel, a Linear team) it pairs it with a read-only tool that lists
// containers, and the poller reads the first few active containers. A server with no such
// feed (a code runner, a docs search) is a tool, not a feed: Otto never watches it.
//
// Read-only is enforced in three places: only policy-allowed tools are ever chosen here, the
// poller re-checks both tool names before it connects, and `ProactiveMCPSession.callTool`
// checks name and annotations again before anything leaves Otto.

// MARK: - Roles

/// What Otto made of a configured MCP server.
public enum ProactiveMCPServerRole: String, Codable, Sendable, Equatable {
  /// It has a read-only feed Otto can poll without arguments from the person.
  case feed
  /// A tool rather than a feed: its read tools need a query, code or a URL to do anything.
  case utility
  /// Otto could not open it to look (it failed to start, timed out or refused).
  case unreachable
}

/// The resolver's verdict for one server.
public struct ProactiveMCPResolution: Sendable, Equatable {
  public var role: ProactiveMCPServerRole
  public var recipe: ProactiveMCPPollRecipe?

  public init(role: ProactiveMCPServerRole, recipe: ProactiveMCPPollRecipe? = nil) {
    self.role = role
    self.recipe = recipe
  }
}

// MARK: - Resolver

public enum ProactiveMCPRecipeResolver {
  /// Items asked for per read. Small: Otto only needs what is new since last time.
  public static let feedLimit = "15"
  /// Containers asked for when listing them, to pick the most active few.
  public static let containerListLimit = "50"
  public static let defaultMaxContainers = 4

  /// Words in a tool name that say it reads activity.
  static let activityWords: Set<String> = [
    "messages", "message", "notifications", "notification", "unread", "inbox", "recent",
    "issues", "issue", "events", "mentions", "threads", "activity", "updates", "feed", "emails",
    "mail", "posts", "history", "tasks", "tickets", "pulls", "prs", "alerts", "incidents",
  ]
  /// Words in a tool name that say it reads metadata rather than activity.
  static let metadataWords: Set<String> = [
    "channels", "channel", "users", "user", "members", "servers", "guilds", "teams", "team",
    "workspaces", "labels", "tools", "schema", "config", "settings", "me", "profile", "whoami",
    "info", "roles", "emojis", "projects", "project", "boards", "spaces", "conversations",
    "rooms", "chats", "docs", "documentation",
  ]

  /// A container id argument (normalised: lowercased, no `_`/`-`) → the nouns a tool that
  /// lists such containers has in its name.
  static let containerNouns: [String: [String]] = [
    "channelid": ["channels", "conversations"], "channel": ["channels", "conversations"],
    "conversationid": ["conversations", "channels"], "conversation": ["conversations", "channels"],
    "guildid": ["guilds", "servers"], "serverid": ["servers", "guilds"],
    "teamid": ["teams"], "team": ["teams"], "projectid": ["projects"], "project": ["projects"],
    "boardid": ["boards"], "chatid": ["chats"], "roomid": ["rooms"], "spaceid": ["spaces"],
    "listid": ["lists"],
  ]

  /// Server names that are tools by nature. Otto does not even start them to look.
  static let utilityNameHints = [
    "repl", "docs", "documentation", "browser", "computer-use", "computeruse", "playwright",
    "puppeteer", "filesystem", "sequential-thinking", "sequentialthinking", "context7",
    "postgres", "sqlite", "terminal", "shell",
  ]

  public static func looksLikeUtility(serverName: String) -> Bool {
    let name = ProactiveSourceKey.normalizedServerName(serverName)
    return utilityNameHints.contains { name.contains($0) }
  }

  static func normalized(_ argument: String) -> String {
    argument.lowercased().filter { $0 != "_" && $0 != "-" }
  }

  /// What to do with one argument when Otto fills arguments on its own.
  enum Fill: Equatable {
    case value(String)
    /// Leave it out; the server's own default applies.
    case omit
    /// It takes a container id, filled per container by a two-step poll.
    case container
    /// Otto cannot choose a value safely (a query, code, a URL, an unknown id).
    case unfillable
  }

  /// Safe, deterministic values for common feed parameters. Free-form inputs are never guessed.
  static func fill(_ argument: String, in tool: ProactiveMCPTool, required: Bool, forListing: Bool)
    -> Fill
  {
    let name = normalized(argument)
    let type = tool.argumentTypes[argument] ?? "string"
    let options = tool.argumentEnums[argument] ?? []
    func pick(_ preferred: [String]) -> String? {
      for wanted in preferred {
        if let match = options.first(where: { normalized($0) == normalized(wanted) }) {
          return match
        }
      }
      return nil
    }
    if containerNouns[name] != nil, !forListing { return .container }
    switch name {
    case "limit", "count", "pagesize", "maxresults", "perpage", "first", "max", "size", "top",
      "num", "numresults", "maxitems", "n":
      guard type != "boolean" else { return required ? .unfillable : .omit }
      return .value(forListing ? containerListLimit : feedLimit)
    case "channeltypes", "types", "conversationtypes":
      if !options.isEmpty {
        let wanted = options.filter {
          let value = $0.lowercased()
          return (value.contains("public") || value.contains("private")) && !value.contains("im")
        }
        let chosen = wanted.isEmpty ? [options[0]] : wanted
        return .value(type == "array" ? chosen.joined(separator: ",") : chosen[0])
      }
      return .value("public_channel,private_channel")
    case "includearchived", "archived", "showarchived", "witharchived":
      return .value("false")
    case "excludearchived":
      return .value("true")
    case "sort", "sortby", "orderby", "order", "direction", "sortorder", "sortdirection":
      if let chosen = pick([
        "recent", "updated", "updatedAt", "updated_at", "newest", "latest", "lastActivity",
        "activity", "desc", "descending", "popularity", "created", "createdAt",
      ]) {
        return .value(chosen)
      }
      if !options.isEmpty { return .value(options[0]) }
      guard required else { return .omit }
      return .value(
        ["order", "direction", "sortorder", "sortdirection"].contains(name) ? "desc" : "updated")
    case "state", "status":
      if let chosen = pick(["open", "opened", "active", "in_progress", "started", "todo", "unread"])
      {
        return .value(chosen)
      }
      if !options.isEmpty { return required ? .value(options[0]) : .omit }
      return required ? .value("open") : .omit
    case "filter":
      if let chosen = pick(["unread", "recent", "open", "active", "all"]) { return .value(chosen) }
      if !options.isEmpty { return .value(options[0]) }
      return required ? .unfillable : .omit
    default:
      break
    }
    guard required else { return .omit }
    if let value = tool.argumentDefaults[argument] { return .value(value) }
    if let first = options.first { return .value(first) }
    if type == "boolean" { return .value("false") }
    return .unfillable
  }

  /// Arguments for `tool`, or nil when a required one cannot be filled. `container` is the
  /// argument a two-step poll fills per container, when the tool needs one.
  static func arguments(for tool: ProactiveMCPTool, forListing: Bool = false)
    -> (arguments: [String: String], container: String?)?
  {
    var arguments: [String: String] = [:]
    var container: String?
    let names = Set(tool.requiredArguments).union(tool.argumentTypes.keys).sorted()
    for name in names {
      let required = tool.requiredArguments.contains(name)
      switch fill(name, in: tool, required: required, forListing: forListing) {
      case .value(let value): arguments[name] = value
      case .omit: continue
      case .container:
        // Only a required container id makes this a two-step poll; an optional one is left out.
        guard required else { continue }
        guard container == nil else { return nil }
        container = name
      case .unfillable: return nil
      }
    }
    return (arguments, container)
  }

  static func score(_ tool: ProactiveMCPTool, ignoring nouns: Set<String> = []) -> Int {
    let words = Set(ProactiveReadOnlyToolPolicy.words(tool.name))
    var score = 0
    if !words.isDisjoint(with: activityWords) { score += 4 }
    if words.contains("list") || words.contains("search") || words.contains("recent") { score += 1 }
    let metadata = metadataWords.subtracting(nouns).subtracting(nouns.map { String($0.dropLast()) })
    if !words.isDisjoint(with: metadata) { score -= 3 }
    if tool.readOnlyHint == true { score += 1 }
    return score
  }

  /// The best container listing for `argument`, if the server has a read-only one Otto can
  /// call on its own.
  static func containerStep(for argument: String, tools: [ProactiveMCPTool])
    -> ProactiveMCPContainerStep?
  {
    guard let nouns = containerNouns[normalized(argument)] else { return nil }
    var best: (tool: ProactiveMCPTool, arguments: [String: String], rank: Int)?
    for tool in tools where ProactiveReadOnlyToolPolicy.isAllowed(tool) {
      let words = Set(ProactiveReadOnlyToolPolicy.words(tool.name))
      guard let index = nouns.firstIndex(where: words.contains),
        words.contains("list") || words.contains("get") || words.contains("search")
          || words.contains("find") || words.contains("view"),
        words.isDisjoint(with: activityWords.subtracting(["conversations"])),
        let filled = arguments(for: tool, forListing: true), filled.container == nil
      else { continue }
      // A listing of the first noun beats one of the second; `list` beats `search`.
      let rank = index * 10 + (words.contains("list") ? 0 : 1) + filled.arguments.count
      if best.map({ rank < $0.rank || (rank == $0.rank && tool.name < $0.tool.name) }) ?? true {
        best = (tool, filled.arguments, rank)
      }
    }
    return best.map {
      ProactiveMCPContainerStep(
        toolName: $0.tool.name, arguments: $0.arguments, idArgument: argument,
        maxContainers: defaultMaxContainers)
    }
  }

  /// Decides whether `tools` make a feed and, if so, how to read it with zero setup.
  public static func resolve(serverName: String, tools: [ProactiveMCPTool])
    -> ProactiveMCPResolution
  {
    var best: (recipe: ProactiveMCPPollRecipe, score: Int)?
    for tool in tools where ProactiveReadOnlyToolPolicy.isAllowed(tool) {
      let words = Set(ProactiveReadOnlyToolPolicy.words(tool.name))
      guard !words.isDisjoint(with: activityWords), let filled = arguments(for: tool) else {
        continue
      }
      var recipe = ProactiveMCPPollRecipe(
        serverName: serverName, toolName: tool.name, arguments: filled.arguments)
      var score: Int
      if let argument = filled.container {
        guard let step = containerStep(for: argument, tools: tools) else { continue }
        recipe.container = step
        score = Self.score(tool, ignoring: Set(containerNouns[normalized(argument)] ?? [])) - 1
      } else {
        score = Self.score(tool)
      }
      guard score > 0 else { continue }
      if best.map({ score > $0.score || (score == $0.score && tool.name < $0.recipe.toolName) })
        ?? true
      {
        best = (recipe, score)
      }
    }
    guard let best else { return ProactiveMCPResolution(role: .utility) }
    return ProactiveMCPResolution(role: .feed, recipe: best.recipe)
  }
}

// MARK: - Containers

/// One container a listing returned.
public struct ProactiveMCPContainer: Sendable, Equatable {
  public var id: String
  public var name: String?
}

public enum ProactiveMCPContainerPicker {
  static let idKeys = [
    "id", "channel_id", "channelId", "conversation_id", "guild_id", "team_id", "teamId",
    "project_id", "projectId", "key", "uuid",
  ]
  static let nameKeys = ["name", "name_normalized", "title", "display_name", "displayName"]
  /// Recency first, then size, to find the most active containers.
  static let recencyKeys = [
    "updated", "updated_at", "updatedAt", "last_activity", "lastActivity", "lastActivityAt",
    "last_message_at", "lastMessageAt", "latest", "last_read",
  ]
  static let sizeKeys = [
    "num_members", "member_count", "memberCount", "membercount", "members_count",
  ]

  /// The `limit` most active containers that are not archived, muted or left.
  public static func containers(from result: ProactiveMCPToolResult, limit: Int)
    -> [ProactiveMCPContainer]
  {
    var records: [[String: JSONValue]] = []
    if let structured = result.structured,
      let found = ProactiveMCPItemExtractor.records(in: structured)
    {
      records = found
    } else if let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(result.text.utf8)),
      let found = ProactiveMCPItemExtractor.records(in: parsed)
    {
      records = found
    } else {
      records = csvRecords(result.text)
    }
    var ranked: [(container: ProactiveMCPContainer, recency: Double, size: Double, order: Int)] = []
    for (order, record) in records.prefix(500).enumerated() {
      guard let id = ProactiveMCPItemExtractor.firstString(record, idKeys), !id.isEmpty,
        id.count <= 200
      else { continue }
      if truthy(record, ["is_archived", "archived", "isArchived", "is_muted", "muted", "isMuted"]) {
        continue
      }
      if case .bool(false) = record["is_member"] ?? record["isMember"] { continue }
      ranked.append(
        (
          ProactiveMCPContainer(
            id: id, name: ProactiveMCPItemExtractor.firstString(record, nameKeys)),
          number(record, recencyKeys), number(record, sizeKeys), order
        ))
    }
    ranked.sort {
      if $0.recency != $1.recency { return $0.recency > $1.recency }
      if $0.size != $1.size { return $0.size > $1.size }
      return $0.order < $1.order
    }
    return ranked.prefix(max(limit, 0)).map(\.container)
  }

  static func truthy(_ record: [String: JSONValue], _ keys: [String]) -> Bool {
    keys.contains { key in
      switch record[key] {
      case .bool(true): true
      case .string(let value): value.lowercased() == "true"
      default: false
      }
    }
  }

  /// A number or a date (seconds since 1970) under the first of `keys` that has one.
  static func number(_ record: [String: JSONValue], _ keys: [String]) -> Double {
    for key in keys {
      switch record[key] {
      case .number(let value): return value
      case .string(let value):
        if let number = Double(value) { return number }
        if let date = ISO8601DateFormatter().date(from: value) { return date.timeIntervalSince1970 }
      default: continue
      }
    }
    return 0
  }

  /// Some servers answer listings as CSV (`ID,Name,…`): each row becomes a record.
  static func csvRecords(_ text: String) -> [[String: JSONValue]] {
    let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
    guard
      let header = lines.first?.split(separator: ",", omittingEmptySubsequences: false)
        .map({ $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }),
      header.contains(where: { ["id", "channelid", "channel_id"].contains($0.lowercased()) })
    else { return [] }
    return lines.dropFirst().prefix(500).map { line in
      let cells = line.split(separator: ",", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }
      var record: [String: JSONValue] = [:]
      for (index, column) in header.enumerated() where index < cells.count {
        let key = column.lowercased() == "channelid" ? "id" : column.lowercased()
        record[key] = Double(cells[index]).map(JSONValue.number) ?? .string(cells[index])
      }
      return record
    }
  }
}

// MARK: - Poller

/// Reads one MCP feed in a single short session: the feed tool once, or (two-step) the
/// container listing and then the feed tool in each of the first few containers. Bounded in
/// containers, bytes and wall time, and never calls anything but read-only tools.
public struct ProactiveMCPPoller: Sendable {
  public var client: ProactiveMCPClient
  /// Total text read across every call of one poll.
  public var maxTotalBytes: Int
  /// The whole poll, including the listing.
  public var maxDuration: TimeInterval

  /// What the person calls the source ("Slack"), used only to word a failure.
  public var sourceName: String?

  public init(
    client: ProactiveMCPClient, maxTotalBytes: Int = 256 * 1024, maxDuration: TimeInterval = 30,
    sourceName: String? = nil
  ) {
    self.client = client
    self.maxTotalBytes = max(maxTotalBytes, 1024)
    self.maxDuration = max(maxDuration, 1)
    self.sourceName = sourceName
  }

  /// Throws when a result is an error, flagged or not. An error payload must never be read as
  /// an empty (or one-item) feed: that would overwrite the baseline with nothing.
  private func checkFailure(_ result: ProactiveMCPToolResult) throws {
    if let kind = ProactiveMCPErrorPayload.failure(in: result) {
      throw ProactiveMCPError.toolReturnedError(
        message: ProactiveMCPErrorPayload.message(kind, source: sourceName))
    }
  }

  public func poll(
    _ transport: ProactiveMCPTransport, toolName: String, arguments: [String: String],
    container: ProactiveMCPContainerStep?, filter: ProactiveMCPItemFilter? = nil
  ) async throws -> [ProactiveConnectorItem] {
    // Checked before anything is launched, for both steps.
    try ProactiveMCPSession.checkName(toolName)
    if let container { try ProactiveMCPSession.checkName(container.toolName) }
    // The clock starts once a permit is held: time spent queued behind other sources is not
    // this source's read time.
    return try await client.withSession(transport) { session in
      try await read(
        session, toolName: toolName, arguments: arguments, container: container, filter: filter,
        started: Date())
    }
  }

  private func read(
    _ session: ProactiveMCPSession, toolName: String, arguments: [String: String],
    container: ProactiveMCPContainerStep?, filter: ProactiveMCPItemFilter?, started: Date
  ) async throws -> [ProactiveConnectorItem] {
    guard let container else {
      let result = try await session.callTool(toolName, arguments: arguments)
      try checkFailure(result)
      return ProactiveMCPItemExtractor.items(from: result, filter: filter)
    }
    let listing = try await session.callTool(container.toolName, arguments: container.arguments)
    // A listing that failed (Slack's `{"ok": false, "error": "account_inactive"}`) is not "no
    // channels": it fails the poll, so the watcher keeps its baseline and shows the problem.
    try checkFailure(listing)
    let limit = min(
      max(container.maxContainers ?? ProactiveMCPRecipeResolver.defaultMaxContainers, 1), 10)
    let containers = ProactiveMCPContainerPicker.containers(from: listing, limit: limit)
    var items: [ProactiveConnectorItem] = []
    var bytes = listing.text.utf8.count
    var failures = 0
    var lastFailure: ProactiveMCPErrorPayload.Kind?
    for entry in containers {
      guard Date().timeIntervalSince(started) < maxDuration, bytes < maxTotalBytes,
        items.count < ProactiveMCPItemExtractor.maxItems
      else { break }
      var perContainer = arguments
      perContainer[container.idArgument] = entry.id
      let result: ProactiveMCPToolResult
      do {
        result = try await session.callTool(toolName, arguments: perContainer)
      } catch let error as ProactiveMCPError {
        // A refused tool is never retried; a single bad container does not sink the poll.
        if case .mutatingToolBlocked = error { throw error }
        failures += 1
        continue
      }
      bytes += result.text.utf8.count
      if let kind = ProactiveMCPErrorPayload.failure(in: result) {
        // Signed out applies to every channel: stop rather than read the rest.
        if kind == .auth { try checkFailure(result) }
        lastFailure = kind
        failures += 1
        continue
      }
      let label = entry.name.map { $0.hasPrefix("#") ? $0 : "#" + $0 } ?? entry.id
      items += ProactiveMCPItemExtractor.items(from: result).map { item in
        var item = item
        if item.channel == nil || item.channel == entry.id { item.channel = label }
        return item
      }
    }
    if !containers.isEmpty, failures == containers.count {
      if let lastFailure {
        throw ProactiveMCPError.toolReturnedError(
          message: ProactiveMCPErrorPayload.message(lastFailure, source: sourceName))
      }
      throw ProactiveCheckError("None of the containers could be read.")
    }
    if let filter { items = items.filter { ProactiveMCPItemExtractor.matches($0, filter) } }
    return Array(items.prefix(ProactiveMCPItemExtractor.maxItems))
  }
}

// MARK: - Catalog

/// What Otto learned about one configured server, cached so it is not started on every pass.
/// Tool names and plain arguments only; the transport is represented by a hash.
public struct ProactiveMCPCatalogEntry: Codable, Sendable, Equatable {
  public var role: ProactiveMCPServerRole
  public var recipe: ProactiveMCPPollRecipe?
  public var checkedAt: Date
  /// A hash of the server's name and launch configuration: a change means look again.
  public var fingerprint: String

  public init(
    role: ProactiveMCPServerRole, recipe: ProactiveMCPPollRecipe? = nil, checkedAt: Date,
    fingerprint: String
  ) {
    self.role = role
    self.recipe = recipe
    self.checkedAt = checkedAt
    self.fingerprint = fingerprint
  }

  /// Feeds are looked at again daily, tools weekly, unreachable servers hourly.
  public func isFresh(at now: Date, fingerprint: String) -> Bool {
    guard self.fingerprint == fingerprint else { return false }
    let ttl: TimeInterval =
      switch role {
      case .feed: 24 * 60 * 60
      case .utility: 7 * 24 * 60 * 60
      case .unreachable: 60 * 60
      }
    return now.timeIntervalSince(checkedAt) < ttl && checkedAt <= now.addingTimeInterval(60)
  }

  /// `name` plus how it is launched or reached, hashed: no command line or URL is stored.
  public static func fingerprint(for server: ProactiveMCPServerConfig) -> String {
    let identity =
      ProactiveSourceKey.normalizedServerName(server.name) + "\u{1f}"
      + (ProactiveMCPDiscovery.transportIdentity(server.transport) ?? "none")
    return SHA256.hash(data: Data(identity.utf8)).prefix(8).map { String(format: "%02x", $0) }
      .joined()
  }
}

/// `.otto/proactive/mcp-catalog.json`.
public actor ProactiveMCPCatalogStore {
  private struct File: Codable {
    var schemaVersion = 1
    var entries: [String: ProactiveMCPCatalogEntry] = [:]
  }

  private var file = File()
  private let fileURL: URL

  public init(workspacePath: String) {
    fileURL = URL(fileURLWithPath: workspacePath).appending(
      path: ".otto/proactive/mcp-catalog.json")
    if let saved = WorkspaceJSONFile.loadRecovering(File.self, from: fileURL, fileManager: .default)
    {
      file = saved
    }
  }

  public var entries: [String: ProactiveMCPCatalogEntry] { file.entries }

  public func entry(_ sourceKey: String) -> ProactiveMCPCatalogEntry? { file.entries[sourceKey] }

  public func set(_ sourceKey: String, _ entry: ProactiveMCPCatalogEntry) {
    file.entries[sourceKey] = entry
    try? WorkspaceJSONFile.save(file, to: fileURL, fileManager: .default)
  }

  /// Forgets servers that are no longer configured.
  public func retain(_ sourceKeys: Set<String>) {
    let before = file.entries.count
    file.entries = file.entries.filter { sourceKeys.contains($0.key) }
    if file.entries.count != before {
      try? WorkspaceJSONFile.save(file, to: fileURL, fileManager: .default)
    }
  }
}
