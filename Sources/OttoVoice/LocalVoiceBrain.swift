import Foundation
import OSLog
import OttoTools

private let brainLog = Logger(subsystem: "io.openotto.desktop", category: "Voice")

public enum LocalVoiceBrainEvent: Sendable, Equatable {
  /// More of the reply, as it is written.
  case text(String)
  /// A stretch of the reply has ended, usually because a tool is about to run.
  case pause
  /// The whole reply to the last request is complete.
  case finished
  case failed(String)
}

public enum LocalVoiceBrainError: Error, LocalizedError, Sendable {
  case assistantMissing
  case signedOut
  case couldNotStart(String)

  public var errorDescription: String? {
    switch self {
    case .assistantMissing:
      "Sign in to Claude Code on this Mac to use voice without an API key."
    case .signedOut:
      ClaudeCodeSignIn.message
    case .couldNotStart(let detail):
      "The assistant behind local voice could not start: \(detail)"
    }
  }
}

/// What does the thinking for the local voice engine.
public protocol LocalVoiceThinking: Sendable {
  var events: AsyncStream<LocalVoiceBrainEvent> { get }
  func start(tools: [ToolDefinition], call: @escaping LocalToolProtocol.Call) async throws
  func ask(_ text: String) async
  func interrupt() async
  func stop() async
}

public struct LocalVoiceBrainConfiguration: Sendable {
  public var executable: URL
  public var model: String
  public var instructions: String
  /// How long a request may get no reply at all before it is reported as failed.
  public var replyTimeout: Duration
  /// Asks Claude Code whether it is signed in before voice starts.
  public var checksSignIn: Bool

  public init(
    executable: URL, model: String = "haiku", instructions: String,
    replyTimeout: Duration = .seconds(20), checksSignIn: Bool = true
  ) {
    self.executable = executable
    self.model = model
    self.instructions = instructions
    self.replyTimeout = replyTimeout
    self.checksSignIn = checksSignIn
  }
}

/// Whether the Claude Code command-line tool on this Mac is signed in, and the words to use
/// when it is not. Voice thinks with that sign-in, so an expired one used to leave voice on
/// "thinking" with nothing on screen to say why.
public enum ClaudeCodeSignIn {
  public static let message =
    "Voice needs Claude Code to be signed in again. Open Terminal, type claude, press Return, then type /login."

  public enum Status: Sendable, Equatable {
    case signedIn
    case signedOut
    /// The tool did not say, so voice carries on and the reply timeout is the safety net.
    case unknown
  }

  /// Wording an expired or missing sign-in tends to leave in the assistant's own output.
  static func looksLikeSignInProblem(_ text: String) -> Bool {
    let lowered = text.lowercased()
    return [
      "oauth", "failed to authenticate", "not logged in", "please run /login", "/login",
      "unauthorized", "invalid api key", "session expired", "token expired",
    ].contains { lowered.contains($0) }
  }

  /// A sign-in problem becomes the plain sign-in message; any other message is left as it is.
  public static func plainMessage(forAssistantError text: String) -> String {
    looksLikeSignInProblem(text) ? message : text
  }

  /// Reads what `claude auth status` printed. Only a clear "not logged in" counts as signed out.
  static func status(fromOutput output: String) -> Status {
    guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(output.utf8)),
      let object = value.objectValue, case .bool(let loggedIn)? = object["loggedIn"]
    else { return .unknown }
    return loggedIn ? .signedIn : .signedOut
  }

  /// Asks the tool itself, with a short time limit so a stuck tool cannot hold voice up. Nothing
  /// here waits on the tool's pipe: a helper the tool left behind can keep that pipe open long
  /// after the tool is stopped, and waiting for it to close would stall voice (and a thread).
  public static func check(executable: URL, timeout: TimeInterval = 5) async -> Status {
    await withCheckedContinuation { continuation in
      let process = Process()
      process.executableURL = executable
      process.arguments = ["auth", "status", "--json"]
      process.environment = ClaudeCodeVoiceBrain.environment(ProcessInfo.processInfo.environment)
      let pipe = Pipe()
      process.standardOutput = pipe
      process.standardError = FileHandle.nullDevice
      process.standardInput = FileHandle.nullDevice
      let reader = pipe.fileHandleForReading
      let collected = LockedBuffer()
      let finish = LockedFlag()
      let conclude: @Sendable (Bool) -> Void = { timedOut in
        guard finish.setOnce() else { return }
        reader.readabilityHandler = nil
        try? reader.close()
        continuation.resume(
          returning: timedOut ? .unknown : ClaudeCodeSignIn.status(fromOutput: collected.text))
      }
      reader.readabilityHandler = { handle in
        let chunk = handle.availableData
        if chunk.isEmpty {
          handle.readabilityHandler = nil
        } else {
          collected.append(chunk)
        }
      }
      process.terminationHandler = { _ in
        // Give the last of its output a moment to arrive, then answer.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { conclude(false) }
      }
      do {
        try process.run()
      } catch {
        conclude(true)
        return
      }
      let running = process
      DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
        if running.isRunning { running.terminate() }
        conclude(true)
      }
    }
  }
}

/// Bytes one thread can add and another read.
final class LockedBuffer: @unchecked Sendable {
  private let lock = NSLock()
  private var data = Data()
  func append(_ chunk: Data) {
    lock.lock()
    data.append(chunk)
    lock.unlock()
  }
  var text: String {
    lock.lock()
    defer { lock.unlock() }
    return String(decoding: data, as: UTF8.self)
  }
}

/// A flag that only one caller gets to raise.
final class LockedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  /// Raises the flag and says whether this call was the one that raised it.
  func setOnce() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if value { return false }
    value = true
    return true
  }
}

/// Thinks with the person's own Claude Code sign-in, so local voice needs no API key.
///
/// One assistant process stays open for the whole conversation: starting a new one for every
/// sentence would add seconds of silence. It is given no tools of its own and no settings from
/// the Mac; the only things it can do are the Otto tools offered through `LocalToolBridge`.
public actor ClaudeCodeVoiceBrain: LocalVoiceThinking {
  public nonisolated let events: AsyncStream<LocalVoiceBrainEvent>
  private let continuation: AsyncStream<LocalVoiceBrainEvent>.Continuation
  private let configuration: LocalVoiceBrainConfiguration
  private var process: Process?
  private var input: FileHandle?
  private var bridge: LocalToolBridge?
  private var workDirectory: URL?
  private var readTask: Task<Void, Never>?
  /// Replies still on their way from requests that were interrupted; their text is not spoken.
  private var abandonedReplies = 0
  private var awaitingReply = false
  /// Gives up when the assistant says nothing at all after a request, so "thinking" can never
  /// run on forever. An expired or stuck sign-in makes it go quiet instead of failing.
  private var replyWatch: Task<Void, Never>?
  private var errorTask: Task<Void, Never>?
  /// The last of what the assistant wrote to its error output. It goes to the log, never to
  /// the screen.
  private var errorTail = ""

  public init(configuration: LocalVoiceBrainConfiguration) {
    self.configuration = configuration
    var continuation: AsyncStream<LocalVoiceBrainEvent>.Continuation!
    events = AsyncStream { continuation = $0 }
    self.continuation = continuation
  }

  public func start(tools: [ToolDefinition], call: @escaping LocalToolProtocol.Call) async throws {
    guard FileManager.default.isExecutableFile(atPath: configuration.executable.path) else {
      throw LocalVoiceBrainError.assistantMissing
    }
    if configuration.checksSignIn,
      await ClaudeCodeSignIn.check(executable: configuration.executable) == .signedOut
    {
      brainLog.error("Claude Code reports that it is signed out")
      throw LocalVoiceBrainError.signedOut
    }
    let bridge = try LocalToolBridge(tools: tools, call: call)
    try await bridge.start()
    self.bridge = bridge

    // The connection secret goes in a private file rather than on the command line, where any
    // process on the Mac could read it.
    let directory = FileManager.default.temporaryDirectory
      .appending(path: "otto-voice-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let settingsURL = directory.appending(path: "tools.json")
    let settings: JSONValue = .object([
      "mcpServers": .object([
        "otto": .object([
          "type": .string("http"),
          "url": .string(bridge.address),
          "headers": .object(["Authorization": .string("Bearer \(bridge.token)")]),
        ])
      ])
    ])
    try JSONEncoder().encode(settings).write(to: settingsURL, options: [.atomic])
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
    workDirectory = directory

    let process = Process()
    process.executableURL = configuration.executable
    process.arguments = Self.arguments(configuration: configuration, settings: settingsURL)
    process.currentDirectoryURL = directory
    process.environment = Self.environment(ProcessInfo.processInfo.environment)
    let stdin = Pipe()
    let stdout = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    let stderr = Pipe()
    process.standardError = stderr
    do {
      try process.run()
    } catch {
      throw LocalVoiceBrainError.couldNotStart(error.localizedDescription)
    }
    self.process = process
    input = stdin.fileHandleForWriting
    let errorHandle = stderr.fileHandleForReading
    errorTask = Task { [weak self] in
      do {
        for try await line in errorHandle.bytes.lines { await self?.noteError(line) }
      } catch {}
    }
    let handle = stdout.fileHandleForReading
    readTask = Task { [weak self] in
      do {
        for try await line in handle.bytes.lines {
          await self?.handle(line: line)
        }
      } catch {}
      await self?.ended()
    }
  }

  static func arguments(configuration: LocalVoiceBrainConfiguration, settings: URL) -> [String] {
    [
      "-p", "--input-format", "stream-json", "--output-format", "stream-json",
      "--include-partial-messages", "--verbose",
      "--model", configuration.model,
      "--system-prompt", configuration.instructions,
      // No file, shell or web tools: only what Otto offers through the bridge.
      "--tools", "",
      "--strict-mcp-config", "--mcp-config", settings.path,
      "--allowedTools", "mcp__otto",
      // Hooks, plugins and project instructions on this Mac must not shape a voice reply.
      "--setting-sources", "",
      "--disable-slash-commands", "--no-session-persistence",
    ]
  }

  /// Variables from a surrounding Claude Code or API session would point the assistant at the
  /// wrong account, so it starts from the person's own sign-in.
  static func environment(_ inherited: [String: String]) -> [String: String] {
    inherited.filter { key, _ in
      !(key.hasPrefix("CLAUDE") || key.hasPrefix("ANTHROPIC") || key.hasPrefix("OTTO_"))
    }
  }

  public func ask(_ text: String) async {
    if awaitingReply {
      abandonedReplies += 1
    }
    awaitingReply = true
    replyWatch?.cancel()
    let patience = configuration.replyTimeout
    replyWatch = Task { [weak self] in
      try? await Task.sleep(for: patience)
      guard !Task.isCancelled else { return }
      await self?.replyTookTooLong()
    }
    write([
      "type": .string("user"),
      "message": .object(["role": .string("user"), "content": .string(text)]),
    ])
  }

  private func noteError(_ line: String) {
    errorTail = String((errorTail + " " + line).suffix(400))
  }

  /// Why the assistant failed, in words for the person: the sign-in message when its own output
  /// points at the sign-in, otherwise `fallback`. The raw output goes to the log only.
  private func failureMessage(fallback: String) -> String {
    let tail = errorTail.trimmingCharacters(in: .whitespacesAndNewlines)
    if !tail.isEmpty { brainLog.error("assistant error output: \(tail, privacy: .private)") }
    return ClaudeCodeSignIn.looksLikeSignInProblem(tail) ? ClaudeCodeSignIn.message : fallback
  }

  private func replyTookTooLong() {
    guard awaitingReply else { return }
    awaitingReply = false
    abandonedReplies += 1
    write([
      "type": .string("control_request"),
      "request_id": .string(UUID().uuidString),
      "request": .object(["subtype": .string("interrupt")]),
    ])
    brainLog.error("assistant gave no reply in time")
    continuation.yield(
      .failed(
        failureMessage(
          fallback:
            "Claude did not answer in time. If this keeps happening, its sign-in may have expired: "
            + "open Terminal, type claude, press Return, then type /login. Then say that again.")
      ))
  }

  public func interrupt() async {
    guard awaitingReply else { return }
    awaitingReply = false
    abandonedReplies += 1
    write([
      "type": .string("control_request"),
      "request_id": .string(UUID().uuidString),
      "request": .object(["subtype": .string("interrupt")]),
    ])
  }

  public func stop() async {
    replyWatch?.cancel()
    replyWatch = nil
    errorTask?.cancel()
    errorTask = nil
    readTask?.cancel()
    readTask = nil
    try? input?.close()
    input = nil
    if process?.isRunning == true { process?.terminate() }
    process = nil
    bridge?.stop()
    bridge = nil
    if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    workDirectory = nil
    continuation.finish()
  }

  private func write(_ object: [String: JSONValue]) {
    guard let input, var data = try? JSONEncoder().encode(JSONValue.object(object)) else { return }
    data.append(0x0A)
    try? input.write(contentsOf: data)
  }

  private func handle(line: String) {
    guard let event = Self.parse(line) else { return }
    switch event {
    case .finished, .failed:
      if abandonedReplies > 0 {
        abandonedReplies -= 1
        return
      }
      replyWatch?.cancel()
      replyWatch = nil
      awaitingReply = false
      if case .failed(let message) = event {
        continuation.yield(.failed(ClaudeCodeSignIn.plainMessage(forAssistantError: message)))
      } else {
        continuation.yield(event)
      }
    case .text, .pause:
      guard abandonedReplies == 0, awaitingReply else { return }
      replyWatch?.cancel()
      replyWatch = nil
      continuation.yield(event)
    }
  }

  private func ended() async {
    guard process != nil else { return }
    // Its error output closes with it; wait a moment so the reason is not missed.
    if let errorTask {
      await withTaskGroup(of: Void.self) { group in
        group.addTask { await errorTask.value }
        group.addTask { try? await Task.sleep(for: .seconds(1)) }
        await group.next()
        group.cancelAll()
      }
    }
    guard process != nil else { return }
    replyWatch?.cancel()
    replyWatch = nil
    continuation.yield(
      .failed(
        failureMessage(
          fallback: "The assistant behind local voice stopped. Is Claude Code signed in?")))
  }

  /// Reads one line of the assistant's output stream.
  static func parse(_ line: String) -> LocalVoiceBrainEvent? {
    guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
      let object = value.objectValue, let type = object["type"]?.stringValue
    else { return nil }
    switch type {
    case "stream_event":
      guard let event = object["event"]?.objectValue, let kind = event["type"]?.stringValue
      else { return nil }
      if kind == "content_block_delta", let delta = event["delta"]?.objectValue,
        delta["type"]?.stringValue == "text_delta", let text = delta["text"]?.stringValue
      {
        return .text(text)
      }
      return kind == "content_block_stop" ? .pause : nil
    case "result":
      if case .bool(true)? = object["is_error"] {
        return .failed(object["result"]?.stringValue ?? "The assistant returned an error.")
      }
      return .finished
    default:
      return nil
    }
  }
}
