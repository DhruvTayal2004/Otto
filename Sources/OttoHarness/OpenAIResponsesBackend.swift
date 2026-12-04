import Foundation
import OttoTools

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public struct OpenAIResponsesBackend: HarnessModelBackend {
  public let providerID: String
  private let providerDisplayName: String
  private let apiKey: String
  private let endpoint: URL
  private let session: URLSession

  public init(
    apiKey: String,
    providerID: String = "openai",
    providerDisplayName: String = "OpenAI",
    endpoint: URL = URL(string: "https://api.openai.com/v1/responses")!,
    session: URLSession = .shared
  ) {
    self.apiKey = apiKey
    self.providerID = providerID
    self.providerDisplayName = providerDisplayName
    self.endpoint = endpoint
    self.session = session
  }

  public func complete(_ request: HarnessBackendRequest) async throws -> HarnessBackendResponse {
    let urlRequest = makeURLRequest(body: try requestBody(for: request))
    let (data, response) = try await session.data(for: urlRequest)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw failure(data)
    }
    return try parseResponse(data)
  }

  public func complete(
    _ request: HarnessBackendRequest, onTextDelta: @Sendable (String) -> Void
  ) async throws -> HarnessBackendResponse {
    let urlRequest = makeURLRequest(body: try requestBody(for: request, stream: true))
    var accumulator = ResponsesStreamAccumulator()
    switch try await HarnessSSE.stream(
      urlRequest, session: session,
      onObject: { object in
        if let delta = try accumulator.ingest(object) { onTextDelta(delta) }
      })
    {
    case .completed:
      guard let final = accumulator.finalResponse else {
        throw HarnessError.malformedProviderResponse(
          "\(providerDisplayName) ended the stream without a response.")
      }
      return try parseResponse(JSONSerialization.data(withJSONObject: final))
    case .unsupported:
      return try await complete(request)
    case .httpError(let status, let body):
      if HarnessSSE.rejectedStreaming(status: status, body: body) {
        return try await complete(request)
      }
      throw failure(body)
    }
  }

  private func makeURLRequest(body: Data) -> URLRequest {
    var urlRequest = URLRequest(url: endpoint)
    urlRequest.httpMethod = "POST"
    urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
    urlRequest.httpBody = body
    return urlRequest
  }

  private func failure(_ body: Data) -> HarnessError {
    HarnessError.providerRequestFailed(
      "\(providerDisplayName) request failed: \(HarnessSSE.errorMessage(body))")
  }

  public func requestBody(for request: HarnessBackendRequest, stream: Bool = false) throws -> Data
  {
    var input: [[String: Any]] = [
      ["role": "system", "content": request.systemInstructions]
    ]
    switch request.input {
    case .conversation(let messages):
      let encoded = HarnessImages.messages(
        messages,
        textBlock: { .object(["type": .string("input_text"), "text": .string($0)]) },
        imageBlock: {
          .object(["type": .string("input_image"), "image_url": .string($0.dataURL)])
        })
      input += try encoded.compactMap { try HarnessJSON.object($0) as? [String: Any] }
    case .toolResults(let results):
      input += results.map {
        ["type": "function_call_output", "call_id": $0.callID, "output": $0.output]
      }
    }

    var body: [String: Any] = [
      "model": request.modelID,
      "input": input,
      // Otto persists the canonical conversation. Provider storage is used only for continuation
      // within one tool-call round and for migration from legacy response identifiers.
      "store": true,
    ]
    if stream { body["stream"] = true }
    if case .string(let previousResponseID) = request.providerContinuation {
      body["previous_response_id"] = previousResponseID
    }
    if let reasoningEffort = request.reasoningEffort {
      body["reasoning"] = ["effort": reasoningEffort]
    }
    if !request.tools.isEmpty {
      let names = HarnessToolNaming.safeNames(request.tools)
      body["tools"] = try request.tools.compactMap { tool -> [String: Any]? in
        guard let exposedName = names.first(where: { $0.value == tool.name })?.key else {
          return nil
        }
        return [
          "type": "function",
          "name": exposedName,
          "description": String(tool.description.prefix(1_024)),
          "parameters": try jsonObject(tool.inputSchema),
          "strict": false,
        ]
      }
    }
    return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
  }

  public func parseResponse(_ data: Data) throws -> HarnessBackendResponse {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let responseID = object["id"] as? String
    else { throw HarnessError.malformedProviderResponse("OpenAI returned malformed JSON.") }
    var texts: [String] = []
    var calls: [HarnessToolCall] = []
    for item in object["output"] as? [[String: Any]] ?? [] {
      switch item["type"] as? String {
      case "message":
        for content in item["content"] as? [[String: Any]] ?? []
        where content["type"] as? String == "output_text" {
          if let text = content["text"] as? String { texts.append(text) }
        }
      case "function_call":
        guard let callID = item["call_id"] as? String,
          let exposedName = item["name"] as? String
        else { continue }
        let arguments = (item["arguments"] as? String).flatMap(jsonValue) ?? .object([:])
        calls.append(HarnessToolCall(id: callID, name: exposedName, arguments: arguments))
      default: continue
      }
    }
    return HarnessBackendResponse(
      providerContinuation: .string(responseID),
      text: texts.joined(separator: "\n"),
      toolCalls: calls,
      usage: HarnessTokenUsage.parse(object["usage"]),
      stopReason: Self.stopReason(object, hasToolCalls: !calls.isEmpty))
  }

  /// Responses report `status`; an incomplete reply names its cause in `incomplete_details`.
  static func stopReason(_ object: [String: Any], hasToolCalls: Bool) -> HarnessStopReason? {
    switch object["status"] as? String {
    case "incomplete":
      let reason = (object["incomplete_details"] as? [String: Any])?["reason"] as? String
      return HarnessStopReason.normalize(reason) ?? .other
    case "completed": return hasToolCalls ? .toolUse : .completed
    case nil: return nil
    default: return .other
    }
  }

  private func jsonObject(_ value: JSONValue) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
  }

  private func jsonValue(_ string: String) -> JSONValue? {
    try? JSONDecoder().decode(JSONValue.self, from: Data(string.utf8))
  }
}
