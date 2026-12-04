import Foundation
import OttoMemory
import OttoModels

// Proactive Engine v2.1/v2.2: what Otto watches, the person's consent for each source, the
// global switch and snooze, and live reading of MCP feeds. External feeds are watched by
// default (v2.2) until the person turns them off, which is permanent. These are
// ApplicationServices methods for Otto's own UI (and tests), deliberately not MCP tools: an
// agent cannot turn on reading someone's mail or chat.

extension ApplicationServices {
  // MARK: Global switch and snooze

  /// The global switch. Off stops every watcher (the 60-second loop keeps ticking but does
  /// nothing) until it is turned back on.
  @discardableResult
  public func setProactiveGlobalEnabled(_ enabled: Bool) async throws -> ProactiveWatchPolicy {
    let policy = try await proactive.policy.update { $0.proactiveEnabled = enabled }
    proactive.noteChange()
    return policy
  }

  /// Snoozes every watcher until `until`; nil resumes now.
  @discardableResult
  public func pauseProactive(until: Date?) async throws -> ProactiveWatchPolicy {
    let policy = try await proactive.policy.update { $0.pausedUntil = until }
    proactive.noteChange()
    return policy
  }

  // MARK: Sources

  /// Every source Otto knows: local ones it watches by default, connected and discovered
  /// external ones (with whether the person has opted in), and the last check of each.
  public func proactiveSourcesStatus() async -> [ProactiveSourceStatus] {
    let policy = await proactive.policy.policy
    let watchers = await proactiveWatchers.watchers
    let connectors = await proactive.connectorReader.connectors()
    let servers = Dictionary(
      proactiveMCPServers().map { ($0.sourceKey, $0) }, uniquingKeysWith: { first, _ in first })
    var rows: [ProactiveSourceStatus] = []
    var seen = Set<String>()

    for watcher in watchers {
      guard let key = watcher.config.sourceKey, seen.insert(key).inserted else { continue }
      let state: ProactiveSourceState
      if !policy.isWatching(ProactiveSourceKey.keys(for: watcher)) {
        state = .disabledByUser
      } else if ProactiveSourceKey.requiresOptIn(key),
        !policy.allowsExternal(ProactiveAutoTapService.ownKeys(for: watcher))
      {
        state = .availableForOptIn
      } else {
        state = watcher.enabled ? .enabled : .disabledByUser
      }
      let descriptor = connectors.first {
        $0.id == key || ProactiveSourceKey.connector($0.id) == key
      }
      rows.append(
        ProactiveSourceStatus(
          sourceKey: key,
          name: descriptor?.name ?? ProactiveSanitizer.clean(watcher.name, limit: 80),
          kind: Self.proactiveSourceKind(key, descriptor: descriptor),
          category: ProactiveSourceKey.category(of: key), state: state,
          origin: servers[key]?.origin.rawValue,
          toolName: watcher.kind == .connectorPoll ? watcher.config.toolName : nil,
          lastCheckedAt: watcher.lastCheckedAt,
          lastError: watcher.lastError.map { ProactiveSanitizer.clean($0, limit: 200) },
          note: descriptor?.note))
    }
    if !seen.contains(ProactiveSourceKey.wake) {
      seen.insert(ProactiveSourceKey.wake)
      rows.append(
        ProactiveSourceStatus(
          sourceKey: ProactiveSourceKey.wake, name: "Welcome back", kind: "wake",
          category: .local,
          state: policy.isWatching([ProactiveSourceKey.wake]) ? .enabled : .disabledByUser))
    }
    for connector in connectors {
      let key = connector.kind == "mcp" ? connector.id : ProactiveSourceKey.connector(connector.id)
      guard seen.insert(key).inserted else { continue }
      let state: ProactiveSourceState
      let isMCP = connector.kind == "mcp"
      let hasRecipe = isMCP && (policy.mcpRecipes[key] ?? connector.mcpRecipe) != nil
      if !connector.pollable {
        state = .unavailable
      } else if isMCP, !hasRecipe {
        // A tool, not a feed (or one Otto has not been able to look at): nothing to toggle.
        state = .notAFeed
      } else if !policy.isWatching([key]) {
        state = .disabledByUser
      } else if policy.allowsExternal([key, ProactiveSourceKey.connector(connector.id)]) {
        // On by default; its watcher starts at the next reconcile.
        state = .enabled
      } else {
        state = .availableForOptIn
      }
      rows.append(
        ProactiveSourceStatus(
          sourceKey: key, name: connector.name,
          kind: Self.proactiveSourceKind(key, descriptor: connector),
          category: ProactiveSourceKey.category(of: key), state: state,
          origin: servers[key]?.origin.rawValue,
          toolName: policy.mcpRecipes[key]?.toolName ?? connector.mcpRecipe?.toolName
            ?? connector.defaultTool, note: connector.note))
    }
    return rows
  }

  /// Turns one source on: the person's explicit choice. For an MCP server without a saved
  /// recipe, Otto reads its tool schemas and works out a read-only feed (two steps when the
  /// feed lives in channels or teams); a server that is a tool rather than a feed is refused.
  /// A recipe the person supplies is checked (exists, read-only, arguments filled) and saved
  /// in the policy, where it wins over Otto's own. Nothing about the transport is stored.
  @discardableResult
  public func enableProactiveSource(
    sourceKey raw: String, pollRecipe: ProactiveMCPPollRecipe? = nil
  ) async throws -> ProactiveSourceStatus {
    let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { throw ProactiveCheckError("Name the source to turn on.") }
    if key.hasPrefix("mcp:") {
      guard let server = proactiveMCPServers().first(where: { $0.sourceKey == key }) else {
        throw ProactiveCheckError(
          "No configured MCP server is called \(ProactiveSanitizer.clean(String(key.dropFirst(4)), limit: 60))."
        )
      }
      guard let transport = server.transport, server.pollable else {
        throw ProactiveCheckError(
          server.unsupportedReason ?? "Otto cannot reach \(server.displayName) yet.")
      }
      if var supplied = pollRecipe {
        let tools = try await proactive.mcpClient.listTools(transport)
        supplied.serverName = server.name
        guard let tool = tools.first(where: { $0.name == supplied.toolName }) else {
          throw ProactiveMCPError.unknownTool(supplied.toolName)
        }
        guard ProactiveReadOnlyToolPolicy.isAllowed(tool) else {
          throw ProactiveMCPError.mutatingToolBlocked(tool.name)
        }
        let containerArgument = supplied.container?.idArgument
        let missing = tool.requiredArguments.filter {
          $0 != containerArgument && (supplied.arguments[$0] ?? "").isEmpty
        }
        guard missing.isEmpty else {
          throw ProactiveMCPError.missingArguments(tool: tool.name, names: missing)
        }
        if let step = supplied.container {
          guard let lister = tools.first(where: { $0.name == step.toolName }) else {
            throw ProactiveMCPError.unknownTool(step.toolName)
          }
          guard ProactiveReadOnlyToolPolicy.isAllowed(lister) else {
            throw ProactiveMCPError.mutatingToolBlocked(lister.name)
          }
        }
        try Self.checkRecipeHoldsNoSecret(supplied)
        let recipe = supplied
        // Under the Auto-Tap lock, like every policy change that decides what is watched.
        let lock = proactive.autoTap.mutationLock
        await lock.acquire()
        defer { lock.release() }
        _ = try await proactive.policy.update { $0.mcpRecipes[key] = recipe }
      } else if await proactive.policy.policy.mcpRecipes[key] == nil {
        let entry = await refreshProactiveMCPCatalog(only: key, force: true)[key]
        switch entry?.role {
        case .feed?: break
        case .utility?:
          throw ProactiveCheckError(
            "\(server.displayName) is a tool, not a feed, so there’s nothing for Otto to watch.")
        default:
          throw ProactiveCheckError(
            "Otto couldn’t open \(server.displayName) to look at it. It will try again later.")
        }
      }
    }
    _ = try await proactive.setSourceWatching(key, watching: true)
    return await proactiveSourcesStatus().first { $0.sourceKey == key }
      ?? ProactiveSourceStatus(
        sourceKey: key, name: key, kind: Self.proactiveSourceKind(key, descriptor: nil),
        category: ProactiveSourceKey.category(of: key), state: .enabled)
  }

  /// Turns one source off and records it as the person's permanent opt-out: Auto-Tap never
  /// turns it back on; only `enableProactiveSource` (the person) can.
  @discardableResult
  public func disableProactiveSource(sourceKey raw: String) async throws -> ProactiveWatchPolicy {
    let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { throw ProactiveCheckError("Name the source to turn off.") }
    return try await proactive.setSourceWatching(key, watching: false)
  }

  // MARK: MCP servers

  /// Configured MCP servers, deduplicated, with Otto's own server left out.
  func proactiveMCPServers() -> [ProactiveMCPServerConfig] {
    let runtime = proactive
    let names = botConnections.integrations.filter { $0.kind == .mcpServer }.map(\.name)
    // Cached on each file's identity, size and timestamps: a poll of 50 sources does not
    // re-parse a multi-megabyte `~/.claude.json` 50 times, and any edit is seen at once.
    return runtime.mcpDiscoveryCache.servers(
      for: ProactiveMCPDiscovery(
        paths: runtime.mcpConfigPaths, workspacePath: defaultWorkspacePath,
        ottoIntegrationNames: names, environment: runtime.mcpEnvironment))
  }

  /// Reads one MCP feed with its read-only tool, in one step or two (containers first).
  func readProactiveMCP(
    sourceKey: String, tool: String, arguments: [String: String],
    container: ProactiveMCPContainerStep? = nil
  ) async throws -> [ProactiveConnectorItem] {
    guard let server = proactiveMCPServers().first(where: { $0.sourceKey == sourceKey }),
      let transport = server.transport, server.pollable
    else { throw ProactiveCheckError("That MCP server is no longer configured.") }
    let policy = await proactive.policy.policy
    // Consent is checked again at read time, not only when the watcher was made.
    guard policy.isWatching([sourceKey]),
      policy.allowsExternal([sourceKey, ProactiveSourceKey.connector(sourceKey)])
    else {
      throw ProactiveCheckError("Otto reads \(server.displayName) only after you turn it on.")
    }
    return try await ProactiveMCPPoller(client: proactive.mcpClient, sourceName: server.displayName)
      .poll(
        transport, toolName: tool, arguments: arguments, container: container,
        filter: policy.mcpRecipes[sourceKey]?.filter)
  }

  /// The resolver's best feed recipe for `tools`, if they make a feed.
  nonisolated static func proactiveRecipe(
    for server: ProactiveMCPServerConfig, tools: [ProactiveMCPTool]
  ) -> ProactiveMCPPollRecipe? {
    ProactiveMCPRecipeResolver.resolve(serverName: server.name, tools: tools).recipe
  }

  /// Looks at configured MCP servers Otto has not classified recently (or whose setup
  /// changed): a schema-only `tools/list`, never a tool call. Servers the person turned off
  /// are not started at all, and obvious tools (a REPL, a docs search) are recognised by name
  /// without starting them. Returns the catalog.
  @discardableResult
  func refreshProactiveMCPCatalog(only sourceKey: String? = nil, force: Bool = false) async
    -> [String: ProactiveMCPCatalogEntry]
  {
    let runtime = proactive
    let catalog = runtime.mcpCatalog
    let now = runtime.clock()
    let servers = proactiveMCPServers()
    if sourceKey == nil { await catalog.retain(Set(servers.map(\.sourceKey))) }
    let policy = await runtime.policy.policy
    var stale:
      [(ProactiveMCPServerConfig, ProactiveMCPTransport, String, ProactiveMCPCatalogEntry?)] = []
    for server in servers where sourceKey == nil || server.sourceKey == sourceKey {
      guard let transport = server.transport, server.pollable else { continue }
      let fingerprint = ProactiveMCPCatalogEntry.fingerprint(for: server)
      if !force, let entry = await catalog.entry(server.sourceKey),
        entry.isFresh(at: now, fingerprint: fingerprint)
      {
        continue
      }
      if ProactiveMCPRecipeResolver.looksLikeUtility(serverName: server.name) {
        await catalog.set(
          server.sourceKey,
          ProactiveMCPCatalogEntry(role: .utility, checkedAt: now, fingerprint: fingerprint))
        continue
      }
      if sourceKey == nil, !policy.isWatching([server.sourceKey]) { continue }
      stale.append((server, transport, fingerprint, await catalog.entry(server.sourceKey)))
    }
    let client = runtime.mcpClient
    // A few at a time: each one may start a process.
    // Every probe also takes a permit from the client's shared limiter, so probes and watcher
    // polls together stay under its cap however many run at once.
    var index = 0
    while index < stale.count, !Task.isCancelled {
      let batch = stale[index..<min(index + 3, stale.count)]
      index += batch.count
      let results = await withTaskGroup(of: (String, ProactiveMCPCatalogEntry)?.self) { group in
        for (server, transport, fingerprint, previous) in batch {
          group.addTask {
            let entry: ProactiveMCPCatalogEntry
            do {
              let tools = try await client.listTools(transport)
              let resolution = ProactiveMCPRecipeResolver.resolve(
                serverName: server.name, tools: tools)
              entry = ProactiveMCPCatalogEntry(
                role: resolution.role, recipe: resolution.recipe, checkedAt: now,
                fingerprint: fingerprint)
            } catch {
              // Cut short by a deadline ("Check now") rather than the server: record nothing,
              // so the next look starts from what Otto already knew.
              if Task.isCancelled { return nil }
              // A feed that is briefly unreachable keeps the recipe Otto already worked out
              // for the same setup, so Auto-Tap keeps its watcher (and baseline) and the
              // failure shows on that watcher instead of the source silently vanishing.
              let kept = previous?.fingerprint == fingerprint ? previous?.recipe : nil
              entry = ProactiveMCPCatalogEntry(
                role: .unreachable, recipe: kept, checkedAt: now, fingerprint: fingerprint)
            }
            return (server.sourceKey, entry)
          }
        }
        var collected: [(String, ProactiveMCPCatalogEntry)] = []
        for await case let result? in group { collected.append(result) }
        return collected
      }
      for (key, entry) in results { await catalog.set(key, entry) }
    }
    return await catalog.entries
  }

  /// Recipes live in `policy.json`: a credential-shaped argument is refused, never stored.
  nonisolated static func checkRecipeHoldsNoSecret(_ recipe: ProactiveMCPPollRecipe) throws {
    // Built up in steps: Xcode 26.3 cannot type-check the one-expression form in time.
    var values: [String] = Array(recipe.arguments.values)
    values += Array(recipe.arguments.keys)
    if let container = recipe.container {
      values += Array(container.arguments.values)
      values += Array(container.arguments.keys)
    }
    if let channel = recipe.filter?.channel { values.append(channel) }
    if let text = recipe.filter?.containsText { values.append(text) }
    for value in values
    where ProactiveSanitizer.redact(value) != value
      || MemorySecretScanner.firstSecretMarker(in: value) != nil
    {
      throw ProactiveCheckError(
        "That argument looks like a credential. Otto never stores credentials in its watch policy.")
    }
  }

  nonisolated static func proactiveSourceKind(
    _ key: String, descriptor: ProactiveConnectorDescriptor?
  ) -> String {
    if key == ProactiveSourceKey.wake { return "wake" }
    if key.hasPrefix("mcp:") { return "mcp" }
    if key.hasPrefix("github:") { return "github" }
    if key.hasPrefix("git:") { return "git" }
    if key.hasPrefix("home:") { return "home" }
    return descriptor?.kind ?? "connector"
  }
}
