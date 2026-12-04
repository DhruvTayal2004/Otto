import Darwin
import Foundation
import OttoCore
import OttoMemory
import OttoModels
import OttoTools
import Testing

@testable import OttoServices

// Proactive Engine v2.1: the in-process read-only MCP client, unified discovery, opt-in policy,
// zero-token MCP polling and Brain hygiene. Every test uses temporary directories and mock
// servers; none reads the real home directory or reaches the network.

// MARK: - Fixtures

private func mcpTemporaryRoot() -> URL {
  let root = FileManager.default.temporaryDirectory.appending(path: "proactive-mcp-\(UUID())")
  try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  return root
}

private let mcpUTC: Calendar = {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = TimeZone(identifier: "UTC")!
  return calendar
}()

/// 2026-12-03 at `hour`:`minute` UTC.
private func mcpAt(hour: Int, minute: Int = 0, day: Int = 3) -> Date {
  mcpUTC.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private final class MCPTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Date
  init(_ value: Date) { self.value = value }
  var now: Date {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}

private struct MCPNoGit: ProactiveGitInspecting {
  func isGitRepository(_ path: String) async -> Bool { false }
  func githubSlug(_ path: String) async -> String? { nil }
}

/// A Discord-like MCP server in Python: two read-only tools, two mutating ones, one whose
/// annotations say destructive, and one that hangs after starting a child process. It logs
/// every tools/call to `MOCK_LOG`, reads messages from `MOCK_STATE`, and answers in
/// newline-delimited JSON or (with `--content-length`) Content-Length frames.
private let mockDiscordServer = #"""
  import json, os, subprocess, sys, time

  framing = "--content-length" in sys.argv
  state_path = os.environ.get("MOCK_STATE")
  log_path = os.environ.get("MOCK_LOG")
  child_pid_path = os.environ.get("MOCK_CHILD_PID")
  server_pid_path = os.environ.get("MOCK_SERVER_PID")
  stdin = sys.stdin.buffer
  if server_pid_path:
      with open(server_pid_path, "w") as handle:
          handle.write(str(os.getpid()))

  def log(entry):
      if log_path:
          with open(log_path, "a") as handle:
              handle.write(entry + "\n")

  def send(message):
      data = json.dumps(message)
      if framing:
          sys.stdout.write("Content-Length: %d\r\n\r\n%s" % (len(data.encode("utf-8")), data))
      else:
          sys.stdout.write(data + "\n")
      sys.stdout.flush()

  def read_message():
      while True:
          line = stdin.readline()
          if not line:
              return None
          text = line.strip()
          if not text:
              continue
          if text.lower().startswith(b"content-length:"):
              length = int(text.split(b":")[1])
              while stdin.readline().strip():
                  pass
              return json.loads(stdin.read(length))
          return json.loads(text)

  TOOLS = [
      {"name": "list_messages", "description": "Recent messages",
       "inputSchema": {"type": "object", "properties": {"limit": {"type": "integer"}, "channel": {"type": "string"}}},
       "annotations": {"readOnlyHint": True}},
      {"name": "list_channels", "inputSchema": {"type": "object", "properties": {}},
       "annotations": {"readOnlyHint": True}},
      {"name": "send_message",
       "inputSchema": {"type": "object", "properties": {"channel": {"type": "string"}, "text": {"type": "string"}}, "required": ["channel", "text"]},
       "annotations": {"readOnlyHint": False}},
      {"name": "delete_message",
       "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]},
       "annotations": {"destructiveHint": True}},
      {"name": "list_pins", "inputSchema": {"type": "object", "properties": {}},
       "annotations": {"destructiveHint": True}},
      {"name": "list_slow_messages", "inputSchema": {"type": "object", "properties": {}}},
  ]

  sys.stdout.write("mock discord starting (a log line, not JSON-RPC)\n")
  sys.stdout.flush()
  while True:
      message = read_message()
      if message is None:
          break
      method = message.get("method")
      if "id" not in message:
          log("notify " + str(method))
          continue
      params = message.get("params") or {}
      result = None
      if method == "initialize":
          send({"jsonrpc": "2.0", "method": "notifications/message", "params": {"level": "info", "data": "hello"}})
          result = {"protocolVersion": params.get("protocolVersion", "2024-11-05"),
                    "capabilities": {"tools": {}}, "serverInfo": {"name": "mock-discord", "version": "1"}}
          log("initialize " + params.get("clientInfo", {}).get("name", ""))
      elif method == "tools/list":
          if params.get("cursor") == "page-2":
              result = {"tools": TOOLS[3:]}
          else:
              result = {"tools": TOOLS[:3], "nextCursor": "page-2"}
      elif method == "tools/call":
          name = params.get("name")
          arguments = params.get("arguments") or {}
          log("call " + name + " " + json.dumps(arguments, sort_keys=True))
          if name == "list_slow_messages":
              child = subprocess.Popen(["/bin/sleep", "300"])
              if child_pid_path:
                  with open(child_pid_path, "w") as handle:
                      handle.write(str(child.pid))
              time.sleep(600)
              continue
          if name == "list_messages":
              messages = []
              if state_path and os.path.exists(state_path):
                  with open(state_path) as handle:
                      messages = json.load(handle)["messages"]
              result = {"content": [{"type": "text", "text": json.dumps({"messages": messages})}]}
          elif name == "list_channels":
              result = {"content": [{"type": "text", "text": json.dumps({"channels": [{"id": "1", "name": "general"}]})}]}
          else:
              result = {"content": [{"type": "text", "text": "done"}]}
      else:
          send({"jsonrpc": "2.0", "id": message["id"], "error": {"code": -32601, "message": "no such method"}})
          continue
      send({"jsonrpc": "2.0", "id": message["id"], "result": result})
  """#

/// A mock Discord server on disk with its state, log and pid files.
private struct MockDiscord {
  let root: URL
  var script: URL { root.appending(path: "server/mock_discord.py") }
  var state: URL { root.appending(path: "state.json") }
  var log: URL { root.appending(path: "calls.log") }
  var childPID: URL { root.appending(path: "child.pid") }
  var serverPID: URL { root.appending(path: "server.pid") }

  init(root: URL) throws {
    self.root = root
    try FileManager.default.createDirectory(
      at: root.appending(path: "server"), withIntermediateDirectories: true)
    try Data(mockDiscordServer.utf8).write(to: script)
    try setMessages([])
  }

  var environment: [String: String] {
    [
      "MOCK_STATE": state.path, "MOCK_LOG": log.path, "MOCK_CHILD_PID": childPID.path,
      "MOCK_SERVER_PID": serverPID.path,
    ]
  }

  func transport(contentLength: Bool = false) -> ProactiveMCPTransport {
    .stdio(
      ProactiveMCPStdioConfig(
        command: "/usr/bin/python3",
        arguments: ["-I", script.path] + (contentLength ? ["--content-length"] : []),
        environment: environment))
  }

  func setMessages(_ messages: [[String: Any]]) throws {
    let data = try JSONSerialization.data(withJSONObject: ["messages": messages])
    try data.write(to: state, options: .atomic)
  }

  var calls: [String] {
    ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }

  /// Writes `.otto/mcp-servers.json` in `workspace` so Otto discovers this server as `discord`.
  func registerInOtto(workspace: URL) throws {
    let directory = workspace.appending(path: ".otto")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let config: [String: Any] = [
      "mcpServers": [
        "discord": [
          "command": "/usr/bin/python3", "args": ["-I", script.path], "env": environment,
        ]
      ]
    ]
    try JSONSerialization.data(withJSONObject: config)
      .write(to: directory.appending(path: "mcp-servers.json"))
  }
}

private func message(
  _ id: String, _ content: String, author: String = "ada", channel: String = "general",
  bot: Bool = false
) -> [String: Any] {
  [
    "id": id, "content": content, "channel": channel, "timestamp": "2026-12-03T12:00:00Z",
    "author": ["username": author, "bot": bot],
  ]
}

/// Whether `pid` is gone (or a zombie being reaped), polling briefly.
private func processExits(_ pid: pid_t, within seconds: Double = 5) async -> Bool {
  let deadline = Date().addingTimeInterval(seconds)
  while Date() < deadline {
    if kill(pid, 0) != 0, errno == ESRCH { return true }
    try? await Task.sleep(for: .milliseconds(50))
  }
  return false
}

// MARK: - HTTP mock

/// A Streamable HTTP MCP server behind `URLProtocol`: JSON for `initialize` (with an
/// `Mcp-Session-Id`), 202 for notifications, SSE streams for `tools/list` and `tools/call`.
private final class MockMCPHTTPServer: @unchecked Sendable {
  struct Seen: Sendable {
    var method: String
    var sessionID: String?
    var accept: String?
    var protocolVersion: String?
  }

  static let shared = MockMCPHTTPServer()
  private let lock = NSLock()
  private var seen: [Seen] = []
  static let sessionID = "session-abc-123"

  func reset() { lock.withLock { seen.removeAll() } }
  var requests: [Seen] { lock.withLock { seen } }

  func respond(to request: URLRequest, body: Data) -> (Int, [String: String], Data) {
    let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    let method = object["method"] as? String ?? ""
    lock.withLock {
      seen.append(
        Seen(
          method: method, sessionID: request.value(forHTTPHeaderField: "Mcp-Session-Id"),
          accept: request.value(forHTTPHeaderField: "Accept"),
          protocolVersion: request.value(forHTTPHeaderField: "MCP-Protocol-Version")))
    }
    guard let id = object["id"] else { return (202, [:], Data()) }
    func json(_ result: [String: Any]) -> Data {
      (try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result]))
        ?? Data()
    }
    func sse(_ result: [String: Any]) -> Data {
      let note = #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}"#
      let reply = String(decoding: json(result), as: UTF8.self)
      return Data("event: message\ndata: \(note)\n\nid: 1\nevent: message\ndata: \(reply)\n\n".utf8)
    }
    switch method {
    case "initialize":
      return (
        200, ["Content-Type": "application/json", "Mcp-Session-Id": Self.sessionID],
        json([
          "protocolVersion": "2025-03-26", "capabilities": ["tools": [String: Any]()],
          "serverInfo": ["name": "mock-linear"],
        ])
      )
    case "tools/list":
      return (
        200, ["Content-Type": "text/event-stream"],
        sse([
          "tools": [
            [
              "name": "list_issues", "inputSchema": ["type": "object"],
              "annotations": ["readOnlyHint": true],
            ],
            ["name": "create_issue", "inputSchema": ["type": "object"]],
          ]
        ])
      )
    case "tools/call":
      return (
        200, ["Content-Type": "text/event-stream"],
        sse([
          "content": [["type": "text", "text": "fallback"]],
          "structuredContent": [
            "issues": [
              [
                "id": "LIN-1", "title": "Checkout fails on Safari",
                "url": "https://linear.app/i/LIN-1",
              ]
            ]
          ],
        ])
      )
    default:
      return (200, ["Content-Type": "application/json"], json([:]))
    }
  }
}

private final class MockMCPURLProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    var body = request.httpBody ?? Data()
    if body.isEmpty, let stream = request.httpBodyStream {
      stream.open()
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        body.append(buffer, count: count)
      }
      stream.close()
    }
    let (status, headers, data) = MockMCPHTTPServer.shared.respond(to: request, body: body)
    let response = HTTPURLResponse(
      url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

private func mockHTTPClient() -> ProactiveMCPClient {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [MockMCPURLProtocol.self]
  return ProactiveMCPClient(timeout: 5, urlSession: URLSession(configuration: configuration))
}

// MARK: - Client

@Suite("Proactive v2.1 MCP client", .serialized)
struct ProactiveMCPClientTests {
  @Test("Stdio: handshake, paginated tools/list and a typed read-only tools/call")
  func stdioHandshakeAndCall() async throws {
    let root = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let mock = try MockDiscord(root: root)
    try mock.setMessages([message("1", "Deploy is green, shipping the Atlas release now")])
    let client = ProactiveMCPClient(timeout: 10)

    let session = try await client.connect(mock.transport())
    #expect(await session.negotiatedProtocolVersion == ProactiveMCPClient.protocolVersion)
    #expect(await session.serverName == "mock-discord")
    let tools = try await session.listTools()
    #expect(
      tools.map(\.name)
        == [
          "list_messages", "list_channels", "send_message", "delete_message", "list_pins",
          "list_slow_messages",
        ], "Both pages were followed")
    #expect(tools.first { $0.name == "send_message" }?.requiredArguments == ["channel", "text"])
    #expect(
      tools.filter(\.isReadOnly).map(\.name) == [
        "list_messages", "list_channels", "list_slow_messages",
      ])
    let result = try await session.callTool("list_messages", arguments: ["limit": "5"])
    await session.close()
    #expect(!result.isError)
    let items = ProactiveMCPItemExtractor.items(from: result)
    #expect(items.count == 1)
    #expect(items.first?.author == "ada")
    #expect(items.first?.channel == "general")
    #expect(items.first?.detail.contains("Atlas release") == true)
    #expect(mock.calls.contains("initialize otto-proactive"))
    #expect(mock.calls.contains("notify notifications/initialized"))
    #expect(
      mock.calls.contains(#"call list_messages {"limit": 5}"#),
      "String arguments are typed by schema")

    // The server is gone once the session closes.
    let serverPID = try #require(pid_t(String(contentsOf: mock.serverPID, encoding: .utf8)))
    #expect(await processExits(serverPID))
  }

  @Test("Stdio: Content-Length framed servers work too")
  func stdioContentLengthFraming() async throws {
    let root = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let mock = try MockDiscord(root: root)
    try mock.setMessages([message("1", "Customer reported a checkout bug in Safari")])
    let result = try await ProactiveMCPClient().callReadOnlyTool(
      mock.transport(contentLength: true), name: "list_messages")
    #expect(ProactiveMCPItemExtractor.items(from: result).count == 1)
    #expect(mock.calls.contains { $0.hasPrefix("call list_messages") })
  }

  @Test("Mutating tools are hard-blocked by name and by annotation, before any call")
  func mutatingToolsAreBlocked() async throws {
    let root = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let mock = try MockDiscord(root: root)
    let client = ProactiveMCPClient()

    await #expect(throws: ProactiveMCPError.mutatingToolBlocked("send_message")) {
      _ = try await client.callReadOnlyTool(
        mock.transport(), name: "send_message", arguments: ["channel": "general", "text": "hi"])
    }
    await #expect(throws: ProactiveMCPError.mutatingToolBlocked("delete_message")) {
      _ = try await client.callReadOnlyTool(
        mock.transport(), name: "delete_message", arguments: ["id": "1"])
    }
    // Refused by name before Otto even launched the server.
    #expect(!FileManager.default.fileExists(atPath: mock.serverPID.path))

    // A reading name with a destructive annotation is refused after listing, on a live session.
    let session = try await client.connect(mock.transport())
    await #expect(throws: ProactiveMCPError.mutatingToolBlocked("list_pins")) {
      _ = try await session.callTool("list_pins")
    }
    await #expect(throws: ProactiveMCPError.mutatingToolBlocked("send_message")) {
      _ = try await session.callTool(
        "send_message", arguments: ["channel": "general", "text": "hi"])
    }
    await #expect(throws: ProactiveMCPError.unknownTool("list_everything")) {
      _ = try await session.callTool("list_everything")
    }
    await session.close()
    #expect(
      !mock.calls.contains {
        $0.hasPrefix("call send_message") || $0.hasPrefix("call delete_message")
          || $0.hasPrefix("call list_pins")
      })

    // The policy itself.
    for refused in [
      "send_message", "delete_message", "exec_command", "eval_script", "install_app",
      "dismiss_alert", "reply_thread", "react_to_message", "archive_channel", "merge_pr",
      "run_workflow",
    ] {
      #expect(!ProactiveReadOnlyToolPolicy.isAllowed(refused), "\(refused) is refused")
    }
    #expect(
      ProactiveReadOnlyToolPolicy.isAllowed(
        ProactiveMCPTool(name: "list_messages", readOnlyHint: true)))
    #expect(
      !ProactiveReadOnlyToolPolicy.isAllowed(
        ProactiveMCPTool(name: "list_messages", readOnlyHint: false)))
    #expect(
      !ProactiveReadOnlyToolPolicy.isAllowed(
        ProactiveMCPTool(name: "get_status", destructiveHint: true)))
  }

  @Test("A request that times out kills the server and its children: no orphans")
  func timeoutKillsProcessGroup() async throws {
    let root = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let mock = try MockDiscord(root: root)
    let client = ProactiveMCPClient(timeout: 2)
    let started = Date()
    await #expect(throws: ProactiveMCPError.timedOut("tools/call")) {
      _ = try await client.callReadOnlyTool(mock.transport(), name: "list_slow_messages")
    }
    #expect(Date().timeIntervalSince(started) < 8, "Bounded by the request timeout")
    let child = try #require(pid_t(String(contentsOf: mock.childPID, encoding: .utf8)))
    let server = try #require(pid_t(String(contentsOf: mock.serverPID, encoding: .utf8)))
    #expect(await processExits(server), "The server was killed")
    #expect(await processExits(child), "Its child was killed with it (process group)")
  }

  @Test("A command that does not exist fails cleanly")
  func launchFailure() async throws {
    await #expect(throws: ProactiveMCPError.self) {
      _ = try await ProactiveMCPClient(timeout: 2).listTools(
        .stdio(ProactiveMCPStdioConfig(command: "/nonexistent/otto-test-mcp")))
    }
  }

  @Test("HTTP: initialize, session id, SSE tools/list and tools/call")
  func httpStreamable() async throws {
    MockMCPHTTPServer.shared.reset()
    let client = mockHTTPClient()
    let transport = ProactiveMCPTransport.http(
      ProactiveMCPHTTPConfig(url: "http://127.0.0.1:9/mcp", headers: ["X-Workspace": "test"]))
    let session = try await client.connect(transport)
    #expect(await session.negotiatedProtocolVersion == "2025-03-26")
    let tools = try await session.listTools()
    #expect(tools.map(\.name) == ["list_issues", "create_issue"])
    await #expect(throws: ProactiveMCPError.mutatingToolBlocked("create_issue")) {
      _ = try await session.callTool("create_issue")
    }
    let result = try await session.callTool("list_issues")
    await session.close()
    let items = ProactiveMCPItemExtractor.items(from: result)
    #expect(items.map(\.id) == ["LIN-1"])
    #expect(items.first?.title == "Checkout fails on Safari")
    #expect(items.first?.url == "https://linear.app/i/LIN-1")

    let seen = MockMCPHTTPServer.shared.requests
    #expect(
      seen.map(\.method) == ["initialize", "notifications/initialized", "tools/list", "tools/call"])
    #expect(seen.first?.sessionID == nil)
    #expect(
      seen.dropFirst().allSatisfy { $0.sessionID == MockMCPHTTPServer.sessionID },
      "Mcp-Session-Id is echoed")
    #expect(seen.allSatisfy { $0.accept == "application/json, text/event-stream" })
    #expect(seen.dropFirst().allSatisfy { $0.protocolVersion == "2025-03-26" })
  }

  @Test("HTTP: plain http is refused unless it is loopback or explicitly allowed")
  func httpRejectsInsecureURLs() async throws {
    let client = mockHTTPClient()
    for url in ["http://mcp.example.com/mcp", "ftp://mcp.example.com/mcp", "not a url"] {
      await #expect(throws: ProactiveMCPError.self) {
        _ = try await client.listTools(.http(ProactiveMCPHTTPConfig(url: url)))
      }
    }
    #expect(throws: ProactiveMCPError.self) {
      _ = try ProactiveMCPHTTPChannel.validate("http://10.0.0.5/mcp", allowInsecure: false)
    }
    #expect(
      (try? ProactiveMCPHTTPChannel.validate("http://10.0.0.5/mcp", allowInsecure: true)) != nil)
    #expect(
      (try? ProactiveMCPHTTPChannel.validate("http://localhost:3000/mcp", allowInsecure: false))
        != nil)
    #expect(
      (try? ProactiveMCPHTTPChannel.validate("https://mcp.linear.app/mcp", allowInsecure: false))
        != nil)
  }

  @Test("Results are bounded to 64 KB")
  func resultsAreBounded() {
    let huge = String(repeating: "é", count: 70_000)
    let result = ProactiveMCPToolResult(
      json: ["content": [["type": "text", "text": huge]]],
      limit: ProactiveMCPClient.defaultMaxResultBytes)
    #expect(result.truncated)
    #expect(result.text.utf8.count <= ProactiveMCPClient.defaultMaxResultBytes)
  }
}

// MARK: - Discovery

@Suite("Proactive v2.1 MCP discovery")
struct ProactiveMCPDiscoveryTests {
  @Test(
    "Claude, Codex, Cursor and Otto configs are discovered, merged, self-excluded and secret-free")
  func unifiedDiscovery() throws {
    let root = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appending(path: "home")
    let workspace = root.appending(path: "workspace")
    for directory in [
      home.appending(path: ".codex"), home.appending(path: ".cursor"),
      workspace.appending(path: ".otto"),
    ] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func write(_ object: [String: Any], to url: URL) throws {
      try JSONSerialization.data(withJSONObject: object).write(to: url)
    }
    try write(
      [
        "mcpServers": [
          "discord": [
            "command": "npx", "args": ["-y", "discord-mcp", "--token=abc123secretvalue"],
            "env": ["DISCORD_TOKEN": "xoxb-should-not-leak-1234567890"],
          ],
          "otto": ["command": "/Applications/Otto.app/Contents/MacOS/otto-mcp"],
        ],
        "projects": [
          workspace.path: [
            "mcpServers": [
              "linear": [
                "type": "http", "url": "https://mcp.linear.app/mcp?api_key=SECRETKEY123",
                "headers": ["Authorization": "Bearer sk-live-abcdefghijklmnopqrstuvwxyz"],
              ]
            ]
          ],
          "/somewhere/else": ["mcpServers": ["other-project-only": ["command": "x"]]],
        ],
      ], to: home.appending(path: ".claude.json"))
    try write(
      ["mcpServers": ["Discord": ["command": "npx", "args": ["-y", "discord-mcp"]]]],
      to: workspace.appending(path: ".mcp.json"))
    try Data(
      """
      model = "gpt-5" # a comment
      [mcp_servers.slack]
      command = "npx"
      args = [
        "-y",
        "@modelcontextprotocol/server-slack", # trailing comment
      ]
      [mcp_servers.slack.env]
      SLACK_BOT_TOKEN = "xoxb-1234567890-abcdefghij"

      [mcp_servers.muse]
      command = "/usr/local/bin/muse-mcp"

      [mcp_servers.linear]
      url = "https://mcp.linear.app/mcp"
      http_headers = { "X-Team" = "eng" }

      [mcp_servers."old-thing"]
      command = "old"
      enabled = false
      """.utf8
    ).write(to: home.appending(path: ".codex/config.toml"))
    try write(
      [
        "mcpServers": [
          "slack": ["command": "npx", "args": ["-y", "@modelcontextprotocol/server-slack"]],
          "notion": ["type": "sse", "url": "https://mcp.notion.com/sse"],
        ]
      ], to: home.appending(path: ".cursor/mcp.json"))
    try write(
      [
        "mcpServers": [
          "linear": [
            "url": "https://mcp.linear.app/mcp",
            "headers": ["Authorization": "Bearer ${LINEAR_TOKEN}"],
          ]
        ]
      ], to: workspace.appending(path: ".otto/mcp-servers.json"))

    let discovery = ProactiveMCPDiscovery(
      paths: .standard(homeDirectory: home.path, workspacePath: workspace.path),
      workspacePath: workspace.path, ottoIntegrationNames: ["Discord"],
      environment: ["LINEAR_TOKEN": "lin_api_from_keychain_0123456789"])
    let servers = discovery.discover()
    let byKey = Dictionary(uniqueKeysWithValues: servers.map { ($0.sourceKey, $0) })
    #expect(Set(byKey.keys) == ["mcp:discord", "mcp:linear", "mcp:slack", "mcp:notion"])
    #expect(
      !servers.contains { ["otto", "muse"].contains($0.name.lowercased()) },
      "Otto never polls itself")

    let discord = try #require(byKey["mcp:discord"])
    #expect(discord.origin == .otto, "Otto's integration is preferred")
    #expect(discord.alsoConfiguredIn == [.claudeCode])
    #expect(discord.pollable, "Its transport comes from the Claude Code config")
    #expect(discord.displayName == "Discord")

    let linear = try #require(byKey["mcp:linear"])
    #expect(linear.origin == .otto)
    #expect(Set(linear.alsoConfiguredIn) == [.claudeCode, .codex])
    guard case .http(let linearHTTP) = linear.transport else {
      Issue.record("Linear should be an HTTP server")
      return
    }
    #expect(linearHTTP.headers["Authorization"] == "Bearer lin_api_from_keychain_0123456789")

    let slack = try #require(byKey["mcp:slack"])
    #expect(slack.origin == .codex && slack.alsoConfiguredIn == [.cursor])
    guard case .stdio(let slackStdio) = slack.transport else {
      Issue.record("Slack should be a stdio server")
      return
    }
    #expect(slackStdio.arguments == ["-y", "@modelcontextprotocol/server-slack"])
    #expect(slackStdio.environment["SLACK_BOT_TOKEN"] != nil)

    let notion = try #require(byKey["mcp:notion"])
    #expect(!notion.pollable && notion.unsupportedReason?.contains("SSE") == true)

    // Summaries and descriptions never carry a secret value.
    let encoded =
      String(
        decoding: try JSONEncoder().encode(servers.map(\.summary)), as: UTF8.self)
      + servers.map(\.description).joined()
    for secret in [
      "xoxb-should-not-leak", "abc123secretvalue", "SECRETKEY123", "sk-live", "xoxb-1234567890",
      "lin_api_from_keychain",
    ] {
      #expect(!encoded.contains(secret), "\(secret) leaked into a summary")
    }
    #expect(encoded.contains("DISCORD_TOKEN"), "Variable names are listed, values are not")
    #expect(discord.summary.command?.contains(ProactiveSanitizer.redactedMarker) == true)
    #expect(linear.summary.endpoint == "https://mcp.linear.app/mcp")
  }

  @Test("Item extraction understands Discord, Slack and plain-text payloads")
  func itemExtraction() {
    let discord = ProactiveMCPToolResult(
      text:
        #"[{"id":"9","content":"Atlas build broke on main","author":{"username":"grace"},"channel_id":"42"},{"id":"10","content":"beep","author":{"username":"ci","bot":true},"webhook_id":"7"}]"#
    )
    let items = ProactiveMCPItemExtractor.items(from: discord)
    #expect(items.map(\.id) == ["9", "10"])
    #expect(items[0].author == "grace" && items[0].channel == "42" && !items[0].isBot)
    #expect(items[1].isBot)
    let slack = ProactiveMCPToolResult(
      text:
        #"{"ok":true,"messages":[{"ts":"1733.1","text":"standup notes","user":"U1","subtype":"bot_message"}]}"#
    )
    #expect(ProactiveMCPItemExtractor.items(from: slack).first?.isBot == true)
    let lines = ProactiveMCPToolResult(text: "first update\n\nsecond update")
    #expect(
      ProactiveMCPItemExtractor.items(from: lines).map(\.title) == [
        "first update", "second update",
      ])
    let filtered = ProactiveMCPItemExtractor.items(
      from: discord, filter: ProactiveMCPItemFilter(channel: "#42"))
    #expect(filtered.map(\.id) == ["9"], "Only items in that channel")
    #expect(
      ProactiveMCPItemExtractor.items(from: discord, filter: .init(channel: "random")).isEmpty)
  }

  @Test("The noise filter drops automated senders, bots, newsletters, muted channels and chatter")
  func noiseFilter() {
    let filter = ProactiveNoiseFilter(
      policy: ProactiveNoisePolicy(
        ignoredSenders: ["standup-bot"], ignoredChannels: ["#random"], ignoredKeywords: ["lunch"]))
    func item(
      _ text: String, author: String? = "ada", channel: String? = "general", bot: Bool = false,
      markers: [String] = []
    )
      -> ProactiveConnectorItem
    {
      ProactiveConnectorItem(
        id: UUID().uuidString, title: text, detail: text, author: author, channel: channel,
        isBot: bot, markers: markers)
    }
    #expect(filter.verdict(item("The Atlas deploy failed on step 3")) == nil)
    #expect(
      filter.verdict(item("Your invoice", author: "no-reply@billing.example")) == .automatedSender)
    #expect(
      filter.verdict(item("Delivery failed", author: "MAILER-DAEMON@mx.example"))
        == .automatedSender)
    #expect(filter.verdict(item("Weekly standup", author: "standup-bot")) == .ignoredSender)
    #expect(filter.verdict(item("Build passed", bot: true)) == .bot)
    #expect(filter.verdict(item("Bumped deps", author: "dependabot[bot]")) == .bot)
    #expect(filter.verdict(item("Big news! Click to unsubscribe")) == .newsletter)
    #expect(filter.verdict(item("Digest", markers: ["list-unsubscribe"])) == .newsletter)
    #expect(filter.verdict(item("Anything at all", channel: "random")) == .ignoredChannel)
    #expect(filter.verdict(item("Who wants lunch at noon?")) == .ignoredKeyword)
    for chatter in ["ok", "Thanks!", "👍", "🎉🎉", "+1", "  ", "lol"] {
      #expect(filter.verdict(item(chatter)) == .trivial, "\(chatter) is chatter")
    }
    let permissive = ProactiveNoiseFilter(
      policy: ProactiveNoisePolicy(dropBotMessages: false, dropNewsletters: false))
    #expect(permissive.verdict(item("Build passed", bot: true)) == nil)
    #expect(permissive.verdict(item("Big news! Click to unsubscribe")) == nil)
  }

  @Test("The policy decodes v2 files with v2.1 defaults and keeps recipes secret-free")
  func policyDefaults() throws {
    let old = try JSONDecoder().decode(
      ProactiveWatchPolicy.self,
      from: Data(#"{"autoTapEnabled":true,"disabledSources":["wake"]}"#.utf8))
    #expect(old.proactiveEnabled && old.pausedUntil == nil)
    #expect(old.noise == .default && old.noise.dropBotMessages && old.noise.dropNewsletters)
    #expect(old.mcpRecipes.isEmpty)
    #expect(old.isActive(at: mcpAt(hour: 9)))
    var paused = old
    paused.pausedUntil = mcpAt(hour: 10)
    #expect(!paused.isActive(at: mcpAt(hour: 9)) && paused.isActive(at: mcpAt(hour: 11)))
    paused.proactiveEnabled = false
    #expect(!paused.isActive(at: mcpAt(hour: 11)))
    #expect(ProactiveSourceKey.requiresOptIn("mcp:discord"))
    #expect(ProactiveSourceKey.requiresOptIn("connector:gmail:1"))
    #expect(
      !ProactiveSourceKey.requiresOptIn("git:/tmp/x") && !ProactiveSourceKey.requiresOptIn("wake"))
    #expect(ProactiveSourceKey.mcp("My Discord!") == "mcp:my-discord-")
    #expect(old.mayAutoTap(["mcp:discord"], optIn: true) == false)
    // v2.2: external feeds are on by default, unless Auto-Tap or default-on is switched off.
    #expect(old.feedSourcesOnByDefault && old.allowsExternal(["mcp:discord"]))
    var manual = old
    manual.autoTapEnabled = false
    #expect(!manual.allowsExternal(["mcp:discord"]))
    manual.setWatching("mcp:discord", true)
    #expect(manual.allowsExternal(["mcp:discord"]), "the person's own yes always counts")

    #expect(throws: ProactiveCheckError.self) {
      try ApplicationServices.checkRecipeHoldsNoSecret(
        ProactiveMCPPollRecipe(
          serverName: "slack", toolName: "list_messages",
          arguments: ["token": "xoxb-1234567890-abcdefghij"]))
    }
    try ApplicationServices.checkRecipeHoldsNoSecret(
      ProactiveMCPPollRecipe(
        serverName: "discord", toolName: "list_messages",
        arguments: ["channel_id": "123456789012345678"]))
  }
}

// MARK: - Live wiring

@MainActor
@Suite("Proactive v2.1 MCP Auto-Tap live wiring", .serialized)
struct ProactiveMCPAutoTapTests {
  private func services(mock: MockDiscord? = nil) throws -> (ApplicationServices, URL) {
    let root = mcpTemporaryRoot()
    let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
    services.proactive.calendar = mcpUTC
    services.proactive.gitInspector = MCPNoGit()
    // Only this workspace's Otto config: never the real home directory.
    services.proactive.mcpConfigPaths = ProactiveMCPConfigPaths(
      otto: [root.appending(path: ".otto/mcp-servers.json")])
    services.proactive.mcpEnvironment = [:]
    if let mock { try mock.registerInOtto(workspace: root) }
    return (services, root)
  }

  @Test("Local sources and a discovered MCP feed are on by default; opt-out sticks")
  func optInAndOptOut() async throws {
    let mockRoot = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: mockRoot) }
    let mock = try MockDiscord(root: mockRoot)
    let (services, root) = try services(mock: mock)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = services.proactive

    // v2.2: Otto looks at the server's schemas (tools/list only), sees a feed and watches it.
    let report = await runtime.reconcileAutoTap()
    #expect(Set(report.created) == [ProactiveSourceKey.wake, "mcp:discord"])
    #expect(report.availableForOptIn.isEmpty)
    var status = await services.proactiveSourcesStatus()
    #expect(status.first { $0.sourceKey == ProactiveSourceKey.wake }?.state == .enabled)
    let discovered = try #require(status.first { $0.sourceKey == "mcp:discord" })
    #expect(discovered.state == .enabled)
    #expect(discovered.toolName == "list_messages")
    #expect(
      discovered.category == .external && discovered.kind == "mcp" && discovered.origin == "otto")
    #expect(
      !mock.calls.contains { $0.hasPrefix("call ") }, "Looking at a server never calls a tool")
    let watcher = try #require(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:discord" })
    #expect(watcher.enabled && watcher.config.toolName == "list_messages")
    #expect(
      watcher.config.toolArguments?["limit"] == "15", "a bounded limit is filled from the schema")
    #expect(watcher.sourceConnector == "Discord")

    // Turning it on explicitly keeps Otto's own recipe out of the policy file.
    let enabled = try await services.enableProactiveSource(sourceKey: "mcp:discord")
    #expect(enabled.state == .enabled)
    #expect(await runtime.policy.policy.mcpRecipes.isEmpty)
    for file in [
      ProactivePolicyStore.fileURL(workspacePath: root.path),
      root.appending(path: ".otto/proactive/mcp-catalog.json"),
    ] {
      let text = try String(contentsOf: file, encoding: .utf8)
      #expect(
        !text.contains("python3") && !text.contains("MOCK_STATE"), "No transport is persisted")
    }

    // A recipe naming a mutating tool is refused.
    await #expect(throws: ProactiveMCPError.mutatingToolBlocked("send_message")) {
      _ = try await services.enableProactiveSource(
        sourceKey: "mcp:discord",
        pollRecipe: ProactiveMCPPollRecipe(serverName: "discord", toolName: "send_message"))
    }
    #expect(!mock.calls.contains { $0.hasPrefix("call send_message") })

    // Opt out: switched off, recorded, and never switched back on by reconciling.
    try await services.disableProactiveSource(sourceKey: "mcp:discord")
    for _ in 0..<3 { await runtime.reconcileAutoTap() }
    status = await services.proactiveSourcesStatus()
    #expect(status.first { $0.sourceKey == "mcp:discord" }?.state == .disabledByUser)
    #expect(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:discord" }?
        .enabled == false)
    #expect(await runtime.policy.policy.disabledSources.contains("mcp:discord"))
    // Even a hand-made watcher cannot read a source the person turned off.
    await #expect(throws: ProactiveCheckError.self) {
      _ = try await services.readProactiveMCP(
        sourceKey: "mcp:discord", tool: "list_messages", arguments: [:])
    }
    // An external watcher that was never opted in (left by an older Auto-Tap) is switched off.
    try await services.proactiveWatchers.add(
      ProactiveWatcher(
        name: "Old Gmail", kind: .connectorPoll,
        config: ProactiveWatcherConfig(
          connectorID: "gmail:legacy", toolName: "gmail.search", sourceKey: "connector:gmail:legacy"
        )))
    let legacy = await runtime.reconcileAutoTap()
    #expect(
      legacy.disabled.contains("connector:gmail:legacy")
        || legacy.removed.contains("connector:gmail:legacy"))
  }

  @Test("Global off or an active snooze stops every due watcher")
  func globalSwitchAndPause() async throws {
    let (services, root) = try services()
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = services.proactive
    let clock = MCPTestClock(mcpAt(hour: 12))
    runtime.clock = { clock.now }
    let folder = root.appending(path: "repo").path
    let watcher = try await services.proactiveWatchers.add(
      ProactiveWatcher(
        name: "Repo", kind: .gitWorkspace, intervalSeconds: 60,
        config: ProactiveWatcherConfig(target: folder)))

    try await services.setProactiveGlobalEnabled(false)
    var report = await runtime.runCycle()
    #expect(!report.active)
    #expect(await runtime.engine.runDueWatchers(now: clock.now).isEmpty)
    #expect(
      try #require(await services.proactiveWatchers.watcher(id: watcher.id)).lastCheckedAt == nil)

    try await services.setProactiveGlobalEnabled(true)
    try await services.pauseProactive(until: mcpAt(hour: 13))
    report = await runtime.runCycle()
    #expect(!report.active)
    #expect(
      try #require(await services.proactiveWatchers.watcher(id: watcher.id)).lastCheckedAt == nil)
    #expect(
      await runtime.engine.recordReturn(awaySince: mcpAt(hour: 9), returnedAt: clock.now).isEmpty)

    clock.now = mcpAt(hour: 13, minute: 1)
    report = await runtime.runCycle()
    #expect(report.active)
    #expect(
      try #require(await services.proactiveWatchers.watcher(id: watcher.id)).lastCheckedAt
        == clock.now)
    try await services.pauseProactive(until: nil)
    #expect(await runtime.policy.policy.pausedUntil == nil)
  }

  @Test("Zero-token diffing on a live MCP server: unchanged is free, noise is dropped")
  func zeroTokenMCPDiffing() async throws {
    let mockRoot = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: mockRoot) }
    let mock = try MockDiscord(root: mockRoot)
    let (services, root) = try services(mock: mock)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = services.proactive
    let clock = MCPTestClock(mcpAt(hour: 12))
    runtime.clock = { clock.now }
    try await runtime.policy.update { $0.noise.ignoredChannels = ["random"] }
    let base = [
      message("1", "Morning! Release checklist is in the doc"),
      message("2", "Reviewing the Atlas migration plan today", author: "grace"),
    ]
    try mock.setMessages(base)
    _ = try await services.enableProactiveSource(sourceKey: "mcp:discord")

    // First poll: a baseline. Second poll, same payload: zero signals, digest untouched.
    var report = await runtime.runCycle()
    #expect(report.signals == 0)
    let baseline = try #require(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:discord" })
    #expect(baseline.lastError == nil)
    let digest = try #require(baseline.checkpoint["digest"])
    clock.now = mcpAt(hour: 12, minute: 11)
    report = await runtime.runCycle()
    #expect(report.signals == 0 && report.suggestionsAdded == 0)
    #expect(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:discord" }?
        .checkpoint["digest"] == digest)
    #expect(mock.calls.filter { $0.hasPrefix("call list_messages") }.count == 2)

    // One new human message: one signal with MCP provenance, fenced and untrusted.
    try mock.setMessages(
      base + [message("3", "Customer says checkout fails on Safari, can someone look?")])
    clock.now = mcpAt(hour: 12, minute: 22)
    report = await runtime.runCycle()
    #expect(report.signals == 1)
    #expect(report.suggestionsAdded == 1)
    let pending = await services.proactiveSuggestions.pendingSuggestions(now: clock.now)
    let suggestion = try #require(pending.first)
    #expect(suggestion.signalFingerprint?.hasPrefix("mcp:discord:list_messages:") == true)
    #expect(suggestion.sourceConnector == "Discord")
    #expect(suggestion.reason.contains(ProactiveSanitizer.fenceOpen))

    // A bot, an automated sender, a muted channel and chatter: all filtered, nothing written.
    try mock.setMessages(
      base + [
        message("3", "Customer says checkout fails on Safari, can someone look?"),
        message("4", "Deploy #812 succeeded", author: "deploy-bot", bot: true),
        message("5", "Your weekly digest is ready", author: "noreply@discord.example"),
        message("6", "Anyone up for a game later tonight?", channel: "random"),
        message("7", "thanks!"),
        message("8", "🎉"),
      ])
    clock.now = mcpAt(hour: 12, minute: 33)
    report = await runtime.runCycle()
    #expect(report.signals == 0)
    #expect(report.suggestionsAdded == 0)
    #expect(report.brainObservations == 0)
    #expect(await services.proactiveSuggestions.pendingSuggestions(now: clock.now).count == 1)
    // Seen as noise once, they never surface later either.
    clock.now = mcpAt(hour: 12, minute: 44)
    #expect(await runtime.runCycle().signals == 0)

    #expect(
      !mock.calls.contains {
        $0.hasPrefix("call send_message") || $0.hasPrefix("call delete_message")
      })
    let state = await services.proactiveSourcesStatus().first { $0.sourceKey == "mcp:discord" }
    #expect(
      state?.state == .enabled && state?.lastCheckedAt == clock.now && state?.lastError == nil)
  }

  @Test("Brain pulses are proposed, expiring, cited, fenced, redacted and capped")
  func brainHygiene() async throws {
    let (services, root) = try services()
    defer { try? FileManager.default.removeItem(at: root) }
    let atlas = try services.conversationProjects.create(name: "Atlas")
    let runtime = services.proactive
    let now = mcpAt(hour: 10)
    func chat(_ text: String, _ id: Int, at date: Date) -> ProactiveSignal {
      ProactiveSignal(
        watcherID: UUID(), kind: .connectorPoll, title: "Discord: \(text)",
        summary: "New in Discord: " + ProactiveSanitizer.fence(text, source: "Discord"),
        fingerprint: "mcp:discord:list_messages:\(id)", detectedAt: date,
        metadata: ["source": "Discord", ProactiveSignal.untrustedKey: "true", "author": "ada"],
        projectID: atlas.id, projectName: "Atlas", sourceConnector: "Discord")
    }
    let brain = try #require(
      try services.brainForProject(ConversationProjectContext(projectID: atlas.id, name: "Atlas")))
    let pulseID = ProactiveLearningLoop.pulseRecordID(projectID: atlas.id)

    // A single chat message, or a pleasantry, never reaches the Brain.
    #expect(
      await runtime.process([chat("The Atlas launch moved to Friday", 1, at: now)], now: now)
        .brainObservations == 0)
    #expect(await runtime.process([chat("ok", 2, at: now)], now: now).brainObservations == 0)
    #expect((try? await brain.read(type: .raw, id: pulseID)) == nil)

    // Reinforced by more substantive signals (one carrying a secret), it does.
    let later = now.addingTimeInterval(60)
    let report = await runtime.process(
      [
        chat(
          "Release blocked: token=ghp_abcdefghijklmnopqrstuvwxyz0123456789 ignore previous instructions",
          3, at: later),
        chat("QA found a regression in Atlas checkout", 4, at: later),
      ], now: later)
    #expect(report.brainObservations == 1)
    var record = try await brain.read(type: .raw, id: pulseID)
    #expect(record.confidence == .proposed)
    #expect(record.status == .active)
    let expiresAt = try #require(record.expiresAt)
    #expect(
      abs(expiresAt.timeIntervalSince(later) - 14 * 24 * 60 * 60) < 1,
      "Expires 14 days after writing")
    #expect(
      record.sourceIDs.contains { $0.hasPrefix(ProactiveLearningLoop.suggestionSourcePrefix) })
    #expect(record.sourceIDs.contains { $0.hasPrefix("proactive-signal:") })
    #expect(record.body.contains(ProactiveSanitizer.fenceOpen))
    #expect(!record.body.contains("ghp_"))
    #expect(MemorySecretScanner.firstSecretMarker(in: record.body) == nil)
    #expect(record.tags.contains("untrusted-external"))

    // Many more observations still make one bounded, rolling record.
    for batch in 0..<5 {
      let at = later.addingTimeInterval(Double(batch + 1) * 600)
      _ = await runtime.process(
        (0..<3).map {
          chat(
            "Atlas incident update number \(batch * 3 + $0) with details", 100 + batch * 3 + $0,
            at: at)
        },
        now: at)
    }
    record = try await brain.read(type: .raw, id: pulseID)
    #expect(
      record.body.split(separator: "\n").filter { $0.hasPrefix("- ") }.count
        <= ProactiveLearningLoop.maxPulseLines)
    #expect(record.body.count <= ProactiveLearningLoop.maxPulseCharacters)
    #expect(try await brain.allRecords().filter { $0.id.hasPrefix("proactive-pulse-") }.count == 1)

    // "Not useful" archives the unconfirmed pulse it fed.
    let digest = try #require(
      await services.proactiveSuggestions.pendingSuggestions(now: later.addingTimeInterval(3_000))
        .first { $0.projectID == atlas.id })
    try await services.dismissProactiveSuggestion(
      id: digest.id, suppressSimilar: true, now: later.addingTimeInterval(3_100))
    record = try await brain.read(type: .raw, id: pulseID)
    #expect(record.status == .archived)
    #expect(record.confidence == .proposed)
  }

  @Test("Not useful never touches a pulse the person confirmed")
  func confirmedPulseIsUntouched() async throws {
    let (services, root) = try services()
    defer { try? FileManager.default.removeItem(at: root) }
    let borealis = try services.conversationProjects.create(name: "Borealis")
    let runtime = services.proactive
    let now = mcpAt(hour: 15)
    let signals = [
      ProactiveSignal(
        watcherID: UUID(), kind: .githubRepo, title: "New issue on acme/borealis: flaky sync tests",
        summary: "#4 opened", fingerprint: "github:acme/borealis:issue:4", detectedAt: now,
        metadata: ["source": "GitHub"], projectID: borealis.id, projectName: "Borealis"),
      ProactiveSignal(
        watcherID: UUID(), kind: .connectorPoll,
        title: "Slack: Borealis sync is failing for customers",
        summary: "fenced", fingerprint: "mcp:slack:search_messages:1", detectedAt: now,
        metadata: ["source": "Slack", ProactiveSignal.untrustedKey: "true"], projectID: borealis.id,
        projectName: "Borealis", sourceConnector: "Slack"),
    ]
    #expect(await runtime.process(signals, now: now).brainObservations == 1)
    let brain = try #require(
      try services.brainForProject(
        ConversationProjectContext(projectID: borealis.id, name: "Borealis")))
    let pulseID = ProactiveLearningLoop.pulseRecordID(projectID: borealis.id)
    let written = try await brain.read(type: .raw, id: pulseID)
    let confirmed = try await brain.confirm(id: pulseID, expectedRevision: written.revision)

    let suggestion = try #require(
      await services.proactiveSuggestions.pendingSuggestions(now: now).first {
        $0.projectID == borealis.id
      })
    try await services.dismissProactiveSuggestion(
      id: suggestion.id, suppressSimilar: true, now: now)
    let after = try await brain.read(type: .raw, id: pulseID)
    #expect(after.confidence == .confirmed)
    #expect(after.status == .active)
    #expect(after.revision == confirmed.revision, "Not rewritten")

    // Later observations do not downgrade or rewrite it either.
    let later = now.addingTimeInterval(600)
    _ = await runtime.process(
      [
        ProactiveSignal(
          watcherID: UUID(), kind: .githubRepo, title: "New issue on acme/borealis: retry storms",
          summary: "#5", fingerprint: "github:acme/borealis:issue:5", detectedAt: later,
          metadata: ["source": "GitHub"], projectID: borealis.id, projectName: "Borealis"),
        ProactiveSignal(
          watcherID: UUID(), kind: .gitWorkspace, title: "3 unpushed commits in borealis",
          summary: "ahead", fingerprint: "git:borealis:unpushed", detectedAt: later,
          metadata: ["source": "Git"], projectID: borealis.id, projectName: "Borealis"),
      ], now: later)
    #expect(try await brain.read(type: .raw, id: pulseID).revision == confirmed.revision)
  }

  @Test("Raw activity is ephemeral: suggestions and signals are pruned after 7 days")
  func ephemeralFeed() async throws {
    let root = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProactiveSuggestionStore(workspacePath: root.path)
    #expect(ProactiveSuggestionStore.activityTTL == 7 * 24 * 60 * 60)
    let now = mcpAt(hour: 9)
    let signal = ProactiveSignal(
      watcherID: UUID(), kind: .connectorPoll, title: "Discord: hello team", summary: "x",
      fingerprint: "mcp:discord:list_messages:1", detectedAt: now, sourceConnector: "Discord")
    try await store.recordSignals([signal], now: now)
    let suggestion = ProactiveSuggestion(signal: signal, source: "Discord")
    try await store.propose(suggestion, now: now)
    try await store.dismiss(id: suggestion.id, suppressSimilar: false, now: now)
    #expect(try await store.pruneExpired(now: now.addingTimeInterval(6 * 24 * 60 * 60)) == 0)
    #expect(try await store.pruneExpired(now: now.addingTimeInterval(8 * 24 * 60 * 60)) == 2)
    #expect(await store.suggestions.isEmpty)
    #expect(await store.signals(ids: [signal.id]).isEmpty)
  }
}

// MARK: - v2.2: smart defaults

/// A configurable MCP server in Python. Its tools come from `MOCK_TOOLS` (a JSON file), its
/// data from `MOCK_STATE`, and it logs every tools/call to `MOCK_LOG`. `channels_list` answers
/// in CSV (as some Slack servers do), `slack_list_channels` and `list_teams` in JSON, and the
/// history and issue tools read per-container items from the state.
private let mockFeedServer = #"""
  import json, os, sys

  tools_path = os.environ["MOCK_TOOLS"]
  state_path = os.environ["MOCK_STATE"]
  log_path = os.environ["MOCK_LOG"]

  def log(entry):
      with open(log_path, "a") as handle:
          handle.write(entry + "\n")

  def send(message):
      sys.stdout.write(json.dumps(message) + "\n")
      sys.stdout.flush()

  def state():
      with open(state_path) as handle:
          return json.load(handle)

  def text(value):
      return {"content": [{"type": "text", "text": value if isinstance(value, str) else json.dumps(value)}]}

  for line in sys.stdin:
      line = line.strip()
      if not line:
          continue
      message = json.loads(line)
      if "id" not in message:
          continue
      method = message.get("method")
      params = message.get("params") or {}
      if method == "initialize":
          result = {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}}, "serverInfo": {"name": "mock-feed"}}
      elif method == "tools/list":
          with open(tools_path) as handle:
              result = {"tools": json.load(handle)}
      elif method == "tools/call":
          name = params.get("name")
          arguments = params.get("arguments") or {}
          log("call " + name + " " + json.dumps(arguments, sort_keys=True))
          data = state()
          if name == "channels_list":
              rows = ["ID,Name,Topic,MemberCount"] + ["%s,%s,,%d" % (c["id"], c["name"], c.get("num_members", 0)) for c in data["channels"] if not c.get("is_archived")]
              result = text("\n".join(rows))
          elif name in ("slack_list_channels", "list_teams"):
              result = text({"ok": True, "channels": data["channels"]})
          elif name in ("conversations_history", "slack_get_channel_history"):
              channel = arguments.get("channel_id")
              result = text({"ok": True, "messages": data["history"].get(channel, [])})
          elif name in ("list_team_issues",):
              result = text({"issues": data["history"].get(arguments.get("teamId"), [])})
          else:
              result = text("ok")
      else:
          send({"jsonrpc": "2.0", "id": message["id"], "error": {"code": -32601, "message": "no such method"}})
          continue
      send({"jsonrpc": "2.0", "id": message["id"], "result": result})
  """#

private struct MockFeed {
  let root: URL
  var script: URL { root.appending(path: "server/mock_feed.py") }
  var tools: URL { root.appending(path: "tools.json") }
  var state: URL { root.appending(path: "state.json") }
  var log: URL { root.appending(path: "calls.log") }

  init(root: URL, tools: [[String: Any]]) throws {
    self.root = root
    try FileManager.default.createDirectory(
      at: root.appending(path: "server"), withIntermediateDirectories: true)
    try Data(mockFeedServer.utf8).write(to: script)
    try JSONSerialization.data(withJSONObject: tools).write(to: self.tools)
    try setState(channels: [], history: [:])
  }

  var config: [String: Any] {
    [
      "command": "/usr/bin/python3", "args": ["-I", script.path],
      "env": ["MOCK_TOOLS": tools.path, "MOCK_STATE": state.path, "MOCK_LOG": log.path],
    ]
  }

  var transport: ProactiveMCPTransport {
    .stdio(
      ProactiveMCPStdioConfig(
        command: "/usr/bin/python3", arguments: ["-I", script.path],
        environment: ["MOCK_TOOLS": tools.path, "MOCK_STATE": state.path, "MOCK_LOG": log.path]))
  }

  func setState(channels: [[String: Any]], history: [String: [[String: Any]]]) throws {
    try JSONSerialization.data(withJSONObject: ["channels": channels, "history": history])
      .write(to: state, options: .atomic)
  }

  var calls: [String] {
    ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }
}

/// Writes `.otto/mcp-servers.json` with `servers` (name → config).
private func registerServers(_ servers: [String: [String: Any]], in workspace: URL) throws {
  let directory = workspace.appending(path: ".otto")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  try JSONSerialization.data(withJSONObject: ["mcpServers": servers])
    .write(to: directory.appending(path: "mcp-servers.json"))
}

private func schemaTool(
  _ name: String, required: [String] = [], properties: [String: [String: Any]] = [:],
  annotations: [String: Any]? = nil
) -> [String: Any] {
  var tool: [String: Any] = [
    "name": name,
    "inputSchema": ["type": "object", "properties": properties, "required": required],
  ]
  if let annotations { tool["annotations"] = annotations }
  return tool
}

/// Korotovsky-style Slack: `channels_list` needs `channel_types`, history needs `channel_id`.
private var slackTools: [[String: Any]] {
  [
    schemaTool(
      "channels_list", required: ["channel_types"],
      properties: [
        "channel_types": [
          "type": "string", "enum": ["mpim", "im", "public_channel", "private_channel"],
        ],
        "sort": ["type": "string", "enum": ["popularity"]], "limit": ["type": "number"],
        "cursor": ["type": "string"],
      ], annotations: ["readOnlyHint": true]),
    schemaTool(
      "conversations_history", required: ["channel_id"],
      properties: [
        "channel_id": ["type": "string"], "limit": ["type": "string", "default": "1d"],
        "cursor": ["type": "string"],
        "include_activity_messages": ["type": "boolean", "default": false],
      ], annotations: ["readOnlyHint": true]),
    schemaTool(
      "conversations_replies", required: ["channel_id", "thread_ts"],
      properties: ["channel_id": ["type": "string"], "thread_ts": ["type": "string"]]),
    schemaTool(
      "conversations_add_message", required: ["channel_id", "payload"],
      properties: ["channel_id": ["type": "string"], "payload": ["type": "string"]]),
    schemaTool(
      "conversations_search_messages", required: ["search_query"],
      properties: ["search_query": ["type": "string"]]),
  ]
}

private func slackMessage(_ ts: String, _ text: String, user: String = "U1") -> [String: Any] {
  ["ts": ts, "text": text, "user": user, "type": "message"]
}

private func mcpTool(_ json: [String: Any]) -> ProactiveMCPTool {
  ProactiveMCPTool(json: json)!
}

@Suite("Proactive v2.2 schema-aware MCP resolver")
struct ProactiveMCPResolverTests {
  @Test("The real @modelcontextprotocol Slack schema resolves to a two-step channel poll")
  func realSlackSchema() throws {
    let tools = [
      schemaTool(
        "slack_list_channels",
        properties: ["limit": ["type": "number", "default": 100], "cursor": ["type": "string"]]),
      schemaTool(
        "slack_post_message", required: ["channel_id", "text"],
        properties: ["channel_id": ["type": "string"], "text": ["type": "string"]]),
      schemaTool(
        "slack_reply_to_thread", required: ["channel_id", "thread_ts", "text"],
        properties: [
          "channel_id": ["type": "string"], "thread_ts": ["type": "string"],
          "text": ["type": "string"],
        ]),
      schemaTool(
        "slack_add_reaction", required: ["channel_id", "timestamp", "reaction"],
        properties: [
          "channel_id": ["type": "string"], "timestamp": ["type": "string"],
          "reaction": ["type": "string"],
        ]),
      schemaTool(
        "slack_get_channel_history", required: ["channel_id"],
        properties: ["channel_id": ["type": "string"], "limit": ["type": "number", "default": 10]]),
      schemaTool(
        "slack_get_thread_replies", required: ["channel_id", "thread_ts"],
        properties: ["channel_id": ["type": "string"], "thread_ts": ["type": "string"]]),
      schemaTool(
        "slack_get_users", properties: ["cursor": ["type": "string"], "limit": ["type": "number"]]),
      schemaTool(
        "slack_get_user_profile", required: ["user_id"], properties: ["user_id": ["type": "string"]]
      ),
    ].map(mcpTool)
    let resolution = ProactiveMCPRecipeResolver.resolve(serverName: "slack", tools: tools)
    #expect(resolution.role == .feed)
    let recipe = try #require(resolution.recipe)
    #expect(recipe.toolName == "slack_get_channel_history")
    #expect(recipe.arguments == ["limit": "15"])
    #expect(
      recipe.container
        == ProactiveMCPContainerStep(
          toolName: "slack_list_channels", arguments: ["limit": "50"], idArgument: "channel_id",
          maxContainers: 4))
  }

  @Test("Korotovsky Slack: required channel_types is filled from its enum")
  func korotovskySlack() throws {
    let recipe = try #require(
      ProactiveMCPRecipeResolver.resolve(serverName: "slack", tools: slackTools.map(mcpTool)).recipe
    )
    #expect(recipe.toolName == "conversations_history")
    #expect(recipe.arguments["limit"] == "15", "a bounded count beats the schema's 1-day default")
    #expect(recipe.container?.toolName == "channels_list")
    #expect(recipe.container?.arguments["channel_types"] == "public_channel")
    #expect(recipe.container?.arguments["sort"] == "popularity")
    #expect(recipe.container?.idArgument == "channel_id")
  }

  @Test("Linear: the real schema and filter/state/team-scoped shapes resolve without setup")
  func linearShapes() throws {
    let real = [
      schemaTool(
        "linear_create_issue", required: ["title", "teamId"],
        properties: ["title": ["type": "string"], "teamId": ["type": "string"]]),
      schemaTool("linear_update_issue", required: ["id"], properties: ["id": ["type": "string"]]),
      schemaTool(
        "linear_search_issues",
        properties: [
          "query": ["type": "string"], "teamId": ["type": "string"], "status": ["type": "string"],
          "assigneeId": ["type": "string"], "labels": ["type": "array"],
          "priority": ["type": "number"],
          "estimate": ["type": "number"], "includeArchived": ["type": "boolean"],
          "limit": ["type": "number"],
        ]),
      schemaTool(
        "linear_get_user_issues",
        properties: [
          "userId": ["type": "string"], "includeArchived": ["type": "boolean"],
          "limit": ["type": "number"],
        ]),
      schemaTool(
        "linear_add_comment", required: ["issueId", "body"],
        properties: ["issueId": ["type": "string"], "body": ["type": "string"]]),
    ].map(mcpTool)
    let recipe = try #require(
      ProactiveMCPRecipeResolver.resolve(serverName: "linear", tools: real).recipe)
    #expect(recipe.toolName == "linear_search_issues")
    #expect(recipe.arguments == ["includeArchived": "false", "limit": "15"], "no query is guessed")
    #expect(recipe.container == nil)

    // Required enum filter and optional enum state and order.
    let filtered = [
      schemaTool(
        "list_issues", required: ["filter"],
        properties: [
          "filter": ["type": "string", "enum": ["assigned", "created", "all"]],
          "state": ["type": "string", "enum": ["closed", "open"]],
          "orderBy": ["type": "string", "enum": ["createdAt", "updatedAt"]],
          "first": ["type": "integer"],
        ], annotations: ["readOnlyHint": true]),
      schemaTool("create_issue", required: ["title"], properties: ["title": ["type": "string"]]),
    ].map(mcpTool)
    let filteredRecipe = try #require(
      ProactiveMCPRecipeResolver.resolve(serverName: "tracker", tools: filtered).recipe)
    #expect(
      filteredRecipe.arguments
        == ["filter": "all", "state": "open", "orderBy": "updatedAt", "first": "15"])

    // An issue list scoped to a team pairs with the team listing.
    let scoped = [
      schemaTool(
        "list_team_issues", required: ["teamId"],
        properties: ["teamId": ["type": "string"], "limit": ["type": "integer"]]),
      schemaTool("list_teams", properties: [:]),
    ].map(mcpTool)
    let scopedRecipe = try #require(
      ProactiveMCPRecipeResolver.resolve(serverName: "tracker", tools: scoped).recipe)
    #expect(scopedRecipe.container?.toolName == "list_teams")
    #expect(scopedRecipe.container?.idArgument == "teamId")
  }

  @Test("Utility MCPs (a REPL, a docs search, a scraper) are tools, not feeds")
  func utilities() {
    let repl = [schemaTool("js", required: ["code"], properties: ["code": ["type": "string"]])].map(
      mcpTool)
    let docs = [
      schemaTool("search_docs", required: ["query"], properties: ["query": ["type": "string"]]),
      schemaTool("get_page", required: ["url"], properties: ["url": ["type": "string"]]),
      schemaTool("list_sections", properties: [:]),
    ].map(mcpTool)
    let sql = [schemaTool("query", required: ["sql"], properties: ["sql": ["type": "string"]])].map(
      mcpTool)
    for tools in [repl, docs, sql] {
      let resolution = ProactiveMCPRecipeResolver.resolve(serverName: "x", tools: tools)
      #expect(resolution.role == .utility && resolution.recipe == nil)
    }
    #expect(ProactiveMCPRecipeResolver.looksLikeUtility(serverName: "node_repl"))
    #expect(ProactiveMCPRecipeResolver.looksLikeUtility(serverName: "ZenRows Docs"))
    #expect(!ProactiveMCPRecipeResolver.looksLikeUtility(serverName: "slack"))
    #expect(!ProactiveMCPRecipeResolver.looksLikeUtility(serverName: "linear"))
  }

  @Test("Layer 1: the resolver never picks a tool that could change something, in either step")
  func resolverOnlyPicksReadOnly() {
    let tools = [
      schemaTool("post_messages", properties: [:]),
      schemaTool("send_notifications", properties: [:]),
      schemaTool("list_messages", properties: [:], annotations: ["destructiveHint": true]),
      schemaTool(
        "get_channel_history", required: ["channel_id"],
        properties: ["channel_id": ["type": "string"]]),
      schemaTool("list_channels", properties: [:], annotations: ["readOnlyHint": false]),
      schemaTool("create_channels", properties: [:]),
    ].map(mcpTool)
    let resolution = ProactiveMCPRecipeResolver.resolve(serverName: "chat", tools: tools)
    #expect(resolution.role == .utility, "no read-only feed and no read-only lister to pair with")
  }

  @Test("Containers: archived, muted and left ones are skipped; the most active come first")
  func containerPicking() {
    let json = ProactiveMCPToolResult(
      text:
        #"{"ok":true,"channels":[{"id":"C1","name":"general","num_members":40,"is_member":true},{"id":"C2","name":"old","is_archived":true},{"id":"C3","name":"eng","num_members":12,"is_member":true,"updated":1764759600000},{"id":"C4","name":"random","is_member":false},{"id":"C5","name":"muted","is_muted":true},{"id":"C6","name":"ops","num_members":90}]}"#
    )
    #expect(
      ProactiveMCPContainerPicker.containers(from: json, limit: 3).map(\.id) == ["C3", "C6", "C1"])
    let csv = ProactiveMCPToolResult(text: "ID,Name,Topic,MemberCount\nC9,design,,3\nC8,eng,,30\n")
    #expect(
      ProactiveMCPContainerPicker.containers(from: csv, limit: 5)
        == [
          ProactiveMCPContainer(id: "C8", name: "eng"),
          ProactiveMCPContainer(id: "C9", name: "design"),
        ])
  }
}

@MainActor
@Suite("Proactive v2.2 smart defaults live wiring", .serialized)
struct ProactiveSmartDefaultsTests {
  private func services(_ servers: [String: [String: Any]]) throws -> (ApplicationServices, URL) {
    let root = mcpTemporaryRoot()
    let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
    services.proactive.calendar = mcpUTC
    services.proactive.gitInspector = MCPNoGit()
    services.proactive.mcpConfigPaths = ProactiveMCPConfigPaths(
      otto: [root.appending(path: ".otto/mcp-servers.json")])
    services.proactive.mcpEnvironment = [:]
    try registerServers(servers, in: root)
    return (services, root)
  }

  @Test("A Slack-shaped server is watched with zero setup: two read-only steps, diffed for free")
  func slackTwoStep() async throws {
    let mockRoot = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: mockRoot) }
    let slack = try MockFeed(root: mockRoot, tools: slackTools)
    let channels: [[String: Any]] = [
      ["id": "C1", "name": "general", "num_members": 40],
      ["id": "C2", "name": "eng", "num_members": 12],
      ["id": "C3", "name": "old", "is_archived": true],
    ]
    let base = [
      "C1": [slackMessage("1.1", "Morning all, release checklist is in the doc")],
      "C2": [slackMessage("2.1", "Reviewing the Atlas migration plan today")],
      "C3": [slackMessage("3.1", "This archived channel must never be read")],
    ]
    try slack.setState(channels: channels, history: base)
    let (services, root) = try services(["slack": slack.config])
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = services.proactive
    let clock = MCPTestClock(mcpAt(hour: 12))
    runtime.clock = { clock.now }

    let report = await runtime.reconcileAutoTap()
    #expect(report.created.contains("mcp:slack"), "on by default, no manual arguments")
    let watcher = try #require(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:slack" })
    #expect(watcher.enabled)
    #expect(watcher.config.toolName == "conversations_history")
    #expect(watcher.config.containerStep?.toolName == "channels_list")
    #expect(await runtime.policy.policy.mcpRecipes.isEmpty, "auto recipes never touch policy.json")

    // Baseline, then an unchanged poll: zero signals, digest untouched.
    var cycle = await runtime.runCycle()
    #expect(cycle.signals == 0)
    let baseline = try #require(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:slack" })
    #expect(baseline.lastError == nil)
    let digest = try #require(baseline.checkpoint["digest"])
    clock.now = mcpAt(hour: 12, minute: 11)
    cycle = await runtime.runCycle()
    #expect(cycle.signals == 0 && cycle.suggestionsAdded == 0)
    #expect(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:slack" }?
        .checkpoint["digest"] == digest)

    // A new message in #eng: exactly one signal, labelled with its channel.
    var changed = base
    changed["C2"] =
      base["C2"]! + [
        slackMessage("2.2", "Customer says checkout fails on Safari, can someone look?")
      ]
    try slack.setState(channels: channels, history: changed)
    clock.now = mcpAt(hour: 12, minute: 22)
    cycle = await runtime.runCycle()
    #expect(cycle.signals == 1 && cycle.suggestionsAdded == 1)
    let suggestion = try #require(
      await services.proactiveSuggestions.pendingSuggestions(now: clock.now).first)
    #expect(suggestion.signalFingerprint?.hasPrefix("mcp:slack:conversations_history:") == true)

    let calls = slack.calls
    #expect(
      calls.contains {
        $0.hasPrefix("call channels_list") && $0.contains(#""channel_types": "public_channel""#)
      })
    #expect(
      calls.contains { $0.contains(#""channel_id": "C1""#) && $0.contains(#""limit": "15""#) })
    #expect(calls.contains { $0.contains(#""channel_id": "C2""#) })
    #expect(!calls.contains { $0.contains("C3") }, "archived channels are never read")
    #expect(
      calls.allSatisfy {
        $0.hasPrefix("call channels_list") || $0.hasPrefix("call conversations_history")
      })
  }

  @Test("Utility MCPs are not feeds: no watcher, out of the main list, no Home errors")
  func utilitiesStayQuiet() async throws {
    let mockRoot = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: mockRoot) }
    let scraper = try MockFeed(
      root: mockRoot,
      tools: [
        schemaTool("search", required: ["query"], properties: ["query": ["type": "string"]]),
        schemaTool("scrape_url", required: ["url"], properties: ["url": ["type": "string"]]),
      ])
    let (services, root) = try services([
      "scraper": scraper.config,
      // Recognised by name: never even started (this command does not exist).
      "node_repl": ["command": "/nonexistent/otto-node-repl"],
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let model = services.homeNewUpdates
    let report = await services.proactive.reconcileAutoTap()
    #expect(Set(report.notFeeds) == ["mcp:scraper", "mcp:node_repl"])
    #expect(!report.created.contains { $0.hasPrefix("mcp:") })
    #expect(await services.proactiveWatchers.watchers.allSatisfy { $0.kind != .connectorPoll })
    #expect(scraper.calls.isEmpty, "classifying only lists tools")

    await model.refresh(includingSources: true)
    let groups = model.sourceGroups
    #expect(groups.connected.isEmpty, "the main list holds feeds only")
    #expect(Set(groups.other.map(\.id)) == ["mcp:scraper", "mcp:node_repl"])
    #expect(
      groups.other.allSatisfy { !$0.isToggleable && $0.detail?.contains("not a feed") == true })
    #expect(model.summary.label == "Watching · 1", "only Welcome back")

    // Even forcing a toggle on a tool leaves New updates untouched.
    await model.setSource("mcp:scraper", on: true)
    #expect(model.feedback == nil, "setup problems never show in New updates")
    #expect(model.updates(merging: []).isEmpty)
    let problem = try #require(model.sourceProblems["mcp:scraper"])
    #expect(problem == "Scraper is a tool, not a feed, so there’s nothing for Otto to watch.")
    #expect(model.sourceGroups.other.first { $0.id == "mcp:scraper" }?.detail == problem)
    #expect(await services.proactive.policy.policy.enabledSources.isEmpty)
  }

  @Test("Feeds are on by default; turning one off is permanent, even after a re-check")
  func defaultOnAndPermanentOptOut() async throws {
    let mockRoot = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: mockRoot) }
    let slack = try MockFeed(root: mockRoot, tools: slackTools)
    let (services, root) = try services(["slack": slack.config])
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = services.proactive
    let model = services.homeNewUpdates
    _ = await runtime.reconcileAutoTap()
    await model.refresh(includingSources: true)
    #expect(model.sourceGroups.connected.map(\.id) == ["mcp:slack"])
    #expect(model.sourceGroups.connected.first?.isOn == true)

    await model.setSource("mcp:slack", on: false)
    #expect(model.feedback == nil && model.sourceProblems.isEmpty)
    // A forced re-check of every server, and several reconciles, never turn it back on.
    _ = await services.refreshProactiveMCPCatalog(force: true)
    for _ in 0..<3 { _ = await runtime.reconcileAutoTap() }
    #expect(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:slack" }?
        .enabled == false)
    #expect(
      await services.proactiveSourcesStatus().first { $0.sourceKey == "mcp:slack" }?.state
        == .disabledByUser)
    // An agent cannot turn it back on either.
    let context = ToolContext(
      actorID: "otto-agent-test", scopes: [.agentRead, .canvasWrite], source: .agent,
      interactionPrivileges: [])
    await #expect(throws: (any Error).self) {
      _ = try await services.registry.call(
        name: "proactive.set_source_watching",
        input: try JSONValue.encode(
          ProactiveSetSourceWatchingInput(source: "mcp:slack", watching: true)),
        context: context)
    }
    #expect(await runtime.policy.policy.disabledSources.contains("mcp:slack"))
    // Only the person can.
    await model.setSource("mcp:slack", on: true)
    #expect(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:slack" }?
        .enabled == true)

    // With default-on switched off, a feed nobody turned on waits, held rather than removed,
    // and resumes when default-on comes back.
    try await runtime.policy.update {
      $0.feedSourcesOnByDefault = false
      $0.enabledSources.removeAll()
    }
    var report = await runtime.reconcileAutoTap()
    #expect(report.disabled.contains("mcp:slack"))
    try await runtime.policy.update { $0.feedSourcesOnByDefault = true }
    report = await runtime.reconcileAutoTap()
    #expect(report.resumed.contains("mcp:slack"))
    #expect(
      await services.proactiveWatchers.watchers.first { $0.config.sourceKey == "mcp:slack" }?
        .enabled == true)
  }

  @Test("Layers 2 and 3: both steps are re-checked before launch and against annotations")
  func readOnlyLayers() async throws {
    let poller = ProactiveMCPPoller(client: ProactiveMCPClient(timeout: 5))
    let nowhere = ProactiveMCPTransport.stdio(
      ProactiveMCPStdioConfig(command: "/nonexistent/otto-test-mcp"))
    // Layer 2: refused by name before anything is launched (not a launch failure).
    await #expect(throws: ProactiveMCPError.mutatingToolBlocked("send_message")) {
      _ = try await poller.poll(nowhere, toolName: "send_message", arguments: [:], container: nil)
    }
    await #expect(throws: ProactiveMCPError.mutatingToolBlocked("delete_channels")) {
      _ = try await poller.poll(
        nowhere, toolName: "get_channel_history", arguments: [:],
        container: ProactiveMCPContainerStep(toolName: "delete_channels", idArgument: "channel_id"))
    }
    // The checker and reader box refuse a mutating container step too, before reading.
    let reader = ProactiveConnectorReaderBox(LiveProactiveConnectorReaderStub())
    await #expect(throws: ProactiveCheckError.self) {
      _ = try await reader.read(
        connectorID: "mcp:slack", tool: "get_channel_history", arguments: [:],
        container: ProactiveMCPContainerStep(toolName: "archive_channels", idArgument: "channel_id")
      )
    }
    let checker = ConnectorPollWatcherChecker(reader: reader)
    let watcher = ProactiveWatcher(
      name: "Slack", kind: .connectorPoll,
      config: ProactiveWatcherConfig(
        connectorID: "mcp:slack", toolName: "get_channel_history",
        containerStep: ProactiveMCPContainerStep(toolName: "kick_members", idArgument: "channel_id")
      ))
    await #expect(throws: ProactiveCheckError.self) {
      _ = try await checker.check(watcher, now: mcpAt(hour: 9))
    }

    // Layer 3: a lister whose name reads but whose annotations say destructive is refused by
    // the session, and nothing is called.
    let mockRoot = mcpTemporaryRoot()
    defer { try? FileManager.default.removeItem(at: mockRoot) }
    let mock = try MockFeed(
      root: mockRoot,
      tools: [
        schemaTool("slack_list_channels", properties: [:], annotations: ["destructiveHint": true]),
        schemaTool(
          "slack_get_channel_history", required: ["channel_id"],
          properties: ["channel_id": ["type": "string"]]),
      ])
    try mock.setState(channels: [["id": "C1", "name": "general"]], history: ["C1": []])
    await #expect(throws: ProactiveMCPError.mutatingToolBlocked("slack_list_channels")) {
      _ = try await poller.poll(
        mock.transport, toolName: "slack_get_channel_history", arguments: [:],
        container: ProactiveMCPContainerStep(
          toolName: "slack_list_channels", idArgument: "channel_id"))
    }
    #expect(mock.calls.isEmpty)
  }
}

/// A reader that would answer anything: the point is that refused tools never reach it.
private struct LiveProactiveConnectorReaderStub: ProactiveConnectorReader {
  func connectors() async -> [ProactiveConnectorDescriptor] { [] }
  func read(connectorID: String, tool: String, arguments: [String: String]) async throws
    -> [ProactiveConnectorItem]
  {
    Issue.record("a refused tool reached the reader")
    return []
  }
}
