import Foundation
import OttoModels

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Discovers locally installed models from an Ollama server via `GET /api/tags`.
public enum OllamaModelDiscovery {
  public static let defaultBaseURL = URL(string: LocalModelConfiguration.ollamaBaseURL)!
  public static let defaultTagsURL = LocalModelConfiguration.ollamaTagsURL
  public static let defaultTimeout: TimeInterval = 2.0
  public static let maximumResponseBytes = 1024 * 1024

  /// Result of probing an Ollama daemon for installed models.
  public struct ProbeResult: Sendable, Equatable {
    public let isRunning: Bool
    public let modelNames: [String]
    public let endpointURL: URL

    public init(
      isRunning: Bool,
      modelNames: [String],
      endpointURL: URL = OllamaModelDiscovery.defaultBaseURL
    ) {
      self.isRunning = isRunning
      self.modelNames = modelNames
      self.endpointURL = endpointURL
    }
  }

  /// Queries `GET <host>/api/tags` with a short timeout (default 2s).
  /// Gracefully returns `ProbeResult(isRunning: false, modelNames: [])` when Ollama is offline or
  /// unreachable.
  public static func probe(
    baseURL: URL = defaultBaseURL,
    timeout: TimeInterval = defaultTimeout,
    session: URLSession = .shared
  ) async -> ProbeResult {
    guard let endpointURL = normalizedEndpointURL(from: baseURL),
      let tagsURL = tagsEndpointURL(from: endpointURL), timeout.isFinite, timeout > 0
    else { return ProbeResult(isRunning: false, modelNames: [], endpointURL: baseURL) }
    var request = URLRequest(url: tagsURL, timeoutInterval: min(timeout, 30))
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let transfer = OllamaBoundedTransfer(maximumBytes: maximumResponseBytes)
    let data = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        transfer.start(
          request: request, configuration: session.configuration,
          timeout: min(timeout, 30), continuation: continuation)
      }
    } onCancel: {
      transfer.finish(nil)
    }
    guard !Task.isCancelled, let data,
      let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      payload["models"] is [[String: Any]]
    else {
      return ProbeResult(isRunning: false, modelNames: [], endpointURL: endpointURL)
    }
    return ProbeResult(
      isRunning: true, modelNames: parseTagsResponse(data), endpointURL: endpointURL)
  }

  /// Returns installed Ollama model names, or `[]` when Ollama is not running.
  public static func discoverModelNames(
    baseURL: URL = defaultBaseURL,
    timeout: TimeInterval = defaultTimeout,
    session: URLSession = .shared
  ) async -> [String] {
    await probe(baseURL: baseURL, timeout: timeout, session: session).modelNames
  }

  /// Discovers installed Ollama models and maps them to `AgentModel` entries for Otto Harness
  /// model pickers.
  public static func discoverAgentModels(
    baseURL: URL = defaultBaseURL,
    timeout: TimeInterval = defaultTimeout,
    session: URLSession = .shared
  ) async -> [AgentModel] {
    let names = await discoverModelNames(baseURL: baseURL, timeout: timeout, session: session)
    return agentModels(from: names)
  }

  /// Maps raw Ollama model names into deduplicated, sorted `AgentModel` entries.
  public static func agentModels(from modelNames: [String]) -> [AgentModel] {
    normalizeModelNames(modelNames).map { name in
      AgentModel(
        id: OttoHarnessModelSelection.persistedID(provider: .local, modelID: name),
        displayName: "Local · \(name)")
    }
  }

  /// Parses Ollama's `GET /api/tags` JSON response (`{"models":[{"name":"llama3.2:latest"}]}`).
  /// Trims whitespace, rejects invalid/empty names, deduplicates, and sorts deterministically.
  public static func parseTagsResponse(_ data: Data) -> [String] {
    struct TagsResponse: Decodable {
      struct ModelEntry: Decodable {
        let name: String?
        let model: String?
      }
      let models: [ModelEntry]?
    }
    guard data.count <= maximumResponseBytes,
      let decoded = try? JSONDecoder().decode(TagsResponse.self, from: data),
      let entries = decoded.models
    else { return [] }
    let rawNames = entries.compactMap { entry -> String? in
      if let name = entry.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return name
      }
      if let model = entry.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return model
      }
      return nil
    }
    return normalizeModelNames(rawNames)
  }

  /// Trims, validates, deduplicates, and sorts model names deterministically.
  public static func normalizeModelNames(_ names: [String]) -> [String] {
    var seen = Set<String>()
    var unique: [String] = []
    for raw in names {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, trimmed.count <= 200,
        trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
        seen.insert(trimmed).inserted
      else { continue }
      unique.append(trimmed)
    }
    return Array(
      unique.sorted {
        let order = $0.localizedStandardCompare($1)
        if order == .orderedSame { return $0 < $1 }
        return order == .orderedAscending
      }.prefix(LocalModelConfiguration.maxModels))
  }

  /// Normalizes an Ollama URL variant to its canonical OpenAI-compatible `/v1` endpoint.
  public static func normalizedEndpointURL(from url: URL) -> URL? {
    try? LocalModelConfiguration.normalizedOllamaEndpoint(url.absoluteString)
  }

  /// Derives the `/api/tags` endpoint URL from an Ollama base URL.
  public static func tagsEndpointURL(from baseURL: URL) -> URL? {
    guard let normalized = normalizedEndpointURL(from: baseURL),
      var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false),
      let scheme = components.scheme?.lowercased(),
      let host = components.host, !host.isEmpty,
      scheme == "http" || scheme == "https"
    else { return nil }
    var path = components.path
    while path.hasSuffix("/") { path.removeLast() }
    if path.hasSuffix("/v1") {
      path = String(path.dropLast("/v1".count))
    } else if path.hasSuffix("/api/tags") {
      path = String(path.dropLast("/api/tags".count))
    }
    components.path = path + "/api/tags"
    components.query = nil
    components.fragment = nil
    return components.url
  }
}

/// The request timeout is an inactivity limit. This owner also enforces a wall-clock deadline,
/// caps chunks before buffering on every Foundation implementation, and cancels the transport.
private final class OllamaBoundedTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let maximumBytes: Int
  private let lock = NSLock()
  private var data = Data()
  private var continuation: CheckedContinuation<Data?, Never>?
  private var task: URLSessionDataTask?
  private var session: URLSession?
  private var watchdog: Task<Void, Never>?
  private var finished = false
  private var acceptedResponse = false

  init(maximumBytes: Int) {
    self.maximumBytes = maximumBytes
  }

  func start(
    request: URLRequest, configuration: URLSessionConfiguration, timeout: TimeInterval,
    continuation: CheckedContinuation<Data?, Never>
  ) {
    let started = lock.withLock { () -> Bool in
      guard !finished else { return false }
      self.continuation = continuation
      configuration.timeoutIntervalForRequest = timeout
      configuration.timeoutIntervalForResource = timeout
      configuration.urlCredentialStorage = nil
      configuration.httpShouldSetCookies = false
      if var headers = configuration.httpAdditionalHeaders {
        for key in headers.keys
        where
          ["authorization", "proxy-authorization", "cookie"].contains(
            String(describing: key).lowercased())
        {
          headers.removeValue(forKey: key)
        }
        configuration.httpAdditionalHeaders = headers
      }
      let queue = OperationQueue()
      queue.maxConcurrentOperationCount = 1
      let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
      self.session = session
      self.task = session.dataTask(with: request)
      watchdog = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
        self?.finish(nil)
      }
      return true
    }
    guard started else {
      continuation.resume(returning: nil)
      return
    }
    let task = lock.withLock { self.task }
    task?.resume()
  }

  func finish(_ result: Data?) {
    let state = lock.withLock {
      () -> (
        CheckedContinuation<Data?, Never>?, URLSessionDataTask?, URLSession?, Task<Void, Never>?
      )? in
      guard !finished else { return nil }
      finished = true
      let state = (continuation, task, session, watchdog)
      continuation = nil
      task = nil
      session = nil
      watchdog = nil
      data.removeAll()
      return state
    }
    guard let state else { return }
    state.3?.cancel()
    state.1?.cancel()
    state.2?.invalidateAndCancel()
    state.0?.resume(returning: result)
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
      response.expectedContentLength <= Int64(maximumBytes),
      lock.withLock({
        guard !finished else { return false }
        acceptedResponse = true
        return true
      })
    else {
      completionHandler(.cancel)
      finish(nil)
      return
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
    let oversized = lock.withLock { () -> Bool in
      guard !finished else { return false }
      guard chunk.count <= maximumBytes - data.count else { return true }
      data.append(chunk)
      return false
    }
    if oversized { finish(nil) }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    let result = lock.withLock { () -> Data? in
      guard !finished, acceptedResponse, error == nil else { return nil }
      return data
    }
    finish(result)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
    finish(nil)
  }
}
