import Darwin
import Foundation
import OttoCore
import OttoModels
import Testing

@testable import OttoServices

// Proactive at 50–100 connected tools, and the release edge cases that go with it. The stress
// simulation runs the real stack (ApplicationServices, Auto-Tap, the MCP catalog, real stdio
// MCP servers in Python, the stores on disk) with 100 configured servers; the rest pin each
// scaling guarantee on its own: the shared session cap, the discovery cache, one
// watchers.json write per cycle, jitter and the per-tick cap, the Check now deadline, power
// and sleep gating, the toggle-vs-reconcile lock and the loose-update cap.

// MARK: - Fixtures

private let scaleUTC: Calendar = {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = TimeZone(identifier: "UTC")!
  return calendar
}()

private let scaleNoon = scaleUTC.date(
  from: DateComponents(year: 2026, month: 12, day: 4, hour: 12))!

private final class ScaleClock: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Date
  init(_ value: Date) { self.value = value }
  var now: Date {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
  func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

private func scaleRoot(_ label: String) -> URL {
  let root = FileManager.default.temporaryDirectory
    .appending(path: "proactive-scale-\(label)-\(UUID().uuidString.prefix(8))")
  try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  return root.resolvingSymlinksInPath()
}

private struct ScaleNoGit: ProactiveGitInspecting {
  func isGitRepository(_ path: String) async -> Bool { false }
  func githubSlug(_ path: String) async -> String? { nil }
}

/// Waits (briefly) for `condition`, yielding so other tasks can run.
@MainActor
private func scaleEventually(
  _ seconds: Double = 5, _ condition: @MainActor () async -> Bool
) async -> Bool {
  let deadline = Date().addingTimeInterval(seconds)
  while Date() < deadline {
    if await condition() { return true }
    try? await Task.sleep(for: .milliseconds(20))
  }
  return await condition()
}

private func isAlive(_ pid: pid_t) -> Bool { pid > 0 && kill(pid, 0) == 0 }

/// A feed MCP server for the stress test. Every process records itself in `SCALE_DIR/alive`
/// while it runs and logs how many were alive when it started, so the test can see the real
/// number of simultaneous servers, not only the limiter's count. `SCALE_MODE=hang` makes
/// `tools/call` start a child `sleep` and never answer.
private let scaleServer = #"""
  import json, os, signal, subprocess, sys, time

  base = os.environ["SCALE_DIR"]
  sid = os.environ["SCALE_ID"]
  mode = os.environ.get("SCALE_MODE", "ok")
  alive_dir = os.path.join(base, "alive")
  os.makedirs(alive_dir, exist_ok=True)
  marker = os.path.join(alive_dir, str(os.getpid()))
  open(marker, "w").close()

  def leave(*_):
      try:
          os.remove(marker)
      except OSError:
          pass
      os._exit(0)

  signal.signal(signal.SIGTERM, leave)
  with open(os.path.join(base, "starts.log"), "a") as handle:
      handle.write("%s %d\n" % (sid, len(os.listdir(alive_dir))))
  with open(os.path.join(base, "server-%s.pid" % sid), "w") as handle:
      handle.write(str(os.getpid()))

  TOOLS = [
      {"name": "list_messages", "description": "Recent messages",
       "inputSchema": {"type": "object", "properties": {"limit": {"type": "integer"}}},
       "annotations": {"readOnlyHint": True}},
      {"name": "send_message",
       "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]},
       "annotations": {"readOnlyHint": False}},
  ]

  def send(message):
      sys.stdout.write(json.dumps(message) + "\n")
      sys.stdout.flush()

  def messages():
      path = os.path.join(base, "round.txt")
      round_number = int(open(path).read().strip()) if os.path.exists(path) else 0
      return [{"id": "%s-%d" % (sid, n), "author": "grace@customer.example",
               "content": "Customer follow-up %d from feed %s about the renewal timeline" % (n, sid)}
              for n in range(round_number + 1)]

  for line in sys.stdin:
      line = line.strip()
      if not line:
          continue
      message = json.loads(line)
      if "id" not in message:
          continue
      method = message.get("method")
      if method == "initialize":
          result = {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}}, "serverInfo": {"name": "scale"}}
      elif method == "tools/list":
          result = {"tools": TOOLS}
      elif method == "tools/call":
          if mode == "hang":
              child = subprocess.Popen(["/bin/sleep", "300"])
              with open(os.path.join(base, "child-%s.pid" % sid), "w") as handle:
                  handle.write(str(child.pid))
              time.sleep(600)
              continue
          result = {"content": [{"type": "text", "text": json.dumps({"messages": messages()})}]}
      else:
          send({"jsonrpc": "2.0", "id": message["id"], "error": {"code": -32601, "message": "no"}})
          continue
      send({"jsonrpc": "2.0", "id": message["id"], "result": result})
  leave()
  """#

/// A directory of scale servers and the `.otto/mcp-servers.json` that configures them.
private struct ScaleFleet {
  let root: URL
  let workspace: URL
  var script: URL { root.appending(path: "scale_server.py") }
  var configFile: URL { workspace.appending(path: ".otto/mcp-servers.json") }

  init(root: URL, workspace: URL) throws {
    self.root = root
    self.workspace = workspace
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(scaleServer.utf8).write(to: script)
  }

  func feed(_ id: String, mode: String = "ok") -> [String: Any] {
    [
      "command": "/usr/bin/python3", "args": ["-I", script.path, "--id", id],
      "env": ["SCALE_DIR": root.path, "SCALE_ID": id, "SCALE_MODE": mode],
    ]
  }

  func write(_ servers: [String: [String: Any]]) throws {
    try FileManager.default.createDirectory(
      at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: ["mcpServers": servers], options: [.sortedKeys])
      .write(to: configFile)
  }

  func setRound(_ round: Int) throws {
    try Data(String(round).utf8).write(to: root.appending(path: "round.txt"), options: .atomic)
  }

  /// How many servers were alive (including itself) each time one started.
  var aliveAtStart: [Int] {
    ((try? String(contentsOf: root.appending(path: "starts.log"), encoding: .utf8)) ?? "")
      .split(separator: "\n").compactMap { $0.split(separator: " ").last.flatMap { Int($0) } }
  }

  /// Server processes still running. A server killed outright (SIGKILL after the grace
  /// period) cannot remove its marker, so the marker's pid is checked, not just its file.
  var aliveNow: Int {
    ((try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "alive").path))
      ?? []).filter { isAlive(pid_t($0) ?? 0) }.count
  }

  /// Server IDs in the order their processes started.
  var startedIDs: [String] {
    ((try? String(contentsOf: root.appending(path: "starts.log"), encoding: .utf8)) ?? "")
      .split(separator: "\n").compactMap { $0.split(separator: " ").first.map(String.init) }
  }

  func pid(_ kind: String, _ id: String) -> pid_t? {
    (try? String(contentsOf: root.appending(path: "\(kind)-\(id).pid"), encoding: .utf8))
      .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
  }
}

@MainActor
private func scaleServices(
  workspace: URL, clock: ScaleClock, limiter: ProactiveConcurrencyLimiter,
  pollTimeout: TimeInterval = 10
) -> ApplicationServices {
  let services = ApplicationServices(store: CanvasStore(), workspacePath: workspace.path)
  let runtime = services.proactive
  runtime.calendar = scaleUTC
  runtime.gitInspector = ScaleNoGit()
  runtime.mcpConfigPaths = ProactiveMCPConfigPaths(
    otto: [workspace.appending(path: ".otto/mcp-servers.json")])
  runtime.mcpEnvironment = [:]
  runtime.mcpClient = ProactiveMCPClient(timeout: pollTimeout, limiter: limiter)
  runtime.clock = { clock.now }
  runtime.powerState = { .nominal }
  services.homeNewUpdates.clock = { clock.now }
  return services
}

/// Scripted connector reads for the runtime-level tests (no processes).
private actor ScaleReader: ProactiveConnectorReader {
  let descriptors: [ProactiveConnectorDescriptor]
  private var items: [String: [ProactiveConnectorItem]] = [:]
  private(set) var reads: [String] = []
  init(_ descriptors: [ProactiveConnectorDescriptor]) { self.descriptors = descriptors }
  func set(_ connector: String, _ items: [ProactiveConnectorItem]) { self.items[connector] = items }
  func connectors() async -> [ProactiveConnectorDescriptor] { descriptors }
  func read(connectorID: String, tool: String, arguments: [String: String]) async throws
    -> [ProactiveConnectorItem]
  {
    reads.append(connectorID)
    return items[connectorID] ?? []
  }
}

private func mailbox(_ index: Int) -> ProactiveConnectorDescriptor {
  ProactiveConnectorDescriptor(
    id: "gmail:\(1000 + index)", name: "Mailbox \(index)", kind: "gmail", pollable: true,
    defaultTool: "gmail.search", defaultArguments: ["query": "is:unread"])
}

private func letter(_ id: String, _ title: String) -> ProactiveConnectorItem {
  ProactiveConnectorItem(id: id, title: title, detail: title, author: "grace@customer.example")
}

@MainActor
private func readerServices(root: URL, reader: ScaleReader, clock: ScaleClock)
  -> ApplicationServices
{
  let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
  let runtime = services.proactive
  runtime.calendar = scaleUTC
  runtime.mcpConfigPaths = ProactiveMCPConfigPaths()
  runtime.mcpEnvironment = [:]
  runtime.gitInspector = ScaleNoGit()
  runtime.connectorReader = reader
  runtime.clock = { clock.now }
  runtime.powerState = { .nominal }
  services.homeNewUpdates.clock = { clock.now }
  return services
}

/// A checker that answers at once, records the order it was asked in and can hang (ignoring
/// cancellation) for chosen watchers.
private actor RecordingChecker: ProactiveWatcherChecker {
  nonisolated let kind = ProactiveWatcherKind.githubRepo
  private(set) var order: [UUID] = []
  private var hanging: Set<UUID> = []
  func hang(_ ids: Set<UUID>) { hanging = ids }
  func check(_ watcher: ProactiveWatcher, now: Date) async throws -> ProactiveCheckResult {
    order.append(watcher.id)
    if hanging.contains(watcher.id) {
      // Honours cancellation the way the real MCP and command readers do.
      try await Task.sleep(for: .seconds(600))
    }
    return ProactiveCheckResult(checkpoint: ["n": String(order.count)])
  }
}

private func githubWatcher(_ index: Int, lastChecked: Date? = nil, interval: TimeInterval = 600)
  -> ProactiveWatcher
{
  ProactiveWatcher(
    name: "Repo \(index)", kind: .githubRepo, intervalSeconds: interval,
    config: ProactiveWatcherConfig(target: "acme/repo\(index)"), lastCheckedAt: lastChecked,
    createdAt: scaleNoon)
}

/// Namespace so `--filter ProactiveScalingAndReleaseEdgeCaseTests` runs every suite here.
@Suite("Proactive scaling and release edge cases", .serialized)
enum ProactiveScalingAndReleaseEdgeCaseTests {}

// MARK: - 1. The 100-tool stress simulation

extension ProactiveScalingAndReleaseEdgeCaseTests {
  @Suite("Proactive scaling: 100 configured MCP servers on the real stack", .serialized)
  @MainActor
  struct HundredTools {
    @Test("100 servers, 50 watchers: ≤3 live servers, one parse, one write per cycle, no orphans")
    func hundredServers() async throws {
      let root = scaleRoot("hundred")
      defer { try? FileManager.default.removeItem(at: root) }
      let workspace = root.appending(path: "workspace")
      let fleet = try ScaleFleet(root: root.appending(path: "fleet"), workspace: workspace)
      // 60 feeds, 25 utilities recognised by name (never started: their command does not
      // exist), 15 duplicates of feeds under other names (same command and arguments).
      var servers: [String: [String: Any]] = [:]
      for index in 0..<60 {
        servers[String(format: "feed-%02d", index)] = fleet.feed(String(index))
      }
      for index in 0..<25 {
        servers[String(format: "docs-helper-%02d", index)] = [
          "command": "/nonexistent/otto-docs-\(index)"
        ]
      }
      for index in 0..<15 {
        servers[String(format: "zz-alias-%02d", index)] = fleet.feed(String(index))
      }
      #expect(servers.count == 100)
      try fleet.write(servers)

      let clock = ScaleClock(scaleNoon)
      let limiter = ProactiveConcurrencyLimiter(limit: 3)
      let services = scaleServices(workspace: workspace, clock: clock, limiter: limiter)
      let runtime = services.proactive

      // Discovery: duplicates fold, Otto keeps at most 100.
      let discovered = services.proactiveMCPServers()
      #expect(discovered.count == 85, "15 aliases share a feed's command and arguments")
      #expect(discovered.filter { $0.name.hasPrefix("zz-alias") }.isEmpty)

      // Auto-Tap: probes 60 feeds (never the utilities), creates watchers up to the cap.
      let report = await runtime.reconcileAutoTap()
      #expect(report.atCapacity)
      #expect(Set(report.notFeeds).count == 25)
      let watchers = await services.proactiveWatchers.watchers
      #expect(watchers.count == ProactiveWatcherStore.maximumWatchers)
      let polled = watchers.filter { $0.kind == .connectorPoll }
      #expect(polled.count == 49, "Welcome back plus 49 feeds")
      #expect(limiter.peakInUse <= 3)
      #expect(limiter.grantedCount == 60, "one probe per feed; utilities are never started")
      #expect(fleet.aliveAtStart.count == 60)
      #expect(fleet.aliveAtStart.allSatisfy { $0 <= 3 }, "never more than 3 servers alive at once")

      // First forced cycle: 49 polls through the shared cap, baselines only.
      limiter.resetPeak()
      let parsesBefore = runtime.mcpDiscoveryCache.parseCount
      let savesBefore = await services.proactiveWatchers.saveCount
      let started = Date()
      let first = await runtime.runCycle(forceAll: true)
      let elapsed = Date().timeIntervalSince(started)
      #expect(first.watchersChecked == 49)
      #expect(first.watchersFailed == 0)
      #expect(first.suggestionsAdded == 0, "the first read of a feed only sets its baseline")
      #expect(limiter.peakInUse <= 3 && limiter.peakInUse >= 2, "polls really overlapped, capped")
      #expect(fleet.aliveAtStart.allSatisfy { $0 <= 3 })
      #expect(
        runtime.mcpDiscoveryCache.parseCount == parsesBefore,
        "49 reads used the cached configuration")
      #expect(runtime.mcpDiscoveryCache.hitCount >= 49)
      #expect(
        await services.proactiveWatchers.saveCount == savesBefore + 1,
        "watchers.json written once for 49 checks")
      let bak = workspace.appending(path: ".otto/proactive/watchers.json.bak")
      #expect(FileManager.default.fileExists(atPath: bak.path), "the previous copy is kept")
      #expect(elapsed < 60)

      // Every feed has a new item: one cycle raises them, capped on Home.
      try fleet.setRound(1)
      clock.advance(3600)
      let second = await runtime.runCycle(forceAll: true)
      #expect(second.watchersChecked == 49)
      #expect(second.signals == 49)
      #expect(
        second.suggestionsAdded <= ProactiveRuntime.maxLooseSuggestionsPerCycle,
        "a burst across 49 sources cannot flood New updates")
      #expect(second.foldedUpdates == 49 - (ProactiveRuntime.maxLooseSuggestionsPerCycle - 1))

      // No servers left behind.
      #expect(await scaleEventually { fleet.aliveNow == 0 })
      #expect(limiter.inUseCount == 0)
      #expect(limiter.waitingCount == 0)

      // Editing the configuration is seen on the very next look, and only then re-parsed.
      let parses = runtime.mcpDiscoveryCache.parseCount
      _ = services.proactiveMCPServers()
      #expect(runtime.mcpDiscoveryCache.parseCount == parses)
      servers["feed-99"] = fleet.feed("99")
      try fleet.write(servers)
      #expect(services.proactiveMCPServers().contains { $0.name == "feed-99" })
      #expect(runtime.mcpDiscoveryCache.parseCount == parses + 1)
    }

    @Test("Check now with hanging sources returns inside its deadline and leaves no process behind")
    func checkNowDeadline() async throws {
      let root = scaleRoot("deadline")
      defer { try? FileManager.default.removeItem(at: root) }
      let workspace = root.appending(path: "workspace")
      let fleet = try ScaleFleet(root: root.appending(path: "fleet"), workspace: workspace)
      var servers: [String: [String: Any]] = [:]
      // Sorted names put the healthy feeds first, so they finish before the hangers take the
      // three permits; the fourth hanger is still queued when the deadline passes.
      for index in 0..<5 { servers["a-feed-\(index)"] = fleet.feed("ok\(index)") }
      for index in 0..<4 { servers["b-stuck-\(index)"] = fleet.feed("hang\(index)", mode: "hang") }
      try fleet.write(servers)
      let clock = ScaleClock(scaleNoon)
      let limiter = ProactiveConcurrencyLimiter(limit: 3)
      let services = scaleServices(
        workspace: workspace, clock: clock, limiter: limiter, pollTimeout: 120)
      let runtime = services.proactive
      _ = await runtime.reconcileAutoTap()
      let polled = await services.proactiveWatchers.watchers.filter { $0.kind == .connectorPoll }
      #expect(polled.count == 9)
      #expect(await scaleEventually { fleet.aliveNow == 0 })

      runtime.checkNowDeadline = .seconds(4)
      let started = Date()
      let report = await runtime.checkNow()
      let elapsed = Date().timeIntervalSince(started)
      #expect(elapsed < 6.5, "the 4 s deadline holds with 4 hanging sources (took \(elapsed) s)")
      #expect(report.active)
      #expect(report.timedOut)
      #expect(report.watchersChecked == 5)
      #expect(report.watchersFailed == 0)
      #expect(report.watchersSkipped == 4)
      #expect(report.watchersChecked + report.watchersSkipped == polled.count)

      // The person sees what happened in plain words.
      let line = HomeCheckSummary(report: report).message(timeZone: TimeZone(identifier: "UTC")!)
      #expect(line.contains("Checked 5 sources"))
      #expect(line.contains("4 took too long"))

      // Hanging servers and the children they started are gone; permits are back.
      for index in 0..<3 {
        let server = fleet.pid("server", "hang\(index)")
        let child = fleet.pid("child", "hang\(index)")
        #expect(server != nil && child != nil, "hanger \(index) was reading when cut off")
        #expect(await scaleEventually { !isAlive(server ?? 0) && !isAlive(child ?? 0) })
      }
      #expect(
        fleet.startedIDs.filter { $0 == "hang3" }.count == 1,
        "the queued fourth was only ever started by its catalog probe, never for a poll")
      #expect(await scaleEventually { fleet.aliveNow == 0 })
      #expect(await scaleEventually { limiter.inUseCount == 0 && limiter.waitingCount == 0 })

      // Cut-off reads recorded nothing: no error, no backoff, no baseline.
      for watcher in await services.proactiveWatchers.watchers
      where watcher.config.sourceKey?.hasPrefix("mcp:b-stuck") == true {
        #expect(watcher.lastCheckedAt == nil)
        #expect(watcher.lastError == nil)
        #expect(watcher.consecutiveErrors == 0)
      }
    }
  }
}

// MARK: - 2. Shared MCP session cap

extension ProactiveScalingAndReleaseEdgeCaseTests {
  @Suite("Proactive scaling: shared MCP session cap")
  struct SessionCap {
    @Test("50 concurrent sessions never exceed 3, and every one of them runs")
    func capHolds() async throws {
      let limiter = ProactiveConcurrencyLimiter(limit: 3)
      let ran = await withTaskGroup(of: Int.self) { group in
        for index in 0..<50 {
          group.addTask {
            (try? await limiter.withPermit {
              try await Task.sleep(for: .milliseconds(5))
              return index
            }) ?? -1
          }
        }
        var all: [Int] = []
        for await value in group { all.append(value) }
        return all
      }
      #expect(Set(ran) == Set(0..<50))
      #expect(limiter.peakInUse == 3)
      #expect(limiter.inUseCount == 0)
      #expect(limiter.grantedCount == 50)
    }

    @Test("A cancelled waiter leaves the queue without taking or leaking a permit")
    func cancelledWaiters() async throws {
      let limiter = ProactiveConcurrencyLimiter(limit: 1)
      try await limiter.acquire()
      let waiting = (0..<5).map { _ in Task { try await limiter.acquire() } }
      #expect(await scaleEventually { limiter.waitingCount == 5 })
      for task in waiting { task.cancel() }
      for task in waiting {
        await #expect(throws: CancellationError.self) { try await task.value }
      }
      #expect(limiter.waitingCount == 0)
      #expect(limiter.inUseCount == 1)
      limiter.release()
      #expect(limiter.inUseCount == 0)
      // Already cancelled before asking: refused at once.
      let early = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await limiter.acquire()
      }
      await #expect(throws: CancellationError.self) { try await early.value }
      #expect(limiter.inUseCount == 0)
    }

    @Test("The default client shares the process-wide cap of 3")
    func sharedByDefault() {
      #expect(ProactiveMCPClient().limiter === ProactiveConcurrencyLimiter.sharedMCP)
      #expect(ProactiveConcurrencyLimiter.sharedMCP.limit == 3)
      #expect(ProactiveMCPClient(limiter: nil).limiter == nil)
    }
  }
}

// MARK: - 3. Discovery cache

extension ProactiveScalingAndReleaseEdgeCaseTests {
  @Suite("Proactive scaling: MCP discovery cache")
  struct DiscoveryCache {
    private func write(_ names: [String], to url: URL) throws {
      var servers: [String: Any] = [:]
      for name in names { servers[name] = ["command": "/usr/bin/true", "args": [name]] }
      try JSONSerialization.data(withJSONObject: ["mcpServers": servers], options: [.sortedKeys])
        .write(to: url)
    }

    @Test("Repeat looks hit the cache; edits, same-size edits, replacement and deletion miss it")
    func invalidation() throws {
      let root = scaleRoot("cache")
      defer { try? FileManager.default.removeItem(at: root) }
      let claude = root.appending(path: "claude.json")
      let codex = root.appending(path: "config.toml")
      try write(["alpha", "bravo"], to: claude)
      let paths = ProactiveMCPConfigPaths(claudeUser: [claude], codex: [codex])
      let discovery = ProactiveMCPDiscovery(
        paths: paths, workspacePath: root.path, environment: [:])
      let cache = ProactiveMCPDiscoveryCache()

      #expect(cache.servers(for: discovery).map(\.name).sorted() == ["alpha", "bravo"])
      for _ in 0..<50 { _ = cache.servers(for: discovery) }
      #expect(cache.parseCount == 1, "50 polls, one parse")
      #expect(cache.hitCount == 50)

      // Same size, in place (same inode): the nanosecond mtime/ctime still moves.
      let original = try String(contentsOf: claude, encoding: .utf8)
      let edited = original.replacingOccurrences(of: "bravo", with: "brave")
      #expect(edited.utf8.count == original.utf8.count)
      let handle = try FileHandle(forWritingTo: claude)
      try handle.write(contentsOf: Data(edited.utf8))
      try handle.close()
      #expect(cache.servers(for: discovery).map(\.name).sorted() == ["alpha", "brave"])
      #expect(cache.parseCount == 2)

      // A file that did not exist appears.
      try Data("[mcp_servers.charlie]\ncommand = \"/usr/bin/true\"\n".utf8).write(to: codex)
      #expect(cache.servers(for: discovery).map(\.name).sorted() == ["alpha", "brave", "charlie"])
      // Atomically replaced (new inode).
      try JSONSerialization.data(withJSONObject: ["mcpServers": [:] as [String: Any]])
        .write(to: claude, options: .atomic)
      #expect(cache.servers(for: discovery).map(\.name) == ["charlie"])
      // Deleted.
      try FileManager.default.removeItem(at: codex)
      #expect(cache.servers(for: discovery).isEmpty)
      #expect(cache.parseCount == 5)

      // Different injected paths (another test, another workspace) never share an entry.
      let other = root.appending(path: "other.json")
      try write(["delta"], to: other)
      let elsewhere = ProactiveMCPDiscovery(
        paths: ProactiveMCPConfigPaths(claudeUser: [other]), workspacePath: root.path,
        environment: [:])
      #expect(cache.servers(for: elsewhere).map(\.name) == ["delta"])
      #expect(cache.servers(for: discovery).isEmpty)
      // So does a different environment (it changes `${VAR}` expansion).
      var withToken = discovery
      withToken.environment = ["TOKEN": "x"]
      _ = cache.servers(for: withToken)
      #expect(cache.parseCount == 7)
    }

    @Test("The runtime re-reads ~/.claude.json only when it changes, across 50 polls")
    @MainActor
    func runtimeUsesCache() async throws {
      let root = scaleRoot("runtime-cache")
      defer { try? FileManager.default.removeItem(at: root) }
      let claude = root.appending(path: "claude.json")
      // A big file, like a real ~/.claude.json with project history.
      var projects: [String: Any] = [:]
      for index in 0..<2000 {
        projects["/tmp/project-\(index)"] = ["history": Array(repeating: "x", count: 50)]
      }
      try JSONSerialization.data(
        withJSONObject: [
          "mcpServers": ["discord": ["command": "/usr/bin/true", "args": ["discord"]]],
          "projects": projects,
        ]
      ).write(to: claude)
      let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
      services.proactive.mcpConfigPaths = ProactiveMCPConfigPaths(claudeUser: [claude])
      services.proactive.mcpEnvironment = [:]
      for _ in 0..<50 { #expect(services.proactiveMCPServers().count == 1) }
      #expect(services.proactive.mcpDiscoveryCache.parseCount == 1)
      services.proactive.mcpConfigPaths = ProactiveMCPConfigPaths()
      #expect(services.proactiveMCPServers().isEmpty, "new injected paths take effect at once")
    }
  }
}

// MARK: - 4. Batched writes, jitter, tick cap and deadlines (engine)

extension ProactiveScalingAndReleaseEdgeCaseTests {
  @Suite("Proactive scaling: watcher engine under load", .serialized)
  struct EngineLoad {
    private func engine(_ count: Int, lastChecked: Date? = nil) async throws
      -> (ProactiveWatcherEngine, ProactiveWatcherStore, RecordingChecker, [ProactiveWatcher], URL)
    {
      let root = scaleRoot("engine")
      let store = ProactiveWatcherStore(workspacePath: root.path)
      var added: [ProactiveWatcher] = []
      for index in 0..<count {
        added.append(try await store.add(githubWatcher(index, lastChecked: lastChecked)))
      }
      let checker = RecordingChecker()
      return (
        ProactiveWatcherEngine(store: store, checkers: [checker]), store, checker, added, root
      )
    }

    @Test("50 checks in one pass write watchers.json once, keep a .bak and survive a reload")
    func oneWritePerCycle() async throws {
      let (engine, store, _, _, root) = try await engine(50)
      defer { try? FileManager.default.removeItem(at: root) }
      let before = await store.saveCount
      let run = await engine.runWatchersDetailed(now: scaleNoon, forceAll: true)
      #expect(run.checkedCount == 50)
      #expect(await store.saveCount == before + 1, "not 50 rewrites")
      #expect(await store.hasUnsavedChanges == false)
      let file = root.appending(path: ".otto/proactive/watchers.json")
      #expect(FileManager.default.fileExists(atPath: file.path + ".bak"))
      let reloaded = ProactiveWatcherStore(workspacePath: root.path)
      #expect(await reloaded.watchers.allSatisfy { $0.lastCheckedAt == scaleNoon })
      // A single watcher checked on its own still saves at once.
      let one = await store.watchers[0].id
      _ = try await engine.runWatcher(id: one, now: scaleNoon.addingTimeInterval(60))
      #expect(await store.saveCount == before + 2)
    }

    @Test("A person's edit during a batch is saved at once and carries the batched results")
    func editDuringBatch() async throws {
      let root = scaleRoot("batch-edit")
      defer { try? FileManager.default.removeItem(at: root) }
      let store = ProactiveWatcherStore(workspacePath: root.path)
      let first = try await store.add(githubWatcher(1))
      let second = try await store.add(githubWatcher(2))
      await store.beginBatch()
      try await store.recordCheck(id: first.id) { $0.lastCheckedAt = scaleNoon }
      #expect(await store.hasUnsavedChanges)
      try await store.update(id: second.id) { $0.enabled = false }
      #expect(await store.hasUnsavedChanges == false)
      let reloaded = ProactiveWatcherStore(workspacePath: root.path)
      #expect(await reloaded.watcher(id: first.id)?.lastCheckedAt == scaleNoon)
      #expect(await reloaded.watcher(id: second.id)?.enabled == false)
      await store.endBatch()
    }

    @Test("Jitter is stable per watcher, within ±20%, and spreads 50 identical schedules")
    func jitterSpreads() async throws {
      let options = ProactiveSchedulingOptions.background()
      var dues: [TimeInterval] = []
      for index in 0..<50 {
        let watcher = githubWatcher(index, lastChecked: scaleNoon)
        let offset = ProactiveSchedulingOptions.jitter(for: watcher.id)
        #expect(abs(offset) <= 0.2)
        #expect(offset == ProactiveSchedulingOptions.jitter(for: watcher.id))
        let due = try #require(options.nextDue(watcher)).timeIntervalSince(scaleNoon)
        #expect(due >= 480 && due <= 720)
        dues.append(due)
      }
      let minutes = Set(dues.map { Int($0 / 60) })
      #expect(minutes.count >= 4, "spread over several minutes, not one: \(minutes.sorted())")
      #expect(Set(dues).count >= 45, "almost every watcher has its own moment")
      // Exact scheduling (direct calls) has no jitter.
      let plain = githubWatcher(0, lastChecked: scaleNoon)
      #expect(ProactiveSchedulingOptions.exact.nextDue(plain) == scaleNoon.addingTimeInterval(600))
    }

    @Test("A scheduled pass checks at most 8, longest overdue first, until all 50 are covered")
    func tickCap() async throws {
      let (engine, store, checker, _, root) = try await engine(50)
      defer { try? FileManager.default.removeItem(at: root) }
      let options = ProactiveSchedulingOptions.background()
      var seen: [UUID] = []
      for pass in 0..<7 {
        let run = await engine.runWatchersDetailed(
          now: scaleNoon.addingTimeInterval(Double(pass)), options: options)
        #expect(run.checkedCount == min(8, 50 - pass * 8))
        let order = await checker.order
        seen = order
      }
      #expect(seen.count == 50)
      #expect(Set(seen).count == 50, "no watcher was checked twice before every one was checked")
      #expect(
        await engine.runWatchersDetailed(now: scaleNoon.addingTimeInterval(10), options: options)
          .checkedCount == 0)
      // Later, the one that has waited longest goes first.
      let watchers = await store.watchers
      let stale = watchers[30].id
      try await store.update(id: stale) { $0.lastCheckedAt = scaleNoon.addingTimeInterval(-7200) }
      let later = scaleNoon.addingTimeInterval(800)
      let picked = options.select(await store.watchers, at: later)
      #expect(picked.count == 8)
      #expect(picked.first?.id == stale)
    }

    @Test(
      "A deadline cancels hanging checks: partial counts, nothing recorded for the cut-off ones")
    func deadlinePartial() async throws {
      let (engine, store, checker, watchers, root) = try await engine(10)
      defer { try? FileManager.default.removeItem(at: root) }
      await checker.hang(Set(watchers.suffix(4).map(\.id)))
      let started = Date()
      let run = await engine.runWatchersDetailed(
        now: scaleNoon, forceAll: true, deadline: .milliseconds(500))
      #expect(Date().timeIntervalSince(started) < 3)
      #expect(run.timedOut)
      #expect(run.checkedCount == 6)
      #expect(run.skippedCount == 4)
      #expect(run.failedCount == 0)
      for watcher in await store.watchers where watchers.suffix(4).map(\.id).contains(watcher.id) {
        #expect(watcher.lastCheckedAt == nil && watcher.lastError == nil)
      }
      #expect(await store.hasUnsavedChanges == false, "the finished ones were written")
      let reloaded = ProactiveWatcherStore(workspacePath: root.path)
      #expect(await reloaded.watchers.filter { $0.lastCheckedAt == scaleNoon }.count == 6)
    }

    @Test("Cancelling a pass (a preempted tick) returns at once and still writes what finished")
    func cancelledPass() async throws {
      let (engine, store, checker, watchers, root) = try await engine(6)
      defer { try? FileManager.default.removeItem(at: root) }
      await checker.hang(Set(watchers.suffix(2).map(\.id)))
      let pass = Task { await engine.runWatchersDetailed(now: scaleNoon, forceAll: true) }
      #expect(await scaleEventually { await checker.order.count == 6 })
      try await Task.sleep(for: .milliseconds(50))
      pass.cancel()
      let run = await pass.value
      #expect(run.timedOut)
      #expect(run.checkedCount == 4)
      #expect(run.skippedCount == 2)
      #expect(await store.watchers.filter { $0.lastCheckedAt != nil }.count == 4)
    }
  }
}

// MARK: - 5. Power, heat and sleep

extension ProactiveScalingAndReleaseEdgeCaseTests {
  @Suite("Proactive scaling: Low Power Mode, thermal state and sleep", .serialized)
  @MainActor
  struct PowerGating {
    private final class PowerBox: @unchecked Sendable {
      private let lock = NSLock()
      private var value = ProactivePowerState.nominal
      var state: ProactivePowerState {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
      }
    }

    @Test("Multipliers and skips follow the power state")
    func mapping() {
      #expect(ProactivePowerState.nominal.intervalMultiplier == 1)
      #expect(ProactivePowerState(lowPowerMode: true).intervalMultiplier == 2)
      #expect(ProactivePowerState(thermalState: .fair).intervalMultiplier == 2)
      #expect(ProactivePowerState(thermalState: .serious).intervalMultiplier == 2)
      #expect(!ProactivePowerState(thermalState: .serious).skipsBackgroundTicks)
      #expect(ProactivePowerState(thermalState: .critical).skipsBackgroundTicks)
      #expect(
        ProactiveSchedulingOptions.background(.init(lowPowerMode: true)).intervalMultiplier == 2)
      let watcher = githubWatcher(0, lastChecked: scaleNoon)
      let normal = ProactiveSchedulingOptions.background().nextDue(watcher)!
      let slow = ProactiveSchedulingOptions.background(.init(lowPowerMode: true)).nextDue(watcher)!
      #expect(
        abs(slow.timeIntervalSince(scaleNoon) - 2 * normal.timeIntervalSince(scaleNoon)) < 0.001)
    }

    @Test(
      "Low Power Mode doubles intervals, critical heat and sleep skip ticks, Check now still works")
    func gating() async throws {
      let root = scaleRoot("power")
      defer { try? FileManager.default.removeItem(at: root) }
      let reader = ScaleReader([mailbox(1)])
      await reader.set("gmail:1001", [letter("a", "Renewal timeline for the Atlas account")])
      let clock = ScaleClock(scaleNoon)
      let services = readerServices(root: root, reader: reader, clock: clock)
      let runtime = services.proactive
      let power = PowerBox()
      runtime.powerState = { power.state }
      _ = await runtime.reconcileAutoTap()
      #expect(await runtime.runScheduledTick().watchersChecked == 1, "baseline read")
      #expect(await reader.reads.count == 1)

      // 15 minutes later a 10-minute watcher is due (even with +20% jitter)…
      clock.advance(15 * 60)
      power.state = ProactivePowerState(lowPowerMode: true)
      // …but not in Low Power Mode, where it waits 16–24 minutes.
      #expect(await runtime.runScheduledTick().watchersChecked == 0)
      power.state = ProactivePowerState(thermalState: .serious)
      #expect(await runtime.runScheduledTick().watchersChecked == 0)
      power.state = .nominal
      #expect(await runtime.runScheduledTick().watchersChecked == 1)
      #expect(await reader.reads.count == 2)

      // Critical heat: background ticks do nothing at all.
      clock.advance(60 * 60)
      power.state = ProactivePowerState(thermalState: .critical)
      let hot = await runtime.runScheduledTick()
      #expect(hot.skippedReason == "thermal")
      #expect(hot.watchersChecked == 0)
      #expect(await reader.reads.count == 2)
      // A person's Check now still reads.
      #expect(await runtime.checkNow().watchersChecked == 1)
      #expect(await reader.reads.count == 3)

      // Asleep: nothing until the Mac wakes.
      power.state = .nominal
      clock.advance(60 * 60)
      runtime.systemWillSleep()
      #expect(runtime.isSystemAsleep)
      let asleep = await runtime.runScheduledTick()
      #expect(asleep.skippedReason == "asleep")
      #expect(await reader.reads.count == 3)
      _ = await runtime.systemDidWake()
      #expect(!runtime.isSystemAsleep)
      let awake = await runtime.runScheduledTick()
      #expect(awake.skippedReason == nil)
      #expect(awake.watchersChecked == 1)
      #expect(await reader.reads.count == 4)
    }

    @Test("The background scheduler goes through the gated tick")
    func schedulerUsesGate() async throws {
      let root = scaleRoot("scheduler")
      defer { try? FileManager.default.removeItem(at: root) }
      let reader = ScaleReader([mailbox(1)])
      let clock = ScaleClock(scaleNoon)
      let services = readerServices(root: root, reader: reader, clock: clock)
      let runtime = services.proactive
      _ = await runtime.reconcileAutoTap()
      runtime.powerState = { ProactivePowerState(thermalState: .critical) }
      services.startProactiveBackground(interval: .seconds(3600))
      defer { services.stopProactiveBackground() }
      let scheduler = try #require(runtime.scheduler)
      #expect(await scheduler.fire())
      #expect(runtime.lastCycle?.skippedReason == "thermal")
      #expect(await reader.reads.isEmpty)
    }
  }
}

// MARK: - 6. Toggle vs reconcile

/// A Git inspector that parks inside Auto-Tap's reconcile until released.
private actor ParkingGit: ProactiveGitInspecting {
  private var parked: [CheckedContinuation<Void, Never>] = []
  private var park = true
  var parkedCount: Int { parked.count }
  func release() {
    park = false
    for continuation in parked { continuation.resume() }
    parked.removeAll()
  }
  func isGitRepository(_ path: String) async -> Bool {
    if park { await withCheckedContinuation { parked.append($0) } }
    return false
  }
  func githubSlug(_ path: String) async -> String? { nil }
}

extension ProactiveScalingAndReleaseEdgeCaseTests {
  @Suite("Proactive scaling: toggles never lose to a reconcile in flight", .serialized)
  @MainActor
  struct ToggleRace {
    private func setUp(_ label: String) async throws
      -> (ApplicationServices, ParkingGit, ScaleReader, URL)
    {
      let root = scaleRoot(label)
      let reader = ScaleReader([mailbox(1)])
      let services = readerServices(root: root, reader: reader, clock: ScaleClock(scaleNoon))
      let folder = root.appending(path: "atlas")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      _ = try services.conversationProjects.create(name: "Atlas", sourceFolders: [folder.path])
      let git = ParkingGit()
      await git.release()
      services.proactive.gitInspector = git
      _ = await services.proactive.reconcileAutoTap()
      return (services, git, reader, root)
    }

    private func mailWatcher(_ services: ApplicationServices) async -> ProactiveWatcher? {
      await services.proactiveWatchers.watchers.first {
        $0.config.sourceKey == ProactiveSourceKey.connector("gmail:1001")
      }
    }

    @Test("Turning a source on while a stale reconcile is parked: it stays on", arguments: 0..<3)
    func enableDuringReconcile(round: Int) async throws {
      let (services, _, _, root) = try await setUp("race-on-\(round)")
      defer { try? FileManager.default.removeItem(at: root) }
      let key = ProactiveSourceKey.connector("gmail:1001")
      _ = try await services.disableProactiveSource(sourceKey: key)
      #expect(await mailWatcher(services)?.enabled == false)

      let git = ParkingGit()
      services.proactive.gitInspector = git
      let reconcile = Task { await services.proactive.reconcileAutoTap() }
      #expect(await scaleEventually { await git.parkedCount == 1 }, "reconcile read the old policy")
      #expect(services.proactive.autoTap.mutationLock.isHeld)

      let toggle = Task { try await services.proactive.setSourceWatching(key, watching: true) }
      try await Task.sleep(for: .milliseconds(100))
      #expect(await mailWatcher(services)?.enabled == false, "the toggle waits for the lock")
      await git.release()
      _ = await reconcile.value
      _ = try await toggle.value
      #expect(await mailWatcher(services)?.enabled == true, "the person's toggle wins")
      #expect(await services.proactive.policy.policy.isWatching([key]))
      // And it holds through more reconciles.
      for _ in 0..<2 { _ = await services.proactive.reconcileAutoTap() }
      #expect(await mailWatcher(services)?.enabled == true)
    }

    @Test("Turning a source off while a stale reconcile is parked: it stays off")
    func disableDuringReconcile() async throws {
      let (services, _, _, root) = try await setUp("race-off")
      defer { try? FileManager.default.removeItem(at: root) }
      let key = ProactiveSourceKey.connector("gmail:1001")
      #expect(await mailWatcher(services)?.enabled == true)
      let git = ParkingGit()
      services.proactive.gitInspector = git
      let reconcile = Task { await services.proactive.reconcileAutoTap() }
      #expect(await scaleEventually { await git.parkedCount == 1 })
      let toggle = Task { try await services.disableProactiveSource(sourceKey: key) }
      try await Task.sleep(for: .milliseconds(100))
      await git.release()
      _ = await reconcile.value
      _ = try await toggle.value
      #expect(await mailWatcher(services)?.enabled == false)
      for _ in 0..<2 { _ = await services.proactive.reconcileAutoTap() }
      #expect(await mailWatcher(services)?.enabled == false)
      #expect(await services.proactive.policy.policy.disabledSources.contains(key))
    }
  }
}

// MARK: - 7. Loose-update cap and Check now feedback

extension ProactiveScalingAndReleaseEdgeCaseTests {
  @Suite("Proactive scaling: a burst cannot flood New updates", .serialized)
  @MainActor
  struct LooseCap {
    @Test("12 sources with news at once: 5 cards of their own and one folded card for the rest")
    func folded() async throws {
      let root = scaleRoot("loose")
      defer { try? FileManager.default.removeItem(at: root) }
      let boxes = (1...12).map(mailbox)
      let reader = ScaleReader(boxes)
      let clock = ScaleClock(scaleNoon)
      let services = readerServices(root: root, reader: reader, clock: clock)
      let runtime = services.proactive
      _ = await runtime.reconcileAutoTap()
      #expect(await runtime.runCycle(forceAll: true).watchersChecked == 12)
      for (index, box) in boxes.enumerated() {
        await reader.set(
          box.id,
          [letter("n\(index)", "Contract question \(index) from the procurement team at Northwind")]
        )
      }
      clock.advance(3600)
      let report = await runtime.runCycle(forceAll: true)
      #expect(report.signals == 12)
      #expect(report.suggestionsAdded == ProactiveRuntime.maxLooseSuggestionsPerCycle)
      #expect(report.foldedUpdates == 7)
      let pending = await services.proactiveSuggestions.pendingSuggestions(now: clock.now)
      #expect(pending.count == 6)
      let folded = try #require(pending.first { $0.title.hasPrefix("7 more updates") })
      #expect(folded.relatedSignalIDs.count == 7)
      #expect(folded.evidence.count == 7)
      #expect(folded.signalFingerprint?.hasPrefix("proactive:folded:") == true)

      // The same burst seen again is not new.
      clock.advance(3600)
      #expect(await runtime.runCycle(forceAll: true).suggestionsAdded == 0)
    }

    @Test("Under the cap nothing is folded")
    func underCap() async throws {
      let root = scaleRoot("loose-under")
      defer { try? FileManager.default.removeItem(at: root) }
      let boxes = (1...6).map(mailbox)
      let reader = ScaleReader(boxes)
      let clock = ScaleClock(scaleNoon)
      let services = readerServices(root: root, reader: reader, clock: clock)
      _ = await services.proactive.reconcileAutoTap()
      _ = await services.proactive.runCycle(forceAll: true)
      for (index, box) in boxes.enumerated() {
        await reader.set(
          box.id, [letter("u\(index)", "Invoice reminder \(index) for the Q1 Atlas order")])
      }
      clock.advance(3600)
      let report = await services.proactive.runCycle(forceAll: true)
      #expect(report.suggestionsAdded == 6)
      #expect(report.foldedUpdates == 0)
    }

    @Test("Check now feedback: unfinished sources are named, finished-only reads are unchanged")
    func feedbackLine() {
      var report = ProactiveCycleReport(ranAt: scaleNoon, watchersChecked: 3, checkedAt: scaleNoon)
      let utc = TimeZone(identifier: "UTC")!
      let locale = Locale(identifier: "en_GB")
      #expect(
        HomeCheckSummary(report: report).message(timeZone: utc, locale: locale)
          == "Checked 3 sources · 0 new · 12:00")
      report.watchersSkipped = 2
      #expect(
        HomeCheckSummary(report: report).message(timeZone: utc, locale: locale)
          == "Checked 3 sources · 0 new · 12:00 · 2 took too long")
      // Everything timed out: still a check, not "no sources".
      report.watchersChecked = 0
      #expect(HomeCheckSummary(report: report).outcome == .checked(sources: 0, new: 0, failed: 0))
    }
  }
}
