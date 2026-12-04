import CryptoKit
import Foundation
import OttoModels
import OttoRuntime
import OttoTools

// Proactive Engine v2.1: find the MCP servers the person already configured (in Otto, Claude
// Code, Codex and Cursor) and turn what a read-only tool returns into items to diff.

// MARK: - Discovered servers

/// Where a server's configuration came from, in order of preference.
public enum ProactiveMCPConfigOrigin: String, Codable, Sendable, CaseIterable, Comparable {
  case otto
  case claudeCode
  case codex
  case cursor

  private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }

  public var displayName: String {
    switch self {
    case .otto: "Otto"
    case .claudeCode: "Claude Code"
    case .codex: "Codex"
    case .cursor: "Cursor"
    }
  }
}

/// A configured MCP server. The transport can hold credentials, so this type is never encoded
/// and its description is the secret-free summary.
public struct ProactiveMCPServerConfig: Sendable, Equatable, CustomStringConvertible {
  /// The name as configured, e.g. `discord`.
  public var name: String
  public var origin: ProactiveMCPConfigOrigin
  /// Other tools that configure the same server.
  public var alsoConfiguredIn: [ProactiveMCPConfigOrigin]
  /// Nil when Otto knows the server exists but not how to reach it.
  public var transport: ProactiveMCPTransport?
  /// Why it cannot be polled, when it cannot.
  public var unsupportedReason: String?

  public init(
    name: String, origin: ProactiveMCPConfigOrigin,
    alsoConfiguredIn: [ProactiveMCPConfigOrigin] = [],
    transport: ProactiveMCPTransport?, unsupportedReason: String? = nil
  ) {
    self.name = name
    self.origin = origin
    self.alsoConfiguredIn = alsoConfiguredIn
    self.transport = transport
    self.unsupportedReason = unsupportedReason
  }

  public var sourceKey: String { ProactiveSourceKey.mcp(name) }
  public var pollable: Bool { transport != nil && unsupportedReason == nil }

  /// "Discord", from `discord` or `discord-mcp`.
  public var displayName: String {
    var base = name
    for suffix in ["-mcp-server", "_mcp_server", "-mcp", "_mcp", "-server", " mcp"]
    where base.lowercased().hasSuffix(suffix) && base.count > suffix.count {
      base = String(base.dropLast(suffix.count))
    }
    let words = base.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " })
    let title = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    return ProactiveSanitizer.clean(title.isEmpty ? name : title, limit: 40)
  }

  public var summary: ProactiveMCPServerSummary { ProactiveMCPServerSummary(self) }
  public var description: String {
    "MCP server \(summary.name) [\(summary.transport)] from \(origin.rawValue)"
  }
}

/// What Otto shows or logs about a server: names, never values. Environment variables and
/// headers are listed by name only; arguments and URLs are redacted.
public struct ProactiveMCPServerSummary: Codable, Sendable, Equatable {
  public var name: String
  public var sourceKey: String
  public var origin: ProactiveMCPConfigOrigin
  public var alsoConfiguredIn: [ProactiveMCPConfigOrigin]
  /// stdio, http or unsupported.
  public var transport: String
  /// Executable name plus redacted arguments, for stdio servers.
  public var command: String?
  /// `scheme://host/path`, no query or user info, for HTTP servers.
  public var endpoint: String?
  public var environmentKeys: [String]
  public var headerNames: [String]
  public var pollable: Bool
  public var note: String?

  init(_ server: ProactiveMCPServerConfig) {
    name = ProactiveSanitizer.clean(server.name, limit: 60)
    sourceKey = server.sourceKey
    origin = server.origin
    alsoConfiguredIn = server.alsoConfiguredIn
    pollable = server.pollable
    note = server.unsupportedReason
    environmentKeys = []
    headerNames = []
    switch server.transport {
    case .stdio(let config):
      transport = "stdio"
      let executable = URL(fileURLWithPath: config.command).lastPathComponent
      let arguments = config.arguments.prefix(8).map(Self.redactArgument)
      command = ProactiveSanitizer.clean(
        ([executable] + arguments).joined(separator: " "), limit: 160)
      environmentKeys = config.environment.keys.sorted()
    case .http(let config):
      transport = "http"
      endpoint = Self.endpoint(config.url)
      headerNames = config.headers.keys.sorted()
    case nil:
      transport = "unsupported"
    }
  }

  /// `--token=abc` → `--token=[redacted]`; anything credential-shaped → `[redacted]`.
  static func redactArgument(_ argument: String) -> String {
    let lowered = argument.lowercased()
    if let equals = argument.firstIndex(of: "="),
      ["token", "key", "secret", "password", "auth", "bearer"].contains(where: lowered.contains)
    {
      return String(argument[...equals]) + ProactiveSanitizer.redactedMarker
    }
    return ProactiveSanitizer.redact(argument)
  }

  static func endpoint(_ raw: String) -> String? {
    guard let components = URLComponents(string: raw), let host = components.host else {
      return nil
    }
    let scheme = components.scheme ?? "https"
    let port = components.port.map { ":\($0)" } ?? ""
    return ProactiveSanitizer.clean("\(scheme)://\(host)\(port)\(components.path)", limit: 160)
  }
}

// MARK: - Discovery

/// The configuration files to read. Tests point every path at a temporary directory so they
/// never read the person's real home.
public struct ProactiveMCPConfigPaths: Sendable, Hashable {
  /// Otto's own `{"mcpServers": {...}}` files.
  public var otto: [URL]
  /// Claude Code user files (`~/.claude.json`): top-level `mcpServers` and the workspace's
  /// entry under `projects`.
  public var claudeUser: [URL]
  /// Claude Code project files (`.mcp.json`).
  public var claudeProject: [URL]
  /// Codex `config.toml` files (`[mcp_servers.<name>]`).
  public var codex: [URL]
  /// Cursor `mcp.json` files.
  public var cursor: [URL]

  public init(
    otto: [URL] = [], claudeUser: [URL] = [], claudeProject: [URL] = [], codex: [URL] = [],
    cursor: [URL] = []
  ) {
    self.otto = otto
    self.claudeUser = claudeUser
    self.claudeProject = claudeProject
    self.codex = codex
    self.cursor = cursor
  }

  public static func standard(homeDirectory: String, workspacePath: String) -> Self {
    let home = URL(fileURLWithPath: homeDirectory, isDirectory: true)
    let workspace = URL(fileURLWithPath: workspacePath, isDirectory: true)
    return Self(
      otto: [workspace.appending(path: ".otto/mcp-servers.json")],
      claudeUser: [home.appending(path: ".claude.json")],
      claudeProject: [workspace.appending(path: ".mcp.json")],
      codex: [
        home.appending(path: ".codex/config.toml"), workspace.appending(path: ".codex/config.toml"),
      ],
      cursor: [
        home.appending(path: ".cursor/mcp.json"), workspace.appending(path: ".cursor/mcp.json"),
      ])
  }
}

/// Reads the person's MCP configuration, read-only. Servers are deduplicated by name and by
/// identical transport (Otto's own entry wins over a CLI's), and Otto's own server is skipped
/// so Otto never polls itself.
public struct ProactiveMCPDiscovery: Sendable {
  public var paths: ProactiveMCPConfigPaths
  /// The workspace path used to pick the right `projects` entry in `~/.claude.json`.
  public var workspacePath: String
  /// Otto integrations of the MCP kind, by name. Their settings live in Keychain, so they are
  /// known by name only unless a config file also describes them.
  public var ottoIntegrationNames: [String]
  /// For `${VAR}` expansion and Codex `bearer_token_env_var`.
  public var environment: [String: String]
  /// `~/.claude.json` keeps project history too, so it can be several megabytes.
  public static let maxFileBytes = 16 * 1024 * 1024
  public static let maxServers = 100

  public init(
    paths: ProactiveMCPConfigPaths, workspacePath: String, ottoIntegrationNames: [String] = [],
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) {
    self.paths = paths
    self.workspacePath = workspacePath
    self.ottoIntegrationNames = ottoIntegrationNames
    self.environment = environment
  }

  public func discover() -> [ProactiveMCPServerConfig] {
    var found: [ProactiveMCPServerConfig] = []
    for name in ottoIntegrationNames {
      found.append(
        ProactiveMCPServerConfig(
          name: name, origin: .otto, transport: nil,
          unsupportedReason:
            "Otto keeps this server's settings in Keychain. Add its command or URL to .otto/mcp-servers.json to let Otto read it."
        ))
    }
    for url in paths.otto { found += servers(inJSON: url, origin: .otto, projects: false) }
    for url in paths.claudeUser {
      found += servers(inJSON: url, origin: .claudeCode, projects: true)
    }
    for url in paths.claudeProject {
      found += servers(inJSON: url, origin: .claudeCode, projects: false)
    }
    for url in paths.codex { found += servers(inTOML: url) }
    for url in paths.cursor { found += servers(inJSON: url, origin: .cursor, projects: false) }
    return Self.deduplicated(found.filter { !Self.isOttoItself($0) })
  }

  /// Otto's own MCP server (`otto`, or `muse` from before the rename), by name or executable.
  public static func isOttoItself(_ server: ProactiveMCPServerConfig) -> Bool {
    if OttoMCPRegistration.serverNames.contains(server.name.lowercased()) { return true }
    if case .stdio(let config) = server.transport {
      if OttoMCPRegistration.isOttoExecutable(config.command) { return true }
      if config.arguments.contains(where: OttoMCPRegistration.isOttoExecutable) { return true }
    }
    return false
  }

  /// One entry per server: same name, or same command/URL, is the same server. The preferred
  /// origin wins; a reachable transport beats an entry that only knows the name.
  public static func deduplicated(_ servers: [ProactiveMCPServerConfig])
    -> [ProactiveMCPServerConfig]
  {
    var merged: [ProactiveMCPServerConfig] = []
    for server in servers.sorted(by: { $0.origin < $1.origin }) {
      let key = ProactiveSourceKey.normalizedServerName(server.name)
      let identity = transportIdentity(server.transport)
      guard
        let index = merged.firstIndex(where: {
          ProactiveSourceKey.normalizedServerName($0.name) == key
            || (identity != nil && transportIdentity($0.transport) == identity)
        })
      else {
        if merged.count < maxServers { merged.append(server) }
        continue
      }
      var existing = merged[index]
      if existing.origin != server.origin, !existing.alsoConfiguredIn.contains(server.origin) {
        existing.alsoConfiguredIn.append(server.origin)
      }
      if existing.transport == nil, server.transport != nil {
        existing.transport = server.transport
        existing.unsupportedReason = server.unsupportedReason
      }
      merged[index] = existing
    }
    return merged
  }

  static func transportIdentity(_ transport: ProactiveMCPTransport?) -> String? {
    switch transport {
    case .stdio(let config):
      return "stdio:" + ([config.command] + config.arguments).joined(separator: "\u{1f}")
    case .http(let config):
      guard let components = URLComponents(string: config.url), let host = components.host else {
        return nil
      }
      return "http:\(host.lowercased())\(components.port.map { ":\($0)" } ?? "")\(components.path)"
    case nil:
      return nil
    }
  }

  // JSON (Otto, Claude Code, Cursor)

  private func load(_ url: URL) -> Data? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
      let size = attributes[.size] as? NSNumber, size.intValue <= Self.maxFileBytes
    else { return nil }
    return FileManager.default.contents(atPath: url.path)
  }

  func servers(inJSON url: URL, origin: ProactiveMCPConfigOrigin, projects: Bool)
    -> [ProactiveMCPServerConfig]
  {
    guard let data = load(url),
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return [] }
    var entries: [(String, [String: Any])] = []
    func collect(_ raw: Any?) {
      guard let dictionary = raw as? [String: Any] else { return }
      for (name, value) in dictionary.sorted(by: { $0.key < $1.key }) {
        if let config = value as? [String: Any] { entries.append((name, config)) }
      }
    }
    collect(root["mcpServers"])
    if projects, let all = root["projects"] as? [String: Any] {
      let standardized = URL(fileURLWithPath: workspacePath).standardizedFileURL.path
      for (path, value) in all
      where URL(fileURLWithPath: path).standardizedFileURL.path == standardized {
        collect((value as? [String: Any])?["mcpServers"])
      }
    }
    return entries.compactMap { name, config in server(name: name, json: config, origin: origin) }
  }

  func server(name rawName: String, json: [String: Any], origin: ProactiveMCPConfigOrigin)
    -> ProactiveMCPServerConfig?
  {
    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 120 else { return nil }
    if (json["disabled"] as? Bool) == true || (json["enabled"] as? Bool) == false { return nil }
    let type = (json["type"] as? String ?? json["transport"] as? String ?? "").lowercased()
    let env = strings(json["env"])
    if let command = json["command"] as? String, !command.isEmpty {
      return ProactiveMCPServerConfig(
        name: name, origin: origin,
        transport: .stdio(
          ProactiveMCPStdioConfig(
            command: expand(command),
            arguments: (json["args"] as? [Any] ?? []).compactMap {
              ($0 as? String).map(expand)
            }, environment: env.mapValues(expand),
            workingDirectory: (json["cwd"] as? String).map(expand))))
    }
    if let rawURL = (json["url"] as? String) ?? (json["serverUrl"] as? String)
      ?? (json["httpUrl"] as? String),
      !rawURL.isEmpty
    {
      if type == "sse" {
        return ProactiveMCPServerConfig(
          name: name, origin: origin, transport: nil,
          unsupportedReason:
            "This server uses the older SSE transport, which Otto does not read yet.")
      }
      return ProactiveMCPServerConfig(
        name: name, origin: origin,
        transport: .http(
          ProactiveMCPHTTPConfig(
            url: expand(rawURL), headers: strings(json["headers"]).mapValues(expand))))
    }
    return ProactiveMCPServerConfig(
      name: name, origin: origin, transport: nil,
      unsupportedReason: "Otto could not find a command or URL for this server.")
  }

  private func strings(_ raw: Any?) -> [String: String] {
    guard let dictionary = raw as? [String: Any] else { return [:] }
    var output: [String: String] = [:]
    for (key, value) in dictionary.prefix(64) {
      if let string = value as? String {
        output[key] = string
      } else if let number = value as? NSNumber {
        output[key] = number.stringValue
      }
    }
    return output
  }

  /// `${VAR}` and `${VAR:-default}`, as Claude Code expands them.
  func expand(_ value: String) -> String {
    guard value.contains("${") else { return value }
    var output = ""
    var rest = Substring(value)
    while let start = rest.range(of: "${") {
      output += rest[..<start.lowerBound]
      guard let end = rest[start.upperBound...].firstIndex(of: "}") else {
        output += rest[start.lowerBound...]
        return output
      }
      let expression = String(rest[start.upperBound..<end])
      let parts = expression.components(separatedBy: ":-")
      output += environment[parts[0]] ?? (parts.count > 1 ? parts[1] : "")
      rest = rest[rest.index(after: end)...]
    }
    return output + rest
  }

  // TOML (Codex)

  func servers(inTOML url: URL) -> [ProactiveMCPServerConfig] {
    guard let data = load(url) else { return [] }
    let tables = MiniTOML.tables(String(decoding: data, as: UTF8.self))
    var names: [String] = []
    for path in tables.keys.sorted(by: { $0.joined(separator: ".") < $1.joined(separator: ".") })
    where path.count >= 2 && path[0] == "mcp_servers" {
      if !names.contains(path[1]) { names.append(path[1]) }
    }
    return names.compactMap { name in
      var config = tables[["mcp_servers", name]] ?? [:]
      if let env = tables[["mcp_servers", name, "env"]] { config["env"] = env }
      if let headers = tables[["mcp_servers", name, "http_headers"]] {
        config["headers"] = headers
      }
      if config["headers"] == nil, let headers = config["http_headers"] {
        config["headers"] = headers
      }
      if let variable = config["bearer_token_env_var"] as? String, let token = environment[variable]
      {
        var headers = config["headers"] as? [String: Any] ?? [:]
        headers["Authorization"] = "Bearer \(token)"
        config["headers"] = headers
      }
      return server(name: name, json: config, origin: .codex)
    }
  }
}

/// Just enough TOML for Codex's `[mcp_servers.*]` tables: dotted (and quoted) table headers,
/// strings, arrays (also across lines), inline tables, booleans and numbers.
enum MiniTOML {
  static func tables(_ text: String) -> [[String]: [String: Any]] {
    var tables: [[String]: [String: Any]] = [:]
    var current: [String] = []
    var pending = ""
    for rawLine in text.components(separatedBy: .newlines) {
      let line = stripComment(rawLine).trimmingCharacters(in: .whitespaces)
      if pending.isEmpty, line.hasPrefix("["), !line.hasPrefix("[[") {
        if let close = line.lastIndex(of: "]") {
          current = keyPath(String(line[line.index(after: line.startIndex)..<close]))
          if tables[current] == nil { tables[current] = [:] }
        }
        continue
      }
      guard !line.isEmpty || !pending.isEmpty else { continue }
      pending += (pending.isEmpty ? "" : " ") + line
      guard isBalanced(pending) else { continue }
      defer { pending = "" }
      guard let equals = indexOfEquals(pending) else { continue }
      let key = keyPath(String(pending[..<equals]))
      var scanner = Scanner(Array(pending[pending.index(after: equals)...]))
      guard let value = scanner.value(), let last = key.last else { continue }
      let table = current + key.dropLast()
      tables[table, default: [:]][last] = value
    }
    return tables
  }

  private static func stripComment(_ line: String) -> String {
    var inString: Character?
    var escaped = false
    for (offset, character) in line.enumerated() {
      if let quote = inString {
        if escaped {
          escaped = false
        } else if character == "\\" && quote == "\"" {
          escaped = true
        } else if character == quote {
          inString = nil
        }
      } else if character == "\"" || character == "'" {
        inString = character
      } else if character == "#" {
        return String(line.prefix(offset))
      }
    }
    return line
  }

  private static func isBalanced(_ text: String) -> Bool {
    var depth = 0
    var inString: Character?
    var escaped = false
    for character in text {
      if let quote = inString {
        if escaped {
          escaped = false
        } else if character == "\\" && quote == "\"" {
          escaped = true
        } else if character == quote {
          inString = nil
        }
        continue
      }
      switch character {
      case "\"", "'": inString = character
      case "[", "{": depth += 1
      case "]", "}": depth -= 1
      default: break
      }
    }
    return depth <= 0 && inString == nil
  }

  private static func indexOfEquals(_ text: String) -> String.Index? {
    var inString: Character?
    for index in text.indices {
      let character = text[index]
      if let quote = inString {
        if character == quote { inString = nil }
      } else if character == "\"" || character == "'" {
        inString = character
      } else if character == "=" {
        return index
      }
    }
    return nil
  }

  /// `mcp_servers."my server".env` → ["mcp_servers", "my server", "env"].
  static func keyPath(_ raw: String) -> [String] {
    var parts: [String] = []
    var current = ""
    var inString: Character?
    for character in raw {
      if let quote = inString {
        if character == quote { inString = nil } else { current.append(character) }
      } else if character == "\"" || character == "'" {
        inString = character
      } else if character == "." {
        parts.append(current.trimmingCharacters(in: .whitespaces))
        current = ""
      } else {
        current.append(character)
      }
    }
    parts.append(current.trimmingCharacters(in: .whitespaces))
    return parts.filter { !$0.isEmpty }
  }

  struct Scanner {
    var characters: [Character]
    var index = 0

    init(_ characters: [Character]) { self.characters = characters }

    mutating func skipSpace() {
      while index < characters.count, characters[index].isWhitespace || characters[index] == "," {
        index += 1
      }
    }

    mutating func value(depth: Int = 0) -> Any? {
      guard depth < 16 else { return nil }
      skipSpace()
      guard index < characters.count else { return nil }
      switch characters[index] {
      case "\"", "'":
        return string()
      case "[":
        index += 1
        var array: [Any] = []
        while true {
          skipSpace()
          guard index < characters.count else { return array }
          if characters[index] == "]" {
            index += 1
            return array
          }
          guard let element = value(depth: depth + 1) else { return array }
          array.append(element)
        }
      case "{":
        index += 1
        var table: [String: Any] = [:]
        while true {
          skipSpace()
          guard index < characters.count else { return table }
          if characters[index] == "}" {
            index += 1
            return table
          }
          var key = ""
          if characters[index] == "\"" || characters[index] == "'" {
            key = string() ?? ""
          } else {
            while index < characters.count, characters[index] != "=",
              !characters[index].isWhitespace
            {
              key.append(characters[index])
              index += 1
            }
          }
          skipSpace()
          guard index < characters.count, characters[index] == "=" else { return table }
          index += 1
          guard let element = value(depth: depth + 1) else { return table }
          table[key] = element
        }
      default:
        var token = ""
        while index < characters.count, !",]}".contains(characters[index]),
          !characters[index].isWhitespace
        {
          token.append(characters[index])
          index += 1
        }
        if token == "true" { return true }
        if token == "false" { return false }
        if let number = Int(token) { return number }
        if let number = Double(token) { return number }
        return token.isEmpty ? nil : token
      }
    }

    mutating func string() -> String? {
      let quote = characters[index]
      index += 1
      var output = ""
      while index < characters.count {
        let character = characters[index]
        index += 1
        if character == quote { return output }
        if character == "\\", quote == "\"", index < characters.count {
          let escaped = characters[index]
          index += 1
          switch escaped {
          case "n": output.append("\n")
          case "t": output.append("\t")
          case "\"": output.append("\"")
          case "\\": output.append("\\")
          default: output.append(escaped)
          }
        } else {
          output.append(character)
        }
      }
      return output
    }
  }
}

// MARK: - Items from a tool result

/// Turns what a read-only MCP tool returned (structured content, JSON text or plain lines)
/// into items to hash and diff. All text stays untrusted; the checker fences it.
public enum ProactiveMCPItemExtractor {
  public static let maxItems = 100

  static let collectionKeys = [
    "messages", "items", "results", "data", "issues", "notifications", "threads", "events",
    "records", "entries", "posts", "comments", "tasks", "pages", "conversations",
  ]
  static let idKeys = [
    "id", "message_id", "messageId", "uuid", "key", "identifier", "number", "ts", "guid",
  ]
  static let textKeys = [
    "content", "text", "body", "message", "snippet", "summary", "description", "preview",
  ]
  static let titleKeys = ["title", "subject", "name", "headline"]
  static let authorKeys = [
    "author", "from", "sender", "user", "username", "user_name", "author_name", "creator",
  ]
  static let channelKeys = [
    "channel", "channel_name", "channelName", "channel_id", "channelId", "room", "conversation",
  ]
  static let urlKeys = ["url", "permalink", "link", "html_url", "web_url", "webUrl"]
  static let dateKeys = [
    "updated_at", "updatedAt", "edited_timestamp", "timestamp", "created_at", "createdAt",
    "date", "ts",
  ]

  public static func items(
    from result: ProactiveMCPToolResult, filter: ProactiveMCPItemFilter? = nil
  ) -> [ProactiveConnectorItem] {
    var items: [ProactiveConnectorItem]
    // An empty list (`[]`, `{"ok": true, "messages": []}`) is an empty feed: no items, never
    // the envelope itself or its JSON text read as one.
    if let structured = result.structured, let records = records(in: structured) {
      items = records.map(item)
    } else if let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(result.text.utf8)),
      let records = records(in: parsed)
    {
      items = records.map(item)
    } else {
      items = result.text.split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .map { line in
          ProactiveConnectorItem(id: shortHash(line), title: String(line.prefix(160)), detail: line)
        }
    }
    if let filter { items = items.filter { matches($0, filter) } }
    return Array(items.prefix(maxItems))
  }

  static func matches(_ item: ProactiveConnectorItem, _ filter: ProactiveMCPItemFilter) -> Bool {
    if let channel = filter.channel.map(normalizedChannel), !channel.isEmpty {
      guard let itemChannel = item.channel.map(normalizedChannel), itemChannel == channel else {
        return false
      }
    }
    if let text = filter.containsText?.lowercased(), !text.isEmpty {
      guard (item.title + " " + item.detail).lowercased().contains(text) else { return false }
    }
    return true
  }

  static func normalizedChannel(_ raw: String) -> String {
    raw.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).lowercased()
  }

  /// The list of records in a payload: a top-level array of objects, or the first such array
  /// under a familiar key (or any key), a few levels deep. A lone object is one record. An
  /// empty array, top-level or under a familiar key, is an empty list (`[]`), not "no list".
  static func records(in value: JSONValue, depth: Int = 0) -> [[String: JSONValue]]? {
    guard depth < 4 else { return nil }
    switch value {
    case .array(let array):
      if array.isEmpty { return [] }
      let objects = array.compactMap { element -> [String: JSONValue]? in
        if case .object(let object) = element { return object }
        return nil
      }
      return objects.isEmpty ? nil : objects
    case .object(let object):
      var sawEmptyList = false
      for key in collectionKeys {
        guard let nested = object[key], let found = records(in: nested, depth: depth + 1) else {
          continue
        }
        if !found.isEmpty { return found }
        sawEmptyList = true
      }
      for key in object.keys.sorted() {
        guard let nested = object[key] else { continue }
        // A record's own empty field (`"reactions": []`) does not make it an empty list.
        if case .array = nested, let found = records(in: nested, depth: depth + 1), !found.isEmpty {
          return found
        }
      }
      // An envelope around an empty list; a record with an empty list field stays a record.
      if sawEmptyList, firstString(object, idKeys + textKeys + titleKeys) == nil { return [] }
      return depth == 0 ? [object] : nil
    default:
      return nil
    }
  }

  static func item(_ record: [String: JSONValue]) -> ProactiveConnectorItem {
    let text = firstString(record, textKeys) ?? ""
    let title = firstString(record, titleKeys) ?? String(text.prefix(160))
    let id = firstString(record, idKeys) ?? shortHash(canonical(.object(record)))
    let author = authorName(record)
    let channel = channelName(record)
    var markers: [String] = []
    if let headers = record["headers"], case .object(let fields) = headers,
      fields.keys.contains(where: { $0.lowercased() == "list-unsubscribe" })
    {
      markers.append("list-unsubscribe")
    }
    if record.keys.contains(where: {
      $0.lowercased().replacingOccurrences(of: "_", with: "-") == "list-unsubscribe"
    }) {
      markers.append("list-unsubscribe")
    }
    return ProactiveConnectorItem(
      id: String(id.prefix(200)), title: String(title.prefix(300)),
      detail: String(text.prefix(2000)),
      url: firstString(record, urlKeys), updatedAt: firstString(record, dateKeys), author: author,
      channel: channel, isBot: isBot(record), markers: markers)
  }

  static func firstString(_ record: [String: JSONValue], _ keys: [String]) -> String? {
    for key in keys {
      switch record[key] {
      case .string(let value) where !value.isEmpty: return value
      case .number(let value):
        return value.rounded() == value && abs(value) < 1e15 ? String(Int(value)) : String(value)
      default: continue
      }
    }
    return nil
  }

  static func authorName(_ record: [String: JSONValue]) -> String? {
    for key in authorKeys {
      switch record[key] {
      case .string(let value) where !value.isEmpty:
        return value
      case .object(let object):
        if let name = firstString(
          object, ["username", "name", "global_name", "display_name", "email", "login"])
        {
          return name
        }
      default:
        continue
      }
    }
    return nil
  }

  static func channelName(_ record: [String: JSONValue]) -> String? {
    for key in channelKeys {
      switch record[key] {
      case .string(let value) where !value.isEmpty: return value
      case .number(let value): return String(Int(value))
      case .object(let object):
        if let name = firstString(object, ["name", "id"]) { return name }
      default: continue
      }
    }
    return nil
  }

  /// Discord `author.bot`, Slack `bot_id`/`subtype: bot_message`, webhooks, GitHub `[bot]`.
  static func isBot(_ record: [String: JSONValue]) -> Bool {
    func truthy(_ value: JSONValue?) -> Bool {
      if case .bool(true) = value { return true }
      return false
    }
    func present(_ value: JSONValue?) -> Bool {
      switch value {
      case nil, .null: return false
      case .string(let string): return !string.isEmpty
      default: return true
      }
    }
    if truthy(record["bot"]) || truthy(record["is_bot"]) || truthy(record["isBot"]) { return true }
    if present(record["webhook_id"]) || present(record["bot_id"]) { return true }
    if case .string("bot_message") = record["subtype"] { return true }
    for key in authorKeys {
      if case .object(let author) = record[key],
        truthy(author["bot"]) || truthy(author["is_bot"]) || truthy(author["isBot"])
      {
        return true
      }
    }
    return authorName(record)?.lowercased().contains("[bot]") == true
  }

  static func canonical(_ value: JSONValue) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
  }

  static func shortHash(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
  }
}
