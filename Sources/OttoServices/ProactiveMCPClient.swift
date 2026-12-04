import Darwin
import Foundation
import OttoModels
import OttoTools

// Proactive Engine v2.1: a small in-process MCP client that can only read.
//
// Otto launches (stdio) or posts to (Streamable HTTP) an MCP server the person already
// configured, performs the JSON-RPC handshake, lists its tools and calls one read-only tool.
// Every call is checked twice before it leaves Otto: by name (`ProactiveReadOnlyToolPolicy`) and
// by the server's own annotations (`readOnlyHint`, `destructiveHint`). Nothing here can send,
// post, change or delete anything.

// MARK: - Transport configuration

/// How to launch a local MCP server. Environment values may be credentials: they live in memory
/// only and are never persisted, logged or summarised.
public struct ProactiveMCPStdioConfig: Sendable, Equatable {
  public var command: String
  public var arguments: [String]
  public var environment: [String: String]
  public var workingDirectory: String?

  public init(
    command: String, arguments: [String] = [], environment: [String: String] = [:],
    workingDirectory: String? = nil
  ) {
    self.command = command
    self.arguments = arguments
    self.environment = environment
    self.workingDirectory = workingDirectory
  }
}

/// How to reach a remote (Streamable HTTP) MCP server. Header values may be credentials.
public struct ProactiveMCPHTTPConfig: Sendable, Equatable {
  public var url: String
  public var headers: [String: String]
  /// Plain `http://` is refused unless the host is loopback or this is set explicitly.
  public var allowInsecureHTTP: Bool

  public init(url: String, headers: [String: String] = [:], allowInsecureHTTP: Bool = false) {
    self.url = url
    self.headers = headers
    self.allowInsecureHTTP = allowInsecureHTTP
  }
}

/// Deliberately not `Codable`: a transport can carry credentials, so it is resolved from the
/// person's own configuration at poll time and never written anywhere.
public enum ProactiveMCPTransport: Sendable, Equatable {
  case stdio(ProactiveMCPStdioConfig)
  case http(ProactiveMCPHTTPConfig)

  public var kindName: String {
    switch self {
    case .stdio: "stdio"
    case .http: "http"
    }
  }
}

// MARK: - Errors, tools and results

public enum ProactiveMCPError: Error, LocalizedError, Equatable, Sendable {
  /// The tool could change something, so Otto refused to call it.
  case mutatingToolBlocked(String)
  case unknownTool(String)
  case missingArguments(tool: String, names: [String])
  case timedOut(String)
  case insecureURL(String)
  case launchFailed(String)
  case transport(String)
  case protocolError(String)
  case server(code: Int, message: String)
  case responseTooLarge
  /// The tool answered without `isError`, but what it said is a failure (`{"ok": false}`, a
  /// top-level `error`, GraphQL `errors` without `data`). `message` is already plain English
  /// for the Watching popover: no raw payload, code or credential ever reaches it.
  case toolReturnedError(message: String)

  public var errorDescription: String? {
    switch self {
    case .mutatingToolBlocked(let name):
      "Otto only watches with read-only tools; \(ProactiveSanitizer.clean(name, limit: 60)) could change something, so Otto refused to call it."
    case .unknownTool(let name):
      "The MCP server has no tool called \(ProactiveSanitizer.clean(name, limit: 60))."
    case .missingArguments(let tool, let names):
      "\(ProactiveSanitizer.clean(tool, limit: 60)) needs \(names.map { ProactiveSanitizer.clean($0, limit: 40) }.joined(separator: ", "))."
    case .timedOut(let method):
      "The MCP server did not answer \(ProactiveSanitizer.clean(method, limit: 40)) in time."
    case .insecureURL(let reason): reason
    case .launchFailed(let reason): "The MCP server could not be started: \(reason)"
    case .transport(let reason): "The MCP connection failed: \(reason)"
    case .protocolError(let reason):
      "The MCP server answered in a way Otto could not read: \(reason)"
    case .server(let code, let message):
      "The MCP server returned an error (\(code)): \(ProactiveSanitizer.clean(message, limit: 160))"
    case .responseTooLarge: "The MCP server's answer was too large for Otto to read safely."
    case .toolReturnedError(let message): message
    }
  }
}

// MARK: - Error payloads

/// Spots a tool result that is really a failure, whatever its `isError` flag says, and words it
/// for people. Slack answers `{"ok": false, "error": "account_inactive"}`, many REST wrappers a
/// top-level `error`, GraphQL `{"errors": [...]}` with no `data`. Read as items, such a payload
/// would look like an empty (or one-item) feed and silently overwrite the watcher's baseline.
public enum ProactiveMCPErrorPayload {
  public enum Kind: String, Sendable, Equatable {
    /// Signed out, expired, revoked or deactivated: the person has to reconnect.
    case auth
    /// The service is throttling Otto.
    case rateLimited
    /// Some other failure.
    case other
  }

  /// Words that mean the sign-in no longer works.
  static let authMarkers = [
    "account_inactive", "invalid_auth", "token_revoked", "token_expired", "not_authed",
    "not_authenticated", "unauthenticated", "unauthorized", "unauthorised", "invalid_token",
    "invalid_grant", "auth_expired", "expired", "revoked", "forbidden", "401", "403",
    "inactive", "deactivated", "sign in", "sign-in", "log in again", "reauth",
  ]
  static let rateMarkers = [
    "ratelimited", "rate_limited", "rate limit", "rate-limit", "429", "too many requests",
  ]

  /// The failure a result carries, or nil when it is an ordinary (possibly empty) answer.
  public static func failure(in result: ProactiveMCPToolResult) -> Kind? {
    if result.isError {
      return classify(
        result.text + " " + (result.structured.map(ProactiveMCPItemExtractor.canonical) ?? ""))
    }
    if let structured = result.structured, let kind = failure(in: structured) { return kind }
    let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.first == "{",
      let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(trimmed.utf8))
    else { return nil }
    return failure(in: parsed)
  }

  /// A top-level JSON object that reports a failure.
  public static func failure(in value: JSONValue) -> Kind? {
    guard case .object(let object) = value else { return nil }
    // Slack style: an explicit `ok: false` is a failure even when other keys are present.
    if case .bool(false) = object["ok"] {
      return classify(reasonText(object["error"]) + " " + reasonText(object["message"]))
    }
    // GraphQL: `errors` and no usable `data`.
    if case .array(let errors) = object["errors"], !errors.isEmpty {
      switch object["data"] {
      case nil, .null?:
        return classify(errors.prefix(3).map(reasonText).joined(separator: " "))
      default:
        break
      }
    }
    // A top-level `error` with nothing worth reading next to it.
    if let error = object["error"], !reasonText(error).isEmpty, !hasRecords(object) {
      return classify(reasonText(error) + " " + reasonText(object["message"]))
    }
    return nil
  }

  /// Plain English for the Watching popover: names the source, never quotes the payload.
  public static func message(_ kind: Kind, source: String?) -> String {
    let name = source.map { ProactiveSanitizer.clean($0, limit: 40) }.flatMap {
      $0.isEmpty ? nil : $0
    }
    switch kind {
    case .auth:
      return "\(name ?? "This connection")\(authSuffix)"
    case .rateLimited:
      return "\(name ?? "This connection")\(rateSuffix)"
    case .other:
      return "\(name ?? "This connection")\(otherSuffix)"
    }
  }

  static let authSuffix = " sign-in expired or inactive — reconnect it to keep watching."
  static let rateSuffix = " is busy and asked Otto to slow down. Otto will try again later."
  static let otherSuffix = " returned an error instead of new items. Otto will try again."

  /// True for a line `message(_:source:)` wrote, so the popover can show it as is.
  public static func isPlainMessage(_ text: String) -> Bool {
    [authSuffix, rateSuffix, otherSuffix].contains { text.hasSuffix($0) }
  }

  static func classify(_ raw: String) -> Kind {
    let text = raw.lowercased()
    if rateMarkers.contains(where: text.contains) { return .rateLimited }
    if authMarkers.contains(where: text.contains) { return .auth }
    return .other
  }

  /// A short reason from a string, or an object's `message`/`code`/`error`/`type`.
  static func reasonText(_ value: JSONValue?) -> String {
    switch value {
    case .string(let string)?:
      return String(string.prefix(200))
    case .number(let number)?:
      return String(Int(number))
    case .object(let object)?:
      return ["message", "code", "error", "type", "status", "reason"]
        .compactMap { key -> String? in
          switch object[key] {
          case .string(let string)?: return String(string.prefix(200))
          case .number(let number)?: return String(Int(number))
          case .object?: return reasonText(object[key])
          default: return nil
          }
        }.joined(separator: " ")
    case .bool(true)?:
      return "error"
    default:
      return ""
    }
  }

  /// Whether an object also carries a non-empty list of records next to its `error`.
  static func hasRecords(_ object: [String: JSONValue]) -> Bool {
    object.contains { key, value in
      guard key != "error", key != "errors", case .array(let array) = value else { return false }
      return !array.isEmpty
    }
  }
}

/// One tool from `tools/list`.
public struct ProactiveMCPTool: Codable, Sendable, Equatable, Identifiable {
  public var name: String
  public var title: String?
  public var description: String?
  /// Argument names the input schema marks as required.
  public var requiredArguments: [String]
  /// Argument name → JSON Schema type (`string`, `integer`, `number`, `boolean`, …).
  public var argumentTypes: [String: String]
  /// Argument name → allowed values, when the schema lists an `enum` (also an array's items).
  public var argumentEnums: [String: [String]]
  /// Argument name → the schema's `default`, as a plain string.
  public var argumentDefaults: [String: String]
  /// MCP annotations, when the server sent them.
  public var readOnlyHint: Bool?
  public var destructiveHint: Bool?

  public var id: String { name }

  public init(
    name: String, title: String? = nil, description: String? = nil,
    requiredArguments: [String] = [], argumentTypes: [String: String] = [:],
    argumentEnums: [String: [String]] = [:], argumentDefaults: [String: String] = [:],
    readOnlyHint: Bool? = nil, destructiveHint: Bool? = nil
  ) {
    self.argumentEnums = argumentEnums
    self.argumentDefaults = argumentDefaults
    self.name = name
    self.title = title
    self.description = description
    self.requiredArguments = requiredArguments
    self.argumentTypes = argumentTypes
    self.readOnlyHint = readOnlyHint
    self.destructiveHint = destructiveHint
  }

  init?(json: [String: Any]) {
    guard let name = json["name"] as? String, !name.isEmpty, name.count <= 200 else { return nil }
    let schema = json["inputSchema"] as? [String: Any] ?? [:]
    let properties = schema["properties"] as? [String: Any] ?? [:]
    var types: [String: String] = [:]
    var enums: [String: [String]] = [:]
    var defaults: [String: String] = [:]
    for (key, value) in properties.prefix(64) {
      let property = value as? [String: Any]
      if let type = property?["type"] as? String {
        types[key] = type
      } else if let options = property?["type"] as? [String],
        let first = options.first(where: { $0 != "null" })
      {
        types[key] = first
      }
      let items = property?["items"] as? [String: Any]
      if let options = (property?["enum"] as? [Any]) ?? (items?["enum"] as? [Any]) {
        let strings = options.prefix(32).compactMap(Self.plain)
        if !strings.isEmpty { enums[key] = strings }
      }
      if let raw = property?["default"] {
        if let plain = Self.plain(raw) {
          defaults[key] = plain
        } else if let array = raw as? [Any] {
          let strings = array.prefix(16).compactMap(Self.plain)
          if !strings.isEmpty { defaults[key] = strings.joined(separator: ",") }
        }
      }
    }
    let annotations = json["annotations"] as? [String: Any]
    self.init(
      name: name, title: (json["title"] as? String) ?? (annotations?["title"] as? String),
      description: (json["description"] as? String).map { String($0.prefix(400)) },
      requiredArguments: ((schema["required"] as? [String]) ?? []).filter { !$0.isEmpty },
      argumentTypes: types, argumentEnums: enums, argumentDefaults: defaults,
      readOnlyHint: Self.flag(annotations?["readOnlyHint"]),
      destructiveHint: Self.flag(annotations?["destructiveHint"]))
  }

  /// A schema value as a short plain string: strings, numbers and booleans only.
  private static func plain(_ value: Any) -> String? {
    switch value {
    case let string as String:
      return string.count <= 200 ? string : nil
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
      return number.stringValue
    default:
      return nil
    }
  }

  private static func flag(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
      return nil
    }
    return number.boolValue
  }

  /// Whether Otto may call it to watch: a reading name and no annotation saying otherwise.
  public var isReadOnly: Bool { ProactiveReadOnlyToolPolicy.isAllowed(self) }
}

/// What a read-only `tools/call` returned, bounded.
public struct ProactiveMCPToolResult: Sendable, Equatable {
  /// Text content blocks joined by newlines, capped at `maxResultBytes` of UTF-8.
  public var text: String
  /// `structuredContent`, when the server sent one small enough to keep.
  public var structured: JSONValue?
  public var isError: Bool
  /// True when text or structured content was cut to stay within bounds.
  public var truncated: Bool

  public init(
    text: String, structured: JSONValue? = nil, isError: Bool = false, truncated: Bool = false
  ) {
    self.text = text
    self.structured = structured
    self.isError = isError
    self.truncated = truncated
  }

  init(json: [String: Any], limit: Int) {
    var texts: [String] = []
    for block in (json["content"] as? [[String: Any]]) ?? [] {
      if (block["type"] as? String) == "text", let text = block["text"] as? String {
        texts.append(text)
      } else if (block["type"] as? String) == "resource",
        let resource = block["resource"] as? [String: Any], let text = resource["text"] as? String
      {
        texts.append(text)
      }
    }
    let (text, cut) = Self.bounded(texts.joined(separator: "\n"), limit: limit)
    var structured: JSONValue?
    var structuredCut = false
    if let raw = json["structuredContent"], !(raw is NSNull) {
      if let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]),
        data.count <= limit
      {
        structured = ProactiveMCPJSON.value(raw)
      } else {
        structuredCut = true
      }
    }
    self.init(
      text: text, structured: structured, isError: (json["isError"] as? Bool) ?? false,
      truncated: cut || structuredCut)
  }

  /// Cuts on a character boundary so the UTF-8 size stays within `limit`.
  static func bounded(_ text: String, limit: Int) -> (String, Bool) {
    guard text.utf8.count > limit else { return (text, false) }
    var result = ""
    var size = 0
    for character in text {
      let width = character.utf8.count
      if size + width > limit { break }
      result.append(character)
      size += width
    }
    return (result, true)
  }
}

// MARK: - JSON helpers

enum ProactiveMCPJSON {
  /// Foundation JSON (`JSONSerialization` output) → `JSONValue`.
  static func value(_ any: Any, depth: Int = 0) -> JSONValue {
    guard depth < 32 else { return .null }
    switch any {
    case let dictionary as [String: Any]:
      return .object(dictionary.mapValues { value($0, depth: depth + 1) })
    case let array as [Any]:
      return .array(array.map { value($0, depth: depth + 1) })
    case let string as String:
      return .string(string)
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
      return .number(number.doubleValue)
    default:
      return .null
    }
  }

  /// JSON-RPC ids may be numbers or strings; Otto only ever sends integers.
  static func intID(_ raw: Any?) -> Int? {
    switch raw {
    case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
      return number.intValue
    case let string as String:
      return Int(string)
    default:
      return nil
    }
  }

  /// The reply in `payload` (an object or a batch array) whose id is `id`.
  static func reply(in payload: Any, id: Int) -> [String: Any]? {
    if let object = payload as? [String: Any] {
      return intID(object["id"]) == id && object["method"] == nil ? object : nil
    }
    if let batch = payload as? [Any] {
      return batch.lazy.compactMap { reply(in: $0, id: id) }.first
    }
    return nil
  }
}

// MARK: - Client

/// Opens a short-lived session per poll: launch or connect, `initialize`, `tools/list`, one
/// read-only `tools/call`, then close (killing the server's whole process group for stdio).
public struct ProactiveMCPClient: Sendable {
  public static let clientName = "otto-proactive"
  public static let clientVersion = "2.2"
  public static let protocolVersion = "2024-11-05"
  public static let defaultTimeout: TimeInterval = 10
  public static let maxToolPages = 5
  public static let maxTools = 250
  public static let defaultMaxResultBytes = 64 * 1024
  /// Largest single JSON-RPC message Otto will buffer from a server.
  public static let maxMessageBytes = 4 * 1024 * 1024

  /// Per request, not per session.
  public var timeout: TimeInterval
  public var maxResultBytes: Int
  /// Injected by tests (a `URLProtocol`-backed session); nil uses an ephemeral session.
  public var urlSession: URLSession?
  /// Caps how many sessions are open at once. Shared process-wide by default, so catalog
  /// probes and watcher polls together never start more than three servers. Nil: no cap.
  public var limiter: ProactiveConcurrencyLimiter?

  public init(
    timeout: TimeInterval = Self.defaultTimeout, maxResultBytes: Int = Self.defaultMaxResultBytes,
    urlSession: URLSession? = nil, limiter: ProactiveConcurrencyLimiter? = .sharedMCP
  ) {
    self.timeout = max(timeout, 0.1)
    self.maxResultBytes = max(maxResultBytes, 1024)
    self.urlSession = urlSession
    self.limiter = limiter
  }

  /// Holds a permit from `limiter` (waiting for one, cancellably), connects, runs `body` and
  /// always closes the session before the permit is returned.
  public func withSession<T: Sendable>(
    _ transport: ProactiveMCPTransport, _ body: (ProactiveMCPSession) async throws -> T
  ) async throws -> T {
    if let limiter { try await limiter.acquire() }
    defer { limiter?.release() }
    try Task.checkCancellation()
    let session = try await connect(transport)
    do {
      let value = try await body(session)
      await session.close()
      return value
    } catch {
      await session.close()
      throw error
    }
  }

  /// Connects and completes the `initialize` handshake. Close the session when done.
  public func connect(_ transport: ProactiveMCPTransport) async throws -> ProactiveMCPSession {
    let channel: any ProactiveMCPChannel
    switch transport {
    case .stdio(let config):
      channel = try ProactiveMCPStdioChannel.launch(config, maxMessageBytes: Self.maxMessageBytes)
    case .http(let config):
      let url = try ProactiveMCPHTTPChannel.validate(
        config.url, allowInsecure: config.allowInsecureHTTP)
      channel = ProactiveMCPHTTPChannel(
        url: url, headers: config.headers, session: urlSession ?? Self.ephemeralSession(timeout),
        maxMessageBytes: Self.maxMessageBytes)
    }
    let session = ProactiveMCPSession(
      channel: channel, timeout: timeout, maxResultBytes: maxResultBytes)
    do {
      try await session.initialize()
    } catch {
      await session.close()
      throw error
    }
    return session
  }

  public func listTools(_ transport: ProactiveMCPTransport) async throws -> [ProactiveMCPTool] {
    try await withSession(transport) { try await $0.listTools() }
  }

  /// Calls one read-only tool. A tool whose name could change something is refused before
  /// anything is launched; one the server annotates as destructive is refused after listing.
  public func callReadOnlyTool(
    _ transport: ProactiveMCPTransport, name: String, arguments: [String: String] = [:]
  ) async throws -> ProactiveMCPToolResult {
    try ProactiveMCPSession.checkName(name)
    return try await withSession(transport) { try await $0.callTool(name, arguments: arguments) }
  }

  static func ephemeralSession(_ timeout: TimeInterval) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = timeout
    configuration.timeoutIntervalForResource = max(timeout * 2, 10)
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    return URLSession(configuration: configuration)
  }
}

// MARK: - Session

/// One initialized MCP connection. Every `callTool` re-checks the read-only policy against the
/// tool's name and its listed annotations, so no path through Otto executes a changing tool.
public actor ProactiveMCPSession {
  private let channel: any ProactiveMCPChannel
  private let timeout: TimeInterval
  private let maxResultBytes: Int
  private var nextID = 0
  private var tools: [ProactiveMCPTool]?
  private var closed = false
  public private(set) var negotiatedProtocolVersion: String?
  public private(set) var serverName: String?

  init(channel: any ProactiveMCPChannel, timeout: TimeInterval, maxResultBytes: Int) {
    self.channel = channel
    self.timeout = timeout
    self.maxResultBytes = maxResultBytes
  }

  static func checkName(_ name: String) throws {
    guard ProactiveReadOnlyToolPolicy.isAllowed(name) else {
      throw ProactiveMCPError.mutatingToolBlocked(String(name.prefix(120)))
    }
  }

  func initialize() async throws {
    let result = try await request(
      "initialize",
      params: [
        "protocolVersion": ProactiveMCPClient.protocolVersion,
        "capabilities": [String: Any](),
        "clientInfo": [
          "name": ProactiveMCPClient.clientName, "version": ProactiveMCPClient.clientVersion,
        ],
      ])
    let version = (result["protocolVersion"] as? String).flatMap {
      $0.isEmpty || $0.count > 32 ? nil : $0
    }
    negotiatedProtocolVersion = version ?? ProactiveMCPClient.protocolVersion
    serverName = ((result["serverInfo"] as? [String: Any])?["name"] as? String).map {
      ProactiveSanitizer.clean($0, limit: 60)
    }
    await channel.setProtocolVersion(
      negotiatedProtocolVersion ?? ProactiveMCPClient.protocolVersion)
    try await notify("notifications/initialized")
  }

  /// `tools/list`, following `nextCursor` for at most 5 pages and 250 tools.
  public func listTools() async throws -> [ProactiveMCPTool] {
    if let tools { return tools }
    var listed: [ProactiveMCPTool] = []
    var cursor: String?
    var pages = 0
    repeat {
      var params: [String: Any] = [:]
      if let cursor { params["cursor"] = cursor }
      let result = try await request("tools/list", params: params)
      pages += 1
      for raw in (result["tools"] as? [[String: Any]]) ?? [] {
        guard listed.count < ProactiveMCPClient.maxTools else { break }
        if let tool = ProactiveMCPTool(json: raw), !listed.contains(where: { $0.name == tool.name })
        {
          listed.append(tool)
        }
      }
      cursor = (result["nextCursor"] as? String).flatMap { $0.isEmpty || $0 == cursor ? nil : $0 }
    } while cursor != nil && pages < ProactiveMCPClient.maxToolPages
      && listed.count < ProactiveMCPClient.maxTools
    tools = listed
    return listed
  }

  /// Calls a tool after checking its name, its annotations and its required arguments.
  public func callTool(_ name: String, arguments: [String: String] = [:]) async throws
    -> ProactiveMCPToolResult
  {
    try Self.checkName(name)
    let listed = try await listTools()
    guard let tool = listed.first(where: { $0.name == name }) else {
      throw ProactiveMCPError.unknownTool(String(name.prefix(120)))
    }
    guard ProactiveReadOnlyToolPolicy.isAllowed(tool) else {
      throw ProactiveMCPError.mutatingToolBlocked(tool.name)
    }
    let missing = tool.requiredArguments.filter { (arguments[$0] ?? "").isEmpty }
    guard missing.isEmpty else {
      throw ProactiveMCPError.missingArguments(tool: tool.name, names: missing)
    }
    let result = try await request(
      "tools/call",
      params: ["name": tool.name, "arguments": Self.typed(arguments, for: tool)])
    return ProactiveMCPToolResult(json: result, limit: maxResultBytes)
  }

  public func close() async {
    guard !closed else { return }
    closed = true
    await channel.close()
  }

  /// String arguments converted to the types the tool's input schema asks for.
  static func typed(_ arguments: [String: String], for tool: ProactiveMCPTool) -> [String: Any] {
    var typed: [String: Any] = [:]
    for (key, value) in arguments.prefix(32) {
      let bounded = String(value.prefix(1024))
      switch tool.argumentTypes[key] {
      case "integer":
        typed[key] = Int(bounded) ?? bounded
      case "number":
        typed[key] = Double(bounded) ?? bounded
      case "boolean":
        typed[key] = ["true", "1", "yes"].contains(bounded.lowercased())
      case "array":
        typed[key] = bounded.split(separator: ",").map {
          $0.trimmingCharacters(in: .whitespaces)
        }
      case "object":
        typed[key] =
          (try? JSONSerialization.jsonObject(with: Data(bounded.utf8))) as? [String: Any]
          ?? [String: Any]()
      default:
        typed[key] = bounded
      }
    }
    return typed
  }

  private func request(_ method: String, params: [String: Any]) async throws -> [String: Any] {
    guard !closed else { throw ProactiveMCPError.transport("The session is closed.") }
    nextID += 1
    let id = nextID
    let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    let data = try JSONSerialization.data(withJSONObject: message)
    guard
      let reply = try await channel.send(data, responseID: id, method: method, timeout: timeout)
    else { throw ProactiveMCPError.protocolError("no reply to \(method)") }
    guard let payload = try? JSONSerialization.jsonObject(with: reply),
      let object = ProactiveMCPJSON.reply(in: payload, id: id)
    else { throw ProactiveMCPError.protocolError("an unreadable reply to \(method)") }
    if let error = object["error"] as? [String: Any] {
      throw ProactiveMCPError.server(
        code: (error["code"] as? NSNumber)?.intValue ?? 0,
        message: (error["message"] as? String) ?? "unknown error")
    }
    guard let result = object["result"] as? [String: Any] else {
      throw ProactiveMCPError.protocolError("\(method) returned no result")
    }
    return result
  }

  private func notify(_ method: String) async throws {
    let message: [String: Any] = ["jsonrpc": "2.0", "method": method]
    let data = try JSONSerialization.data(withJSONObject: message)
    _ = try await channel.send(data, responseID: nil, method: method, timeout: timeout)
  }
}

// MARK: - Channels

protocol ProactiveMCPChannel: Sendable {
  /// Sends one JSON-RPC message. With a `responseID`, waits at most `timeout` for the reply
  /// carrying that id and returns its raw JSON.
  func send(_ message: Data, responseID: Int?, method: String, timeout: TimeInterval) async throws
    -> Data?
  func setProtocolVersion(_ version: String) async
  func close() async
}

/// A local server on stdin/stdout. It runs in its own process group, so closing (or a
/// timeout) kills the server and anything it started: no orphans survive.
final class ProactiveMCPStdioChannel: ProactiveMCPChannel, @unchecked Sendable {
  private let lock = NSLock()
  private let writeLock = NSLock()
  let pid: pid_t
  private let input: Int32
  private let output: Int32
  private let maxMessageBytes: Int
  private var buffer: [UInt8] = []
  private var waiting: [Int: CheckedContinuation<Data, Error>] = [:]
  private var failure: ProactiveMCPError?
  private var contentLengthFraming = false
  private var terminated = false

  private init(pid: pid_t, input: Int32, output: Int32, maxMessageBytes: Int) {
    self.pid = pid
    self.input = input
    self.output = output
    self.maxMessageBytes = maxMessageBytes
  }

  deinit {
    terminateAndReap()
  }

  /// Only what a server needs to run, plus the configured variables. Otto's own environment
  /// (provider keys, Otto tokens) is not inherited.
  static func environment(for config: ProactiveMCPStdioConfig) -> [String: String] {
    let inherited = ProcessInfo.processInfo.environment
    var environment: [String: String] = [:]
    for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "SHELL", "TERM"] {
      if let value = inherited[key] { environment[key] = value }
    }
    environment["PATH"] =
      "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
      + (inherited["PATH"].map { ":" + $0 } ?? "")
    for (key, value) in config.environment where !key.isEmpty && !key.contains("=") {
      environment[key] = value
    }
    return environment
  }

  static func launch(_ config: ProactiveMCPStdioConfig, maxMessageBytes: Int) throws
    -> ProactiveMCPStdioChannel
  {
    let command = config.command.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !command.isEmpty, !command.hasPrefix("-"), !command.contains("=") else {
      throw ProactiveMCPError.launchFailed("no usable command is configured")
    }
    let label = ProactiveSanitizer.clean(URL(fileURLWithPath: command).lastPathComponent, limit: 40)
    // A bare command is looked up on PATH through env; a path runs as is.
    let argv = (command.contains("/") ? [command] : ["/usr/bin/env", command]) + config.arguments
    let executable = argv[0]
    var inPipe: [Int32] = [-1, -1]
    var outPipe: [Int32] = [-1, -1]
    guard pipe(&inPipe) == 0 else { throw ProactiveMCPError.launchFailed("no pipe") }
    guard pipe(&outPipe) == 0 else {
      Darwin.close(inPipe[0])
      Darwin.close(inPipe[1])
      throw ProactiveMCPError.launchFailed("no pipe")
    }
    for fd in inPipe + outPipe { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    _ = fcntl(inPipe[1], F_SETNOSIGPIPE, 1)

    var cArguments = argv.map { strdup($0) } + [nil]
    var cEnvironment = environment(for: config).map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
      for pointer in cArguments { free(pointer) }
      for pointer in cEnvironment { free(pointer) }
    }
    var attributes: posix_spawnattr_t?
    var actions: posix_spawn_file_actions_t?
    posix_spawnattr_init(&attributes)
    posix_spawn_file_actions_init(&actions)
    defer {
      posix_spawnattr_destroy(&attributes)
      posix_spawn_file_actions_destroy(&actions)
    }
    // Its own process group (so the whole tree can be killed) and no inherited descriptors.
    posix_spawnattr_setflags(
      &attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attributes, 0)
    posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
    posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
    // Server logs can carry credentials; Otto never reads or keeps them.
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    if let directory = config.workingDirectory, !directory.isEmpty {
      var isDirectory: ObjCBool = false
      if FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
        isDirectory.boolValue
      {
        posix_spawn_file_actions_addchdir_np(&actions, directory)
      }
    }
    var pid: pid_t = 0
    let status = cArguments.withUnsafeMutableBufferPointer { arguments in
      cEnvironment.withUnsafeMutableBufferPointer { environment in
        posix_spawn(
          &pid, executable, &actions, &attributes, arguments.baseAddress!, environment.baseAddress!)
      }
    }
    Darwin.close(inPipe[0])
    Darwin.close(outPipe[1])
    guard status == 0 else {
      Darwin.close(inPipe[1])
      Darwin.close(outPipe[0])
      throw ProactiveMCPError.launchFailed("\(label) could not be launched")
    }
    let channel = ProactiveMCPStdioChannel(
      pid: pid, input: inPipe[1], output: outPipe[0], maxMessageBytes: maxMessageBytes)
    channel.startReading()
    return channel
  }

  private func startReading() {
    let thread = Thread { [self] in
      var chunk = [UInt8](repeating: 0, count: 65_536)
      while true {
        let count = chunk.withUnsafeMutableBytes { read(output, $0.baseAddress, $0.count) }
        if count > 0 {
          consume(chunk[0..<count])
        } else if count < 0, errno == EINTR {
          continue
        } else {
          break
        }
      }
      Darwin.close(output)
      fail(.transport("the server closed its connection"))
    }
    thread.name = "otto.proactive.mcp.stdio"
    thread.start()
  }

  private func consume(_ bytes: ArraySlice<UInt8>) {
    var frames: [Data] = []
    var overflow = false
    lock.withLock {
      buffer.append(contentsOf: bytes)
      while let frame = nextFrame() { frames.append(frame) }
      if buffer.count > maxMessageBytes { overflow = true }
    }
    for frame in frames { handle(frame) }
    if overflow {
      fail(.responseTooLarge)
      DispatchQueue.global().async { [self] in terminateAndReap() }
    }
  }

  /// One message from the buffer: newline-delimited JSON, or `Content-Length` framed.
  /// Called with `lock` held.
  private func nextFrame() -> Data? {
    while let first = buffer.first, first == 0x0A || first == 0x0D || first == 0x20 || first == 0x09
    {
      buffer.removeFirst()
    }
    guard !buffer.isEmpty else { return nil }
    let prefix = "content-length:"
    if buffer.count >= prefix.utf8.count,
      String(decoding: buffer.prefix(prefix.utf8.count), as: UTF8.self).lowercased() == prefix
    {
      guard
        let headerEnd = Self.find([0x0D, 0x0A, 0x0D, 0x0A], in: buffer).map({ $0 + 4 })
          ?? Self.find([0x0A, 0x0A], in: buffer).map({ $0 + 2 })
      else { return nil }
      let header = String(decoding: buffer[0..<headerEnd], as: UTF8.self)
      let lengthLine = header.split(whereSeparator: \.isNewline).first {
        $0.lowercased().hasPrefix(prefix)
      }
      guard
        let length = lengthLine.flatMap({
          Int($0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces))
        }), length >= 0, length <= maxMessageBytes
      else {
        buffer.removeAll()
        return nil
      }
      guard buffer.count - headerEnd >= length else { return nil }
      contentLengthFraming = true
      let frame = Data(buffer[headerEnd..<(headerEnd + length)])
      buffer.removeFirst(headerEnd + length)
      return frame
    }
    guard let newline = buffer.firstIndex(of: 0x0A) else { return nil }
    let frame = Data(buffer[0..<newline])
    buffer.removeFirst(newline + 1)
    return frame
  }

  private static func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
    guard haystack.count >= needle.count else { return nil }
    for start in 0...(haystack.count - needle.count)
    where haystack[start..<(start + needle.count)].elementsEqual(needle) {
      return start
    }
    return nil
  }

  private func handle(_ frame: Data) {
    // Servers sometimes print logs on stdout; anything that is not JSON-RPC is ignored.
    guard let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
      return
    }
    if let method = object["method"] as? String {
      // A request from the server: answer pings, refuse everything else (Otto offers no
      // sampling, roots or elicitation).
      if let rawID = object["id"], !(rawID is NSNull) {
        var reply: [String: Any] = ["jsonrpc": "2.0", "id": rawID]
        if method == "ping" {
          reply["result"] = [String: Any]()
        } else {
          reply["error"] = ["code": -32601, "message": "Otto does not support \(method)"]
        }
        if let data = try? JSONSerialization.data(withJSONObject: reply) { try? write(data) }
      }
      return
    }
    guard let id = ProactiveMCPJSON.intID(object["id"]) else { return }
    let waiter = lock.withLock { waiting.removeValue(forKey: id) }
    waiter?.resume(returning: frame)
  }

  private func write(_ message: Data) throws {
    let framed = lock.withLock { contentLengthFraming }
    var payload = Data()
    if framed {
      payload.append(Data("Content-Length: \(message.count)\r\n\r\n".utf8))
      payload.append(message)
    } else {
      payload.append(message)
      payload.append(0x0A)
    }
    try writeLock.withLock {
      try payload.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
          let written = Darwin.write(input, base + offset, raw.count - offset)
          if written < 0 {
            if errno == EINTR { continue }
            throw ProactiveMCPError.transport("the server stopped reading")
          }
          offset += written
        }
      }
    }
  }

  func send(_ message: Data, responseID: Int?, method: String, timeout: TimeInterval) async throws
    -> Data?
  {
    if let failure = lock.withLock({ failure }) { throw failure }
    guard let id = responseID else {
      try write(message)
      return nil
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Data, Error>) in
        let early: ProactiveMCPError? = lock.withLock {
          if let failure { return failure }
          waiting[id] = continuation
          return nil
        }
        if let early {
          continuation.resume(throwing: early)
          return
        }
        do {
          try write(message)
        } catch {
          if let waiter = lock.withLock({ waiting.removeValue(forKey: id) }) {
            waiter.resume(throwing: error)
          }
          return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
          self?.expire(id, method: method)
        }
      }
    } onCancel: { [weak self] in
      guard let self else { return }
      fail(.transport("cancelled"))
      DispatchQueue.global().async { self.terminateAndReap() }
    }
  }

  /// A request ran out of time: fail it and kill the server, whose state is now unknown.
  private func expire(_ id: Int, method: String) {
    guard let waiter = lock.withLock({ waiting.removeValue(forKey: id) }) else { return }
    waiter.resume(throwing: ProactiveMCPError.timedOut(method))
    fail(.timedOut(method))
    terminateAndReap()
  }

  private func fail(_ error: ProactiveMCPError) {
    let pending: [CheckedContinuation<Data, Error>] = lock.withLock {
      if failure == nil { failure = error }
      let all = Array(waiting.values)
      waiting.removeAll()
      return all
    }
    for waiter in pending { waiter.resume(throwing: error) }
  }

  func setProtocolVersion(_ version: String) async {}

  func close() async {
    fail(.transport("the session is closed"))
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      DispatchQueue.global().async { [self] in
        terminateAndReap()
        continuation.resume()
      }
    }
  }

  /// SIGTERM to the whole group, a short grace period, then SIGKILL to anything left, and the
  /// leader reaped. Idempotent.
  func terminateAndReap() {
    let alreadyDone = lock.withLock {
      defer { terminated = true }
      return terminated
    }
    guard !alreadyDone else { return }
    Darwin.close(input)
    kill(-pid, SIGTERM)
    var status: Int32 = 0
    var reaped = false
    let deadline = ProcessInfo.processInfo.systemUptime + 0.5
    while ProcessInfo.processInfo.systemUptime < deadline {
      let result = waitpid(pid, &status, WNOHANG)
      if result == pid || (result < 0 && errno != EINTR) {
        reaped = true
        break
      }
      usleep(20_000)
    }
    kill(-pid, SIGKILL)
    if !reaped {
      while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    }
  }
}

/// A remote server over Streamable HTTP: one POST per message, a JSON body or an SSE stream in
/// reply, and the `Mcp-Session-Id` the server hands out echoed on every later request.
final class ProactiveMCPHTTPChannel: ProactiveMCPChannel, @unchecked Sendable {
  private let url: URL
  private let headers: [String: String]
  private let session: URLSession
  private let maxMessageBytes: Int
  private let lock = NSLock()
  private var sessionID: String?
  private var protocolVersion: String?

  init(url: URL, headers: [String: String], session: URLSession, maxMessageBytes: Int) {
    self.url = url
    self.headers = headers
    self.session = session
    self.maxMessageBytes = maxMessageBytes
  }

  /// HTTPS anywhere; plain HTTP only on this Mac unless explicitly allowed.
  static func validate(_ raw: String, allowInsecure: Bool) throws -> URL {
    guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
      let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty
    else { throw ProactiveMCPError.insecureURL("The MCP server address is not a valid URL.") }
    switch scheme {
    case "https":
      return url
    case "http":
      let loopback =
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        || host.hasPrefix("127.")
      guard loopback || allowInsecure else {
        throw ProactiveMCPError.insecureURL(
          "Otto only connects to MCP servers over HTTPS (plain HTTP is allowed on this Mac only).")
      }
      return url
    default:
      throw ProactiveMCPError.insecureURL("Otto only connects to MCP servers over HTTPS.")
    }
  }

  var currentSessionID: String? { lock.withLock { sessionID } }

  func setProtocolVersion(_ version: String) async {
    lock.withLock { protocolVersion = version }
  }

  func close() async {}

  func send(_ message: Data, responseID: Int?, method: String, timeout: TimeInterval) async throws
    -> Data?
  {
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
    request.httpMethod = "POST"
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    let (sessionID, version) = lock.withLock { (self.sessionID, self.protocolVersion) }
    if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
    if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
    request.httpBody = message
    let prepared = request
    let session = session
    let limit = maxMessageBytes
    return try await withThrowingTaskGroup(of: Data?.self) { group in
      group.addTask { [self] in
        let (bytes, response) = try await session.bytes(for: prepared)
        guard let http = response as? HTTPURLResponse else {
          throw ProactiveMCPError.transport("no HTTP response")
        }
        if let id = http.value(forHTTPHeaderField: "Mcp-Session-Id"), Self.isUsableSessionID(id) {
          lock.withLock { self.sessionID = id }
        }
        guard (200..<300).contains(http.statusCode) else {
          throw ProactiveMCPError.transport("HTTP \(http.statusCode)")
        }
        guard let responseID else { return nil }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if type.contains("text/event-stream") {
          return try await Self.firstReply(in: bytes, id: responseID, limit: limit)
        }
        var body = Data()
        for try await byte in bytes {
          body.append(byte)
          if body.count > limit { throw ProactiveMCPError.responseTooLarge }
        }
        return body
      }
      group.addTask {
        try await Task.sleep(for: .seconds(timeout))
        throw ProactiveMCPError.timedOut(method)
      }
      defer { group.cancelAll() }
      guard let first = try await group.next() else {
        throw ProactiveMCPError.transport("no reply")
      }
      return first
    }
  }

  static func isUsableSessionID(_ id: String) -> Bool {
    !id.isEmpty && id.count <= 256
      && id.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7E }
  }

  /// Reads SSE events until one carries the JSON-RPC reply with `id`.
  static func firstReply(in bytes: URLSession.AsyncBytes, id: Int, limit: Int) async throws -> Data
  {
    var line: [UInt8] = []
    var dataLines: [String] = []
    var total = 0
    func dispatch() -> Data? {
      defer { dataLines.removeAll() }
      guard !dataLines.isEmpty else { return nil }
      let data = Data(dataLines.joined(separator: "\n").utf8)
      guard let payload = try? JSONSerialization.jsonObject(with: data),
        ProactiveMCPJSON.reply(in: payload, id: id) != nil
      else { return nil }
      return data
    }
    for try await byte in bytes {
      total += 1
      if total > limit { throw ProactiveMCPError.responseTooLarge }
      guard byte == 0x0A else {
        line.append(byte)
        continue
      }
      if line.last == 0x0D { line.removeLast() }
      let text = String(decoding: line, as: UTF8.self)
      line.removeAll()
      if text.isEmpty {
        if let reply = dispatch() { return reply }
      } else if text.hasPrefix("data:") {
        var value = text.dropFirst(5)
        if value.first == " " { value = value.dropFirst() }
        dataLines.append(String(value))
      }
    }
    if !line.isEmpty, case let text = String(decoding: line, as: UTF8.self), text.hasPrefix("data:")
    {
      var value = text.dropFirst(5)
      if value.first == " " { value = value.dropFirst() }
      dataLines.append(String(value))
    }
    if let reply = dispatch() { return reply }
    throw ProactiveMCPError.protocolError("the event stream ended without a reply")
  }
}
