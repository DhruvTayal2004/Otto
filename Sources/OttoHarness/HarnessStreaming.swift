import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Server-sent events transport shared by the three backends. Each `data:` payload is decoded as
/// JSON and handed to the caller as it arrives.
enum HarnessSSE {
  enum Outcome {
    case completed
    case httpError(status: Int, body: Data)
    /// This platform's URLSession cannot stream; the caller sends a normal request instead.
    case unsupported
  }

  static func stream(
    _ request: URLRequest,
    session: URLSession,
    onObject: ([String: Any]) throws -> Void
  ) async throws -> Outcome {
    #if canImport(FoundationNetworking)
      return .unsupported
    #else
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse else {
        throw HarnessError.malformedProviderResponse("The provider returned no HTTP response.")
      }
      guard (200..<300).contains(http.statusCode) else {
        var body = Data()
        for try await byte in bytes {
          body.append(byte)
          if body.count >= 64_000 { break }
        }
        return .httpError(status: http.statusCode, body: body)
      }
      for try await line in bytes.lines {
        guard let object = parse(line: line) else {
          if line.hasPrefix("data:"), payload(of: line) == "[DONE]" { break }
          continue
        }
        try onObject(object)
      }
      return .completed
    #endif
  }

  static func payload(of line: String) -> String? {
    guard line.hasPrefix("data:") else { return nil }
    return line.dropFirst(5).trimmingCharacters(in: .whitespaces)
  }

  /// The JSON object carried by one SSE line, or nil for comments, `event:` lines and `[DONE]`.
  static func parse(line: String) -> [String: Any]? {
    guard let payload = payload(of: line), payload != "[DONE]", !payload.isEmpty else {
      return nil
    }
    return (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any]
  }

  /// Error text from a provider's error body, in the same words the non-streaming path uses.
  static func errorMessage(_ body: Data) -> String {
    let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    return ((object?["error"] as? [String: Any])?["message"] as? String)
      ?? String(decoding: body.prefix(2_000), as: UTF8.self)
  }

  /// A server that rejects the streaming parameters (some local and compatible servers do) gets
  /// one ordinary request instead of a failed turn.
  static func rejectedStreaming(status: Int, body: Data) -> Bool {
    [400, 404, 415, 422, 501].contains(status)
      && errorMessage(body).lowercased().contains("stream")
  }
}

/// Rebuilds a Chat Completions response from its stream: text and reasoning deltas, tool calls
/// assembled by index, the finish reason and the final usage chunk.
struct ChatCompletionsStreamAccumulator {
  private var text = ""
  private var reasoning = ""
  private var toolCalls: [Int: (id: String, name: String, arguments: String)] = [:]
  private var finishReason: String?
  private var usage: Any?

  /// Returns the text delta carried by `object`, if any.
  mutating func ingest(_ object: [String: Any]) throws -> String? {
    if let error = object["error"] as? [String: Any] {
      throw HarnessError.providerRequestFailed(error["message"] as? String ?? "Stream error")
    }
    if let reported = object["usage"], !(reported is NSNull) { usage = reported }
    guard let choice = (object["choices"] as? [[String: Any]])?.first else { return nil }
    if let reason = choice["finish_reason"] as? String { finishReason = reason }
    guard let delta = choice["delta"] as? [String: Any] else { return nil }
    if let value = delta["reasoning_content"] as? String { reasoning += value }
    for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
      let index = (call["index"] as? NSNumber)?.intValue ?? toolCalls.count
      var entry = toolCalls[index] ?? (id: "", name: "", arguments: "")
      if let id = call["id"] as? String, !id.isEmpty { entry.id = id }
      if let function = call["function"] as? [String: Any] {
        if let name = function["name"] as? String { entry.name += name }
        if let arguments = function["arguments"] as? String { entry.arguments += arguments }
      }
      toolCalls[index] = entry
    }
    guard let content = delta["content"] as? String, !content.isEmpty else { return nil }
    text += content
    return content
  }

  /// The equivalent non-streaming response body.
  var responseObject: [String: Any] {
    var message: [String: Any] = ["role": "assistant", "content": text.isEmpty ? NSNull() : text]
    if !reasoning.isEmpty { message["reasoning_content"] = reasoning }
    if !toolCalls.isEmpty {
      message["tool_calls"] = toolCalls.keys.sorted().map { index -> [String: Any] in
        let call = toolCalls[index]!
        return [
          "id": call.id.isEmpty ? "call_\(index)" : call.id, "type": "function",
          "function": ["name": call.name, "arguments": call.arguments],
        ]
      }
    }
    var choice: [String: Any] = ["index": 0, "message": message]
    if let finishReason { choice["finish_reason"] = finishReason }
    var object: [String: Any] = ["choices": [choice]]
    if let usage { object["usage"] = usage }
    return object
  }
}

/// Rebuilds an Anthropic Messages response from its event stream, keeping thinking blocks and
/// their signatures so a tool continuation sends them back unchanged.
struct AnthropicStreamAccumulator {
  private var blocks: [Int: [String: Any]] = [:]
  private var partialJSON: [Int: String] = [:]
  private var stopReason: String?
  private var usage: [String: Any] = [:]

  mutating func ingest(_ object: [String: Any]) throws -> String? {
    switch object["type"] as? String {
    case "error":
      let error = object["error"] as? [String: Any]
      throw HarnessError.providerRequestFailed(
        "Anthropic request failed: \(error?["message"] as? String ?? "stream error")")
    case "message_start":
      if let start = (object["message"] as? [String: Any])?["usage"] as? [String: Any] {
        usage.merge(start) { _, new in new }
      }
    case "content_block_start":
      guard let index = (object["index"] as? NSNumber)?.intValue,
        var block = object["content_block"] as? [String: Any]
      else { return nil }
      if block["type"] as? String == "tool_use" { partialJSON[index] = "" }
      if block["type"] as? String == "text" { block["text"] = block["text"] ?? "" }
      blocks[index] = block
    case "content_block_delta":
      guard let index = (object["index"] as? NSNumber)?.intValue,
        let delta = object["delta"] as? [String: Any]
      else { return nil }
      var block = blocks[index] ?? [:]
      defer { blocks[index] = block }
      switch delta["type"] as? String {
      case "text_delta":
        let value = delta["text"] as? String ?? ""
        block["type"] = block["type"] ?? "text"
        block["text"] = (block["text"] as? String ?? "") + value
        return value.isEmpty ? nil : value
      case "input_json_delta":
        partialJSON[index, default: ""] += delta["partial_json"] as? String ?? ""
      case "thinking_delta":
        block["thinking"] =
          (block["thinking"] as? String ?? "") + (delta["thinking"] as? String ?? "")
      case "signature_delta":
        block["signature"] =
          (block["signature"] as? String ?? "") + (delta["signature"] as? String ?? "")
      default: break
      }
    case "message_delta":
      if let reason = (object["delta"] as? [String: Any])?["stop_reason"] as? String {
        stopReason = reason
      }
      if let final = object["usage"] as? [String: Any] { usage.merge(final) { _, new in new } }
    default: break
    }
    return nil
  }

  var responseObject: [String: Any] {
    let content = blocks.keys.sorted().map { index -> [String: Any] in
      var block = blocks[index]!
      if block["type"] as? String == "tool_use" {
        let json = partialJSON[index] ?? ""
        block["input"] =
          json.isEmpty
          ? [String: Any]()
          : ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) ?? [String: Any]())
      }
      return block
    }
    var object: [String: Any] = ["content": content]
    if let stopReason { object["stop_reason"] = stopReason }
    if !usage.isEmpty { object["usage"] = usage }
    return object
  }
}

/// Collects a Responses API stream. Text deltas stream live; the terminal event carries the
/// complete response object, which is parsed exactly like a non-streaming reply.
struct ResponsesStreamAccumulator {
  private(set) var finalResponse: [String: Any]?

  mutating func ingest(_ object: [String: Any]) throws -> String? {
    switch object["type"] as? String {
    case "response.output_text.delta":
      let delta = object["delta"] as? String ?? ""
      return delta.isEmpty ? nil : delta
    case "response.completed", "response.incomplete":
      finalResponse = object["response"] as? [String: Any]
    case "response.failed":
      let response = object["response"] as? [String: Any]
      let error = response?["error"] as? [String: Any]
      throw HarnessError.providerRequestFailed(
        error?["message"] as? String ?? "The response failed.")
    case "error":
      throw HarnessError.providerRequestFailed(
        object["message"] as? String
          ?? (object["error"] as? [String: Any])?["message"] as? String ?? "Stream error")
    default: break
    }
    return nil
  }
}
