import Foundation
import OttoControl
import OttoHarness
import OttoModels
import OttoTools

private enum DirectRuntimeError: Error, LocalizedError {
  case invalidArguments(String)
  case missingAPIKey(String)

  var errorDescription: String? {
    switch self {
    case .invalidArguments(let detail): detail
    case .missingAPIKey(let provider):
      "\(provider) API key is missing. Add it in Otto Settings → Models, then retry."
    }
  }
}

private struct Options {
  var idle = false
  var prompt = ""
  var system = ""
  var backend = "openai"
  var model = "gpt-5.6"
  var effort: String?
  var resumeID: String?
  var permission = HarnessPermissionMode.workspaceWrite
  var workingDirectory = FileManager.default.currentDirectoryPath

  init(arguments: [String]) throws {
    var index = 0
    while index < arguments.count {
      let flag = arguments[index]
      switch flag {
      case "--idle": idle = true
      case "--prompt-base64": prompt = try Self.decode(Self.value(after: &index, in: arguments))
      case "--system-base64": system = try Self.decode(Self.value(after: &index, in: arguments))
      case "--backend": backend = try Self.value(after: &index, in: arguments)
      case "--model": model = try Self.value(after: &index, in: arguments)
      case "--effort": effort = try Self.value(after: &index, in: arguments)
      case "--permission":
        let raw = try Self.value(after: &index, in: arguments)
        guard let mode = HarnessPermissionMode(rawValue: raw) else {
          throw DirectRuntimeError.invalidArguments("Unknown permission mode: \(raw)")
        }
        permission = mode
      case "--working-directory":
        workingDirectory = try Self.value(after: &index, in: arguments)
      // Keep the old spelling so sessions created by the 0.1.22 direct runtime migrate cleanly.
      case "--session-id", "--previous-response-id":
        resumeID = try Self.value(after: &index, in: arguments)
      default: throw DirectRuntimeError.invalidArguments("Unknown option: \(flag)")
      }
      index += 1
    }
    if !idle, prompt.isEmpty {
      throw DirectRuntimeError.invalidArguments("A prompt is required")
    }
  }

  private static func value(after index: inout Int, in arguments: [String]) throws -> String {
    index += 1
    guard index < arguments.count else {
      throw DirectRuntimeError.invalidArguments("Missing value for \(arguments[index - 1])")
    }
    return arguments[index]
  }

  private static func decode(_ encoded: String) throws -> String {
    guard let data = Data(base64Encoded: encoded), let value = String(data: data, encoding: .utf8)
    else { throw DirectRuntimeError.invalidArguments("Invalid base64 argument") }
    return value
  }
}

private struct ControlToolExecutor: HarnessToolExecutor {
  let client: ControlClient
  let actualNames: [String: String]

  func execute(_ call: HarnessToolCall) async throws -> String {
    guard let actualName = actualNames[call.name] else {
      throw DirectRuntimeError.invalidArguments("Unknown Otto tool: \(call.name)")
    }
    let result: JSONValue
    do {
      result = try await client.callAsync(
        actualName,
        arguments: call.arguments,
        requestID: call.id,
        timeoutMilliseconds: 3_600_000)
    } catch ControlProtocolError.remote(let failure)
      where failure.code == "tool_error"
      && failure.message == ToolRegistryError.confirmationRequired(actualName).localizedDescription
    {
      // Like Claude Code and Codex through the otto-mcp bridge: ask on Otto's approval card (and
      // Telegram, when allowed), then run the exact same call only if the person approves.
      let approval = try await client.callAsync(
        AgentPermissionPrompt.toolName,
        arguments: .object(["tool_name": .string(actualName), "input": call.arguments]),
        timeoutMilliseconds: actualName == "browser.click"
          ? AgentPermissionPrompt.browserResponseTimeoutMilliseconds
          : AgentPermissionPrompt.responseTimeoutMilliseconds)
      guard approval["behavior"]?.stringValue == "allow" else {
        let reason = approval["message"]?.stringValue ?? "The user denied \(actualName) in Otto"
        return "Not done: \(reason). Do not retry this action unless the user asks again."
      }
      // The approval can take minutes; a turn stopped meanwhile must not still run the action.
      try Task.checkCancellation()
      result = try await client.callAsync(
        actualName,
        arguments: call.arguments,
        confirmed: true,
        requestID: "\(call.id)-approved",
        timeoutMilliseconds: 3_600_000)
    }
    guard let data = try? JSONEncoder().encode(result) else { return "null" }
    return String(decoding: data, as: UTF8.self)
  }
}

@main
private enum OttoOpenAIAgent {
  static func main() async {
    if CommandLine.arguments.dropFirst().contains("--version") {
      print("otto-openai-agent 3.0.0")
      return
    }
    do {
      let options = try Options(arguments: Array(CommandLine.arguments.dropFirst()))
      if options.idle {
        emit(["type": "thread.started", "thread_id": HarnessSession.makeID()])
        while readLine() != nil {}
        return
      }
      let turn = Task { try await run(options) }
      let signals = cancelOnTermination(turn)
      defer { for signal in signals { signal.cancel() } }
      try await turn.value
    } catch {
      emit(["type": "turn.failed", "message": error.localizedDescription])
      Foundation.exit(1)
    }
  }

  /// Otto stops a turn by signalling the process. Cancelling the turn lets the runner save a
  /// checkpoint of the tool work already done before the process exits.
  private static func cancelOnTermination(_ turn: Task<Void, any Error>)
    -> [any DispatchSourceSignal]
  {
    [SIGTERM, SIGINT].map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
      source.setEventHandler {
        turn.cancel()
        // Give the checkpoint a moment to reach disk, then exit as the signal intended.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Foundation.exit(128 + number) }
      }
      source.resume()
      return source
    }
  }

  private static func run(_ options: Options) async throws {
    let providerName = providerDisplayName(options.backend)
    let apiKey =
      (options.backend == "local"
      ? OttoEnvironment.value("MODEL_API_KEY")
      : (OttoEnvironment.value("MODEL_API_KEY") ?? OttoEnvironment.value("OPENAI_API_KEY")))?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard options.backend == "local" || !apiKey.isEmpty else {
      throw DirectRuntimeError.missingAPIKey(providerName)
    }

    let client = controlClient()
    let definitions = (try? await client?.listToolsAsync()) ?? []
    // Tools that need confirmation are offered too; ControlToolExecutor asks the person first.
    let callable = definitions.filter { !$0.isProviderInternal }
    let rawTools = callable.map {
      HarnessTool(name: $0.name, description: $0.description, inputSchema: $0.inputSchema)
    }
    let backend = try modelBackend(id: options.backend, apiKey: apiKey)
    let localTools = HarnessLocalTools(
      workingDirectory: URL(fileURLWithPath: options.workingDirectory, isDirectory: true),
      permissionMode: options.permission)
    // Built-in and catalog tools are named first so they keep their exact names; an Otto tool
    // that happens to share one is exposed with a suffix instead of shadowing it.
    let fixedTools = HarnessLocalTools.definitions + HarnessToolCatalog.metaTools
    let fixedNames = Set(fixedTools.map(\.name))
    let nameMap = HarnessToolNaming.safeNames(fixedTools + rawTools)
      .filter { !fixedNames.contains($0.key) }
    let definitionByName = Dictionary(
      rawTools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    let ottoTools = nameMap.compactMap { exposedName, actualName -> HarnessTool? in
      guard let definition = definitionByName[actualName] else { return nil }
      return HarnessTool(
        name: exposedName,
        description: definition.description,
        inputSchema: definition.inputSchema)
    }
    // Only the core Otto tools travel with every request; the rest are listed in the system
    // prompt and loaded on demand. Sorted so the prompt start stays reusable across turns.
    let catalog = HarnessToolCatalog(fixed: fixedTools, tools: ottoTools, actualNames: nameMap)
    let tools = await catalog.activeTools()
    let executor = HarnessCompositeExecutor(
      local: localTools,
      catalog: catalog,
      remote: client.map { ControlToolExecutor(client: $0, actualNames: nameMap) },
      actualNames: nameMap)
    let attachments = HarnessImages.extract(from: options.prompt)
    let isOttoSession = options.resumeID.map(HarnessSession.isOttoID) == true
    // Only the retired OpenAI-only helper emitted raw Responses API ids. Such an id is opaque to
    // every other provider, so switching model vendor must begin from Otto's canonical history.
    let legacyOpenAIResponseID =
      backend.providerID == "openai" && !isOttoSession
      ? options.resumeID : nil
    // Size compaction to the model actually picked: its provider listing first, then Otto's table.
    let windowResolver = HarnessContextWindowResolver()
    let contextWindow = await windowResolver.resolve(
      providerID: backend.providerID, modelID: options.model,
      modelsURL: modelsURL(backendID: options.backend), apiKey: apiKey)
    let request = HarnessTurnRequest(
      sessionID: isOttoSession ? options.resumeID : nil,
      legacyProviderResponseID: legacyOpenAIResponseID,
      providerID: backend.providerID,
      modelID: options.model,
      reasoningEffort: options.effort,
      systemInstructions: [
        options.system, localToolGuidance(options), catalogGuidance(catalog.catalogText),
      ]
      .filter { !$0.isEmpty }.joined(separator: "\n\n"),
      prompt: attachments.prompt,
      images: attachments.images,
      tools: tools,
      contextWindow: contextWindow.tokens,
      toolSet: catalog)
    let runner = HarnessRunner(sessionStore: HarnessSessionStore())
    let result = try await runner.run(
      request,
      backend: backend,
      toolExecutor: executor,
      onEvent: { event in
        switch event {
        case .sessionStarted(let sessionID):
          emit(["type": "thread.started", "thread_id": sessionID])
          emit(["type": "turn.started"])
        case .toolStarted(let name, let arguments):
          emit(["type": "item.completed", "item": toolItem(name, arguments, nameMap: nameMap)])
        case .compacted(let folded, let window):
          emit([
            "type": "item.completed",
            "item": [
              "type": "reasoning",
              "text":
                "Compacted \(folded) earlier messages into a summary to stay within "
                + "\(options.model)'s \(formattedTokens(window))-token context window.",
            ],
          ])
        case .contextOverflow(let promptTokens):
          windowResolver.learnOverflow(
            providerID: backend.providerID, modelID: options.model, promptTokens: promptTokens)
        case .retryingRequest(let attempt):
          emit([
            "type": "item.completed",
            "item": [
              "type": "reasoning",
              "text": "The connection to the model dropped. Trying again (\(attempt)).",
            ],
          ])
        case .textDelta(let delta):
          emit(["type": "agent_message.delta", "delta": delta])
        case .streamedTextDiscarded:
          emit(["type": "agent_message.reset"])
        case .forcedSynthesis:
          emit([
            "type": "item.completed",
            "item": [
              "type": "reasoning",
              "text":
                "Reached this turn's tool-round limit. Writing the answer from what was found.",
            ],
          ])
        case .continuingTruncatedReply(let attempt):
          emit([
            "type": "item.completed",
            "item": [
              "type": "reasoning",
              "text": "The reply hit the model's output limit. Continuing it (\(attempt)).",
            ],
          ])
        }
      })
    emit(["type": "item.completed", "item": ["type": "agent_message", "text": result.text]])
    var completed: [String: Any] = ["type": "turn.completed"]
    if let usage = result.usage {
      completed["usage"] = [
        "input_tokens": usage.inputTokens, "output_tokens": usage.outputTokens,
      ]
    }
    emit(completed)
  }

  /// How a tool call appears in Otto's activity log. Local commands and file changes use the
  /// same item types Codex does, so the chat shows them as Shell and Edit steps.
  private static func toolItem(_ name: String, _ arguments: JSONValue, nameMap: [String: String])
    -> [String: Any]
  {
    let path = arguments["path"]?.stringValue ?? ""
    switch name {
    case HarnessLocalTools.execCommand:
      return ["type": "command_execution", "command": arguments["command"]?.stringValue ?? ""]
    case HarnessLocalTools.editFile, HarnessLocalTools.writeFile:
      return ["type": "file_change", "path": path]
    case HarnessLocalTools.readFile, HarnessLocalTools.glob, HarnessLocalTools.grep:
      let subject = name == HarnessLocalTools.readFile ? path : arguments["pattern"]?.stringValue
      return [
        "type": "mcp_tool_call", "server": "local",
        "tool": [name, subject].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "),
      ]
    default:
      return ["type": "mcp_tool_call", "server": "otto", "tool": nameMap[name] ?? name]
    }
  }

  private static func catalogGuidance(_ catalog: String) -> String {
    guard !catalog.isEmpty else { return "" }
    return """
      More Otto tools are available but not loaded, to keep requests small. To use one, call \
      load_otto_tools with its name (or search_otto_tools with a few words), then call it; calling \
      a listed tool directly also works. Catalog:
      \(catalog)
      """
  }

  private static func localToolGuidance(_ options: Options) -> String {
    let access: String
    switch options.permission {
    case .readOnly:
      access =
        "This agent is read-only: read_file, glob and grep work; edit_file, write_file and exec_command are blocked."
    case .workspaceWrite:
      access =
        "edit_file and write_file may only change files inside the working directory; exec_command is allowed."
    case .unrestricted:
      access = "All six local tools are allowed."
    }
    return """
      Local tools: read_file, edit_file, write_file, glob, grep and exec_command run silently \
      on this Mac, with relative paths resolved against \(options.workingDirectory). \(access) \
      Use them for reading and editing files, searching, and short commands (builds, tests, git). \
      Reserve Otto's terminal.run for long-running background processes such as dev servers, or \
      for commands the person must interact with; never use terminal.run just to read a file or \
      run a quick command. Read a file before editing it.
      """
  }

  private static func modelBackend(id: String, apiKey: String) throws -> any HarnessModelBackend {
    switch id {
    case "openai":
      return OpenAIResponsesBackend(apiKey: apiKey)
    case "anthropic":
      return AnthropicMessagesBackend(apiKey: apiKey)
    case "xai":
      return OpenAIResponsesBackend(
        apiKey: apiKey,
        providerID: "xai",
        providerDisplayName: "xAI",
        endpoint: URL(string: "https://api.x.ai/v1/responses")!)
    case "local":
      guard let rawURL = OttoEnvironment.value("MODEL_BASE_URL") else {
        throw DirectRuntimeError.invalidArguments(
          "Configure the local server URL in Otto Settings → Models.")
      }
      let config = try LocalModelConfiguration(baseURL: rawURL, modelID: "local-model")
      return OpenAIChatCompletionsBackend(
        apiKey: apiKey, providerID: "local", providerDisplayName: "Local model",
        endpoint: config.completionsURL)
    default:
      // Moonshot, DeepSeek, Mistral, Groq, Gemini and OpenRouter share one compatible API.
      guard let vendor = OttoHarnessCompatibleVendor(rawValue: id) else {
        throw DirectRuntimeError.invalidArguments("Unknown model backend: \(id)")
      }
      return OpenAIChatCompletionsBackend(
        apiKey: apiKey, providerID: id, providerDisplayName: vendor.displayName,
        endpoint: vendor.chatCompletionsURL)
    }
  }

  /// Listings that report context sizes. OpenAI and xAI listings do not, so their windows come
  /// from Otto's table.
  private static func modelsURL(backendID: String) -> URL? {
    switch backendID {
    case "openai", "xai": return nil
    case "anthropic": return URL(string: "https://api.anthropic.com/v1/models?limit=1000")
    case "local":
      return OttoEnvironment.value("MODEL_BASE_URL").flatMap {
        try? LocalModelConfiguration(baseURL: $0, modelID: "local-model").modelsURL
      }
    default: return OttoHarnessCompatibleVendor(rawValue: backendID)?.modelsURL
    }
  }

  private static func formattedTokens(_ tokens: Int) -> String {
    tokens >= 1_000_000
      ? String(format: "%gM", (Double(tokens) / 100_000).rounded() / 10)
      : "\(Int((Double(tokens) / 1_000).rounded()))k"
  }

  private static func providerDisplayName(_ id: String) -> String {
    switch id {
    case "anthropic": "Anthropic"
    case "xai": "xAI"
    case "local": "Local model"
    default: OttoHarnessCompatibleVendor(rawValue: id)?.displayName ?? "OpenAI"
    }
  }

  private static func controlClient() -> ControlClient? {
    let environment = ProcessInfo.processInfo.environment
    guard let socket = OttoEnvironment.value("CONTROL_SOCKET", in: environment),
      let token = OttoEnvironment.value("CONTROL_TOKEN", in: environment)
    else { return nil }
    return ControlClient(
      socketPath: socket,
      token: token,
      sourceNodeID: OttoEnvironment.value("NODE_ID", in: environment).flatMap(
        UUID.init(uuidString:)),
      sourceCanvasID: OttoEnvironment.value("CANVAS_ID", in: environment).flatMap(
        UUID.init(uuidString:)))
  }

  private static func emit(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object),
      var line = String(data: data, encoding: .utf8)
    else { return }
    line.append("\n")
    FileHandle.standardOutput.write(Data(line.utf8))
  }
}
