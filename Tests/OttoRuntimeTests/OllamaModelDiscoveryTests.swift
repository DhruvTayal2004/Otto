import Foundation
import OttoModels
import OttoRuntime
import Testing

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

private final class StubOllamaURLProtocol: URLProtocol, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
  typealias StreamHandler = @Sendable (StubOllamaURLProtocol) -> Void
  private static let lock = NSLock()
  nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
  nonisolated(unsafe) private static var streams: [String: StreamHandler] = [:]
  private let stateLock = NSLock()
  private var stopped = false

  var hasStopped: Bool { stateLock.withLock { stopped } }

  static func registerStream(forKey key: String, handler: @escaping StreamHandler) {
    lock.withLock { streams[key] = handler }
  }

  static func register(forKey key: String, handler: @escaping Handler) {
    lock.withLock { handlers[key] = handler }
  }

  static func unregister(forKey key: String) {
    lock.withLock {
      handlers.removeValue(forKey: key)
      streams.removeValue(forKey: key)
    }
  }

  private static func handler(for request: URLRequest) -> Handler? {
    guard let url = request.url?.absoluteString else { return nil }
    return lock.withLock {
      handlers.first { url.contains($0.key) }?.value
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    if let url = request.url?.absoluteString,
      let stream = Self.lock.withLock({ Self.streams.first { url.contains($0.key) }?.value })
    {
      stream(self)
      return
    }
    guard let handler = Self.handler(for: request) else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    do {
      let (response, data) = try handler(request)
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }

  override func stopLoading() { stateLock.withLock { stopped = true } }
}

private func makeStubSession() -> URLSession {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [StubOllamaURLProtocol.self]
  return URLSession(configuration: configuration)
}

@Suite("Ollama preset and /api/tags model discovery")
struct OllamaModelDiscoveryTests {
  @Test("Parses Ollama /api/tags JSON into deduplicated, sorted model names")
  func parseTagsJSON() {
    let payload = Data(
      """
      {
        "models": [
          {"name": "qwen2.5-coder:14b", "model": "qwen2.5-coder:14b", "size": 9000000000},
          {"name": "llama3.2:latest", "model": "llama3.2:latest", "size": 2000000000},
          {"name": "  llama3.2:latest  "},
          {"name": "", "model": "deepseek-r1:8b"},
          {"name": "   "},
          {"name": "bad\\nmodel"},
          {"name": "mistral:7b"}
        ]
      }
      """.utf8)
    let parsed = OllamaModelDiscovery.parseTagsResponse(payload)
    #expect(parsed == ["deepseek-r1:8b", "llama3.2:latest", "mistral:7b", "qwen2.5-coder:14b"])
  }

  @Test("Empty or malformed /api/tags JSON returns an empty list gracefully")
  func parseInvalidTagsJSON() {
    #expect(OllamaModelDiscovery.parseTagsResponse(Data()).isEmpty)
    #expect(OllamaModelDiscovery.parseTagsResponse(Data("not json".utf8)).isEmpty)
    #expect(OllamaModelDiscovery.parseTagsResponse(Data(#"{}"#.utf8)).isEmpty)
    #expect(OllamaModelDiscovery.parseTagsResponse(Data(#"{"models":[]}"#.utf8)).isEmpty)
  }

  @Test("Model name normalization deduplicates, trims, filters invalid IDs, and sorts")
  func normalizeModelNames() {
    let input = [
      "qwen2.5-coder:14b",
      "llama3.2:latest",
      " qwen2.5-coder:14b ",
      "",
      "   ",
      "bad\nline",
      "bad\rcarriage",
      "llama3.2:3b",
      String(repeating: "a", count: 201),
    ]
    let normalized = OllamaModelDiscovery.normalizeModelNames(input)
    #expect(normalized == ["llama3.2:3b", "llama3.2:latest", "qwen2.5-coder:14b"])

    let agentModels = OllamaModelDiscovery.agentModels(from: input)
    #expect(
      agentModels.map(\.id) == [
        "local/llama3.2:3b",
        "local/llama3.2:latest",
        "local/qwen2.5-coder:14b",
      ])
    #expect(
      agentModels.map(\.displayName) == [
        "Local · llama3.2:3b",
        "Local · llama3.2:latest",
        "Local · qwen2.5-coder:14b",
      ])
  }

  @Test("Ollama endpoints normalize to http://127.0.0.1:11434/v1 and derive /api/tags")
  func endpointNormalization() throws {
    for raw in [
      "127.0.0.1:11434",
      "http://127.0.0.1:11434",
      "http://127.0.0.1:11434/",
      "http://127.0.0.1:11434/v1",
      "http://127.0.0.1:11434/v1/",
      "http://127.0.0.1:11434/api/tags",
      "http://127.0.0.1:11434/api/tags/",
    ] {
      let normalized = try LocalModelConfiguration.normalizedOllamaEndpoint(raw)
      #expect(normalized.absoluteString == "http://127.0.0.1:11434/v1")
    }

    let tagsFromV1 = OllamaModelDiscovery.tagsEndpointURL(
      from: URL(string: "http://127.0.0.1:11434/v1")!)
    #expect(tagsFromV1?.absoluteString == "http://127.0.0.1:11434/api/tags")

    let tagsFromBare = OllamaModelDiscovery.tagsEndpointURL(
      from: URL(string: "http://localhost:11434")!)
    #expect(tagsFromBare?.absoluteString == "http://localhost:11434/api/tags")

    #expect(throws: LocalModelConfigurationError.self) {
      _ = try LocalModelConfiguration.normalizedOllamaEndpoint("http://example.com:11434")
    }
    #expect(throws: LocalModelConfigurationError.self) {
      _ = try LocalModelConfiguration.normalizedOllamaEndpoint("")
    }
  }

  @Test("Ollama preset sets canonical endpoint and uses in-memory placeholder key only")
  func ollamaPresetConfiguration() throws {
    let suite = "OttoOllamaPresetTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let preset = try LocalModelConfiguration.ollamaPreset(
      modelID: "llama3.2:latest",
      additionalModelIDs: ["qwen2.5-coder:14b", "llama3.2:latest"])
    #expect(preset.baseURL.absoluteString == "http://127.0.0.1:11434/v1")
    #expect(preset.apiBaseURL.absoluteString == "http://127.0.0.1:11434/v1")
    #expect(preset.completionsURL.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
    #expect(preset.ollamaTagsURL?.absoluteString == "http://127.0.0.1:11434/api/tags")
    #expect(preset.isOllamaEndpoint)
    #expect(preset.modelIDs == ["llama3.2:latest", "qwen2.5-coder:14b"])
    #expect(preset.effectiveAPIKey(storedKey: nil) == "ollama")
    #expect(preset.effectiveAPIKey(storedKey: "  ") == "ollama")
    #expect(!preset.usesStoredAPIKey)
    #expect(preset.effectiveAPIKey(storedKey: "unrelated-previous-server-key") == "ollama")

    preset.save(defaults: defaults)
    #expect(LocalModelConfiguration.load(defaults: defaults) == preset)
    #expect(
      defaults.dictionaryRepresentation().values.allSatisfy { value in
        (value as? String) != LocalModelConfiguration.ollamaPlaceholderAPIKey
      })

    let lmStudio = try LocalModelConfiguration(
      baseURL: "http://localhost:1234/v1", modelID: "local-model")
    #expect(!lmStudio.isOllamaEndpoint)
    #expect(lmStudio.effectiveAPIKey(storedKey: nil).isEmpty)
    let authenticated = try LocalModelConfiguration(
      baseURL: "https://ollama.internal:11434/v1", modelID: "secured-model")
    #expect(authenticated.usesStoredAPIKey)
    #expect(authenticated.effectiveAPIKey(storedKey: "custom-key") == "custom-key")
    authenticated.save(defaults: defaults)
    #expect(LocalModelConfiguration.load(defaults: defaults) == authenticated)
    defaults.removeObject(forKey: LocalModelConfiguration.usesStoredAPIKeyKey)
    #expect(LocalModelConfiguration.load(defaults: defaults)?.usesStoredAPIKey == true)
  }

  @Test("An absolute deadline cancels a response that keeps delivering bytes")
  func streamingProbeHasAbsoluteDeadline() async throws {
    let host = "ollama-drip-\(UUID()).localhost"
    StubOllamaURLProtocol.registerStream(forKey: host) { loader in
      let response = HTTPURLResponse(
        url: loader.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      loader.client?.urlProtocol(loader, didReceive: response, cacheStoragePolicy: .notAllowed)
      DispatchQueue.global().async {
        for _ in 0..<200 {
          if loader.hasStopped { return }
          loader.client?.urlProtocol(loader, didLoad: Data([32]))
          Thread.sleep(forTimeInterval: 0.01)
        }
        loader.client?.urlProtocolDidFinishLoading(loader)
      }
    }
    defer { StubOllamaURLProtocol.unregister(forKey: host) }
    let clock = ContinuousClock()
    let start = clock.now
    let result = await OllamaModelDiscovery.probe(
      baseURL: URL(string: "http://\(host):11434/v1")!, timeout: 0.1,
      session: makeStubSession())
    #expect(!result.isRunning)
    #expect(start.duration(to: clock.now) < .seconds(1))
  }

  @Test("Chunked unknown-length bodies are cancelled at the byte cap")
  func streamingProbeBoundsUnknownLengthBody() async {
    let host = "ollama-flood-\(UUID()).localhost"
    StubOllamaURLProtocol.registerStream(forKey: host) { loader in
      let response = HTTPURLResponse(
        url: loader.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      loader.client?.urlProtocol(loader, didReceive: response, cacheStoragePolicy: .notAllowed)
      DispatchQueue.global().async {
        let chunk = Data(repeating: 32, count: 256 * 1024)
        for _ in 0..<100 {
          if loader.hasStopped { return }
          loader.client?.urlProtocol(loader, didLoad: chunk)
          Thread.sleep(forTimeInterval: 0.01)
        }
        loader.client?.urlProtocolDidFinishLoading(loader)
      }
    }
    defer { StubOllamaURLProtocol.unregister(forKey: host) }
    let clock = ContinuousClock()
    let start = clock.now
    let result = await OllamaModelDiscovery.probe(
      baseURL: URL(string: "http://\(host):11434/v1")!, timeout: 3,
      session: makeStubSession())
    #expect(!result.isRunning)
    #expect(start.duration(to: clock.now) < .seconds(1))
  }

  @Test("Invalid endpoints never probe the default local daemon")
  func rejectsInvalidEndpointWithoutFallback() async {
    let invalid = URL(string: "http://example.com:11434/v1")!
    StubOllamaURLProtocol.register(forKey: "127.0.0.1") { _ in
      Issue.record("An invalid address must not fall back to the default daemon")
      throw URLError(.badURL)
    }
    defer { StubOllamaURLProtocol.unregister(forKey: "127.0.0.1") }
    let result = await OllamaModelDiscovery.probe(baseURL: invalid, session: makeStubSession())
    #expect(!result.isRunning)
    #expect(result.endpointURL == invalid)
    #expect(OllamaModelDiscovery.tagsEndpointURL(from: invalid) == nil)
  }

  @Test("Editing a preset's models keeps old keys excluded until authentication is explicit")
  func editedConfigurationRetainsAuthenticationPolicy() throws {
    let preset = try LocalModelConfiguration.ollamaPreset(modelID: "old-model")
    let edited = try LocalModelConfiguration.edited(
      baseURL: preset.baseURL.absoluteString + "/", modelID: "new-model",
      additionalModelIDs: ["other-model"], previous: preset)
    #expect(!edited.usesStoredAPIKey)
    #expect(edited.effectiveAPIKey(storedKey: "old-private-server-key") == "ollama")

    let authenticated = try LocalModelConfiguration.edited(
      baseURL: edited.baseURL.absoluteString, modelID: edited.modelID, previous: edited,
      enableStoredAPIKey: true)
    #expect(authenticated.usesStoredAPIKey)
    #expect(authenticated.effectiveAPIKey(storedKey: "explicit-local-key") == "explicit-local-key")
    let modelEdit = try LocalModelConfiguration.edited(
      baseURL: authenticated.baseURL.absoluteString, modelID: "another-model",
      previous: authenticated)
    #expect(modelEdit.usesStoredAPIKey)

    let differentEndpoint = try LocalModelConfiguration.edited(
      baseURL: "https://another.internal/v1", modelID: "model", previous: authenticated)
    #expect(!differentEndpoint.usesStoredAPIKey)
    #expect(differentEndpoint.effectiveAPIKey(storedKey: "explicit-local-key").isEmpty)
    let custom = try LocalModelConfiguration(
      baseURL: "https://secured.internal/v1", modelID: "model")
    let customEdit = try LocalModelConfiguration.edited(
      baseURL: custom.baseURL.absoluteString, modelID: "changed-model", previous: custom)
    #expect(customEdit.usesStoredAPIKey)
    #expect(customEdit.effectiveAPIKey(storedKey: "custom-key") == "custom-key")
  }

  @Test("Discovery bounds model count and rejects control characters and oversized data")
  func boundsUntrustedModelData() {
    let names = (0..<100).map { "model-\($0)" } + ["bad\u{0}model", "bad\tmodel"]
    let normalised = OllamaModelDiscovery.normalizeModelNames(names)
    #expect(normalised.count == LocalModelConfiguration.maxModels)
    #expect(normalised.allSatisfy { $0.rangeOfCharacter(from: .controlCharacters) == nil })
    #expect(
      OllamaModelDiscovery.parseTagsResponse(
        Data(repeating: 32, count: OllamaModelDiscovery.maximumResponseBytes + 1)
      ).isEmpty)
    #expect(throws: LocalModelConfigurationError.self) {
      _ = try LocalModelConfiguration.ollamaPreset(modelID: "bad\u{0}model")
    }
  }

  @Test("A successful HTTP response with unrelated or invalid JSON is not an Ollama daemon")
  func rejectsInvalidSuccessfulPayload() async {
    let host = "ollama-invalid-\(UUID().uuidString.prefix(8)).localhost"
    let url = URL(string: "http://\(host):11434/v1")!
    StubOllamaURLProtocol.register(forKey: host) { request in
      let response = HTTPURLResponse(
        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      return (response, Data("{}".utf8))
    }
    defer { StubOllamaURLProtocol.unregister(forKey: host) }
    let result = await OllamaModelDiscovery.probe(baseURL: url, session: makeStubSession())
    #expect(!result.isRunning)
  }

  @Test("Probe discovers installed models when Ollama /api/tags responds 200")
  func probeOnlineOllama() async {
    let host = "ollama-online-\(UUID().uuidString.prefix(8)).localhost"
    let baseURL = URL(string: "http://\(host):11434/v1")!
    StubOllamaURLProtocol.register(forKey: host) { request in
      #expect(request.url?.path == "/api/tags")
      #expect(request.httpMethod == "GET")
      let response = HTTPURLResponse(
        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      let data = Data(
        #"{"models":[{"name":"qwen2.5-coder:14b"},{"name":"llama3.2:latest"}]}"#.utf8)
      return (response, data)
    }
    defer { StubOllamaURLProtocol.unregister(forKey: host) }

    let result = await OllamaModelDiscovery.probe(baseURL: baseURL, session: makeStubSession())
    #expect(result.isRunning)
    #expect(result.modelNames == ["llama3.2:latest", "qwen2.5-coder:14b"])
    #expect(result.endpointURL.absoluteString == "http://\(host):11434/v1")

    let config = try? LocalModelConfiguration(baseURL: baseURL.absoluteString, modelID: "probe")
    let direct = await OpenAIDirectAdapter.discoverDirectModels(
      provider: .local, apiKey: "", local: config, session: makeStubSession())
    #expect(direct?.map(\.id) == ["local/llama3.2:latest", "local/qwen2.5-coder:14b"])
  }

  @Test("Probe returns empty and offline gracefully when Ollama is unreachable or errors")
  func probeOfflineOllama() async {
    let offlineHost = "ollama-offline-\(UUID().uuidString.prefix(8)).localhost"
    let offlineURL = URL(string: "http://\(offlineHost):11434/v1")!
    StubOllamaURLProtocol.register(forKey: offlineHost) { _ in
      throw URLError(.cannotConnectToHost)
    }
    defer { StubOllamaURLProtocol.unregister(forKey: offlineHost) }

    let offline = await OllamaModelDiscovery.probe(
      baseURL: offlineURL, timeout: 0.5, session: makeStubSession())
    #expect(!offline.isRunning)
    #expect(offline.modelNames.isEmpty)
    #expect(
      await OllamaModelDiscovery.discoverModelNames(
        baseURL: offlineURL, timeout: 0.5, session: makeStubSession()
      ).isEmpty)

    let errorHost = "ollama-500-\(UUID().uuidString.prefix(8)).localhost"
    let errorURL = URL(string: "http://\(errorHost):11434/v1")!
    StubOllamaURLProtocol.register(forKey: errorHost) { request in
      let response = HTTPURLResponse(
        url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
      return (response, Data())
    }
    defer { StubOllamaURLProtocol.unregister(forKey: errorHost) }

    let errored = await OllamaModelDiscovery.probe(
      baseURL: errorURL, timeout: 0.5, session: makeStubSession())
    #expect(!errored.isRunning)
    #expect(errored.modelNames.isEmpty)
  }
}
