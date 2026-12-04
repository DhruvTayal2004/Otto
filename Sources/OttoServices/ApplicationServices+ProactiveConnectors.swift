import Foundation
import OttoModels
import OttoTools

/// The live connector reader: Otto's own Google connections (Gmail search, Calendar events),
/// read in-process with GET requests only. Other integrations are listed so the person can see
/// them, but Otto cannot poll them in-process yet.
final class LiveProactiveConnectorReader: ProactiveConnectorReader, @unchecked Sendable {
  private weak var services: ApplicationServices?

  init(services: ApplicationServices) { self.services = services }

  func connectors() async -> [ProactiveConnectorDescriptor] {
    await services?.proactiveConnectorDescriptors() ?? []
  }

  func read(connectorID: String, tool: String, arguments: [String: String]) async throws
    -> [ProactiveConnectorItem]
  {
    try ProactiveReadOnlyToolPolicy.check(tool)
    guard let services else { throw ProactiveCheckError("Otto is not running.") }
    return try await services.readProactiveConnector(
      connectorID: connectorID, tool: tool, arguments: arguments)
  }

  func read(
    connectorID: String, tool: String, arguments: [String: String],
    container: ProactiveMCPContainerStep?
  ) async throws -> [ProactiveConnectorItem] {
    try ProactiveReadOnlyToolPolicy.check(tool)
    if let container { try ProactiveReadOnlyToolPolicy.check(container.toolName) }
    guard let services else { throw ProactiveCheckError("Otto is not running.") }
    guard let container else {
      return try await services.readProactiveConnector(
        connectorID: connectorID, tool: tool, arguments: arguments)
    }
    guard connectorID.hasPrefix("mcp:") else {
      throw ProactiveCheckError("This connection cannot be read in two steps.")
    }
    return try await services.readProactiveMCP(
      sourceKey: connectorID, tool: tool, arguments: arguments, container: container)
  }
}

extension ApplicationServices {
  /// Every connection Otto could watch. Names and ids only: no addresses or tokens.
  func proactiveConnectorDescriptors() async -> [ProactiveConnectorDescriptor] {
    var list: [ProactiveConnectorDescriptor] = []
    // Only accounts the person shared with Otto's agents, and not ones limited to named bots.
    let accounts = appConnections.accounts.filter { $0.shared && !$0.needsReconnect }
    for (index, account) in accounts.enumerated() {
      let suffix = accounts.count > 1 ? " \(index + 1)" : ""
      if account.scopes.contains(AppConnectionsStore.readScope) {
        let restricted = connectorAccess.isRestricted(.gmail)
        list.append(
          ProactiveConnectorDescriptor(
            id: "gmail:\(account.id.uuidString.lowercased())", name: "Gmail\(suffix)",
            kind: "gmail", pollable: !restricted, defaultTool: "gmail.search",
            defaultArguments: [
              "query": "is:unread newer_than:2d -category:promotions -category:social",
              "maxResults": "10",
            ],
            note: restricted
              ? "Gmail is limited to specific bots, so Otto does not read it on its own." : nil))
      }
      if account.scopes.contains(AppConnectionsStore.calendarReadScope) {
        let restricted = connectorAccess.isRestricted(.calendar)
        list.append(
          ProactiveConnectorDescriptor(
            id: "calendar:\(account.id.uuidString.lowercased())",
            name: "Google Calendar\(suffix)", kind: "calendar", pollable: !restricted,
            defaultTool: "calendar.events", defaultArguments: ["windowHours": "24"],
            note: restricted
              ? "Calendar is limited to specific bots, so Otto does not read it on its own."
              : nil))
      }
    }
    // MCP servers, from Otto's integrations and the person's Claude Code, Codex and Cursor
    // configuration. Read-only metadata: no command line, URL or credential leaves here.
    // v2.2: each carries what Otto made of it (feed or tool) and how it reads a feed.
    let recipes = await proactive.policy.policy.mcpRecipes
    let catalog = await proactive.mcpCatalog.entries
    for server in proactiveMCPServers() {
      let entry = catalog[server.sourceKey]
      let saved = recipes[server.sourceKey]
      // An unreachable server that was a feed keeps its last recipe (see the catalog refresh).
      let recipe = saved ?? (entry?.role == .utility ? nil : entry?.recipe)
      let role: ProactiveMCPServerRole? = saved != nil ? .feed : entry?.role
      let note: String? =
        if !server.pollable {
          "Otto can’t open this one yet."
        } else {
          switch role {
          case .feed?: "From your \(server.origin.displayName) setup."
          case .utility?: "A tool, not a feed, so there’s nothing to watch."
          case .unreachable?: "Otto couldn’t open this to look. It will try again later."
          case nil: "Otto hasn’t looked at this one yet."
          }
        }
      list.append(
        ProactiveConnectorDescriptor(
          id: server.sourceKey, name: server.displayName, kind: "mcp", pollable: server.pollable,
          defaultTool: recipe?.toolName, defaultArguments: recipe?.arguments ?? [:],
          note: note, mcpRole: role, mcpRecipe: recipe))
    }
    for integration in botConnections.integrations where integration.kind != .mcpServer {
      list.append(
        ProactiveConnectorDescriptor(
          id: "\(integration.kind.rawValue):\(integration.id)",
          name: ProactiveSanitizer.clean(integration.name, limit: 40),
          kind: integration.kind.rawValue, pollable: false,
          note: "Otto has no in-process reader for this connection yet; agents can still use it."
        ))
    }
    return list
  }

  /// Reads one connection with a read-only tool. Every request is a GET.
  func readProactiveConnector(connectorID: String, tool: String, arguments: [String: String])
    async throws -> [ProactiveConnectorItem]
  {
    try ProactiveReadOnlyToolPolicy.check(tool)
    if connectorID.hasPrefix("mcp:") {
      return try await readProactiveMCP(sourceKey: connectorID, tool: tool, arguments: arguments)
    }
    let parts = connectorID.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2, let accountID = UUID(uuidString: parts[1]),
      let account = appConnections.accounts.first(where: {
        $0.id == accountID && $0.shared && !$0.needsReconnect
      })
    else { throw ProactiveCheckError("That connection is no longer available to Otto.") }
    switch (parts[0], tool) {
    case ("gmail", "gmail.search"):
      guard account.scopes.contains(AppConnectionsStore.readScope),
        !connectorAccess.isRestricted(.gmail)
      else { throw ProactiveCheckError("Otto may not read this Gmail account.") }
      let query = String((arguments["query"] ?? "is:unread newer_than:2d").prefix(512))
      let count = min(max(Int(arguments["maxResults"] ?? "10") ?? 10, 1), 20)
      let result = try await appConnections.request(
        account: account, path: "messages",
        query: [
          URLQueryItem(name: "q", value: query),
          URLQueryItem(name: "maxResults", value: String(count)),
        ])
      var items: [ProactiveConnectorItem] = []
      for entry in result["messages"]?.arrayValue ?? [] {
        guard let id = try? GmailMessageCodec.identifier(entry["id"]?.stringValue) else {
          continue
        }
        let message = try await appConnections.request(
          account: account, path: "messages/\(id)",
          query: [URLQueryItem(name: "format", value: "metadata")])
        let normalized = GmailMessageCodec.normalized(message, includeBody: false)
        let rawSender = normalized["sender"]?.stringValue ?? ""
        let sender = Self.displayName(rawSender)
        let subject = normalized["subject"]?.stringValue ?? "(no subject)"
        let snippet = normalized["snippet"]?.stringValue ?? ""
        items.append(
          ProactiveConnectorItem(
            id: id, title: subject,
            detail: sender.isEmpty ? snippet : "From \(sender): \(snippet)",
            updatedAt: normalized["receivedAt"]?.stringValue,
            author: rawSender.isEmpty ? nil : rawSender))
      }
      return items
    case ("calendar", "calendar.events"):
      guard account.scopes.contains(AppConnectionsStore.calendarReadScope),
        !connectorAccess.isRestricted(.calendar)
      else { throw ProactiveCheckError("Otto may not read this calendar.") }
      let hours = min(max(Double(arguments["windowHours"] ?? "24") ?? 24, 1), 72)
      let formatter = ISO8601DateFormatter()
      let now = Date.now
      let response = try await appConnections.request(
        account: account, path: "calendars/primary/events",
        query: [
          URLQueryItem(name: "timeMin", value: formatter.string(from: now)),
          URLQueryItem(
            name: "timeMax", value: formatter.string(from: now.addingTimeInterval(hours * 3600))),
          URLQueryItem(name: "singleEvents", value: "true"),
          URLQueryItem(name: "orderBy", value: "startTime"),
          URLQueryItem(name: "maxResults", value: "20"),
        ],
        base: AppConnectionsStore.calendarBaseURL)
      return (response["items"]?.arrayValue ?? []).compactMap { event in
        guard let id = event["id"]?.stringValue else { return nil }
        let start =
          event["start"]?["dateTime"]?.stringValue ?? event["start"]?["date"]?.stringValue ?? ""
        let location = event["location"]?.stringValue.map { " at \($0)" } ?? ""
        return ProactiveConnectorItem(
          id: id, title: event["summary"]?.stringValue ?? "(untitled event)",
          detail: "Starts \(start)\(location)", url: event["htmlLink"]?.stringValue,
          updatedAt: event["updated"]?.stringValue)
      }
    default:
      throw ProactiveCheckError("Otto cannot read \(parts[0]) with \(tool).")
    }
  }

  /// `Ada Lovelace <ada@example.com>` → `Ada Lovelace`; a bare address keeps only its name part.
  nonisolated static func displayName(_ sender: String) -> String {
    let trimmed = sender.trimmingCharacters(in: .whitespacesAndNewlines)
    if let open = trimmed.firstIndex(of: "<") {
      let name = trimmed[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
      if !name.isEmpty { return name }
    }
    if let at = trimmed.firstIndex(of: "@") {
      return String(trimmed[..<at]).trimmingCharacters(in: CharacterSet(charactersIn: "<\" "))
    }
    return trimmed
  }
}
