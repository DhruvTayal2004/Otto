import Foundation
import OttoTools

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Backend for providers implementing the OpenAI Chat Completions message and tool-call shape.
/// Otto uses this for Moonshot/Kimi; provider-specific endpoints and names are explicit.
public struct OpenAIChatCompletionsBackend: HarnessModelBackend {
  public let providerID: String
  private let providerDisplayName: String
  private let apiKey: String
  private let endpoint: URL
  private let session: URLSession
  private let streams: Bool

  /// `streams` sends `stream: true` and reports text as it arrives; a server that rejects
  /// streaming is asked again without it.
  public init(
    apiKey: String,
    providerID: String,
    providerDisplayName: String,
    endpoint: URL,
    session: URLSession = .shared,
    streams: Bool = true
  ) {
    self.apiKey = apiKey
    self.providerID = providerID
    self.providerDisplayName = providerDisplayName
    self.endpoint = endpoint
    self.session = session
    self.streams = streams
  }

  public func complete(_ request: HarnessBackendRequest) async throws -> HarnessBackendResponse {
    let messages = try requestMessages(for: request)
    let urlRequest = try makeURLRequest(
      body: requestBody(for: request, messages: messages, stream: false))
    let (data, response) = try await session.data(for: urlRequest)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else { throw failure(status: status, body: data) }
    return try parseResponse(data, priorMessages: messages)
  }

  public func complete(
    _ request: HarnessBackendRequest, onTextDelta: @Sendable (String) -> Void
  ) async throws -> HarnessBackendResponse {
    guard streams else { return try await complete(request) }
    let messages = try requestMessages(for: request)
    let urlRequest = try makeURLRequest(
      body: requestBody(for: request, messages: messages, stream: true))
    var accumulator = ChatCompletionsStreamAccumulator()
    switch try await HarnessSSE.stream(
      urlRequest, session: session,
      onObject: { object in
        if let delta = try accumulator.ingest(object) { onTextDelta(delta) }
      })
    {
    case .completed:
      let data = try JSONSerialization.data(withJSONObject: accumulator.responseObject)
      return try parseResponse(data, priorMessages: messages)
    case .unsupported:
      return try await complete(request)
    case .httpError(let status, let body):
      if HarnessSSE.rejectedStreaming(status: status, body: body) {
        return try await complete(request)
      }
      throw failure(status: status, body: body)
    }
  }

  private func makeURLRequest(body: Data) -> URLRequest {
    var urlRequest = URLRequest(url: endpoint)
    urlRequest.httpMethod = "POST"
    if !apiKey.isEmpty {
      urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
    urlRequest.httpBody = body
    return urlRequest
  }

  private func failure(status: Int, body: Data) -> HarnessError {
    let message = HarnessSSE.errorMessage(body)
    // A session keeps the model it was started with, which a local server may since have
    // dropped or renamed; say how to switch rather than leave only the server's wording.
    let hint =
      providerID == "local" && [400, 401, 403, 404].contains(status)
        && message.lowercased().contains("model")
      ? " Pick another model from the model menu under the message box, or fetch the server's models in Settings → Models."
      : ""
    return HarnessError.providerRequestFailed(
      "\(providerDisplayName) request failed: \(message)\(hint)")
  }

  func requestBody(
    for request: HarnessBackendRequest, messages: [JSONValue]? = nil, stream: Bool = false
  ) throws -> Data {
    let messages = try messages ?? requestMessages(for: request)
    var body: [String: JSONValue] = [
      "model": .string(request.modelID),
      "messages": .array(messages),
    ]
    if stream {
      body["stream"] = .bool(true)
      // Usage arrives in a final chunk only when asked for. Mistral and some local servers
      // reject the option, so it is left off for them.
      if !["local", "mistral"].contains(providerID) {
        body["stream_options"] = .object(["include_usage": .bool(true)])
      }
    }
    if !request.tools.isEmpty {
      let names = HarnessToolNaming.safeNames(request.tools)
      body["tools"] = .array(
        request.tools.compactMap { tool in
          guard let name = names.first(where: { $0.value == tool.name })?.key else { return nil }
          return .object([
            "type": .string("function"),
            "function": .object([
              "name": .string(name),
              "description": .string(String(tool.description.prefix(1_024))),
              "parameters": tool.inputSchema,
            ]),
          ])
        })
    }
    return try HarnessJSON.stableEncoder.encode(JSONValue.object(body))
  }

  func parseResponse(_ data: Data, priorMessages: [JSONValue]) throws -> HarnessBackendResponse {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let choice = (object["choices"] as? [[String: Any]])?.first,
      let message = choice["message"] as? [String: Any]
    else {
      throw HarnessError.malformedProviderResponse(
        "\(providerDisplayName) returned malformed JSON.")
    }
    var calls: [HarnessToolCall] = []
    for item in message["tool_calls"] as? [[String: Any]] ?? [] {
      guard let id = item["id"] as? String,
        let function = item["function"] as? [String: Any],
        let name = function["name"] as? String
      else { continue }
      let arguments =
        (function["arguments"] as? String).flatMap {
          try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
        } ?? .object([:])
      calls.append(HarnessToolCall(id: id, name: name, arguments: arguments))
    }
    let content = message["content"] as? String ?? ""
    let continuationMessages = priorMessages + [try HarnessJSON.value(message)]
    return HarnessBackendResponse(
      providerContinuation: .object(["messages": .array(continuationMessages)]),
      text: content,
      toolCalls: calls,
      usage: HarnessTokenUsage.parse(object["usage"]),
      stopReason: HarnessStopReason.normalize(choice["finish_reason"] as? String))
  }

  private func requestMessages(for request: HarnessBackendRequest) throws -> [JSONValue] {
    switch request.input {
    case .conversation(let messages):
      return [
        .object(["role": .string("system"), "content": .string(request.systemInstructions)])
      ]
        + HarnessImages.messages(
          messages,
          textBlock: { .object(["type": .string("text"), "text": .string($0)]) },
          imageBlock: {
            .object([
              "type": .string("image_url"),
              "image_url": .object(["url": .string($0.dataURL)]),
            ])
          })
    case .toolResults(let results):
      guard case .object(let continuation) = request.providerContinuation,
        case .array(var messages) = continuation["messages"]
      else {
        throw HarnessError.malformedProviderResponse(
          "\(providerDisplayName) tool continuation is missing its assistant message.")
      }
      messages += results.map {
        .object([
          "role": .string("tool"),
          "tool_call_id": .string($0.callID),
          "content": .string($0.output),
        ])
      }
      return messages
    }
  }
}
