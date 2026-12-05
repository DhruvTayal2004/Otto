import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// The explorer's shelves. Image and video lean on Hugging Face's pipeline tags and GitHub topics.
public enum AppExploreCategory: String, Codable, CaseIterable, Identifiable, Sendable {
  case trending
  case image
  case video

  public var id: String { rawValue }
  public var title: String {
    switch self {
    case .trending: "Trending"
    case .image: "Image generation"
    case .video: "Video generation"
    }
  }
}

public enum AppCatalogError: Error, LocalizedError, Equatable {
  case unavailable(String)
  case notFound(String)
  case rateLimited(String)

  public var errorDescription: String? {
    switch self {
    case .unavailable(let host): "Couldn't reach \(host). Check the connection and try again."
    case .notFound(let name): "\(name) wasn't found. Check the link."
    case .rateLimited(let host): "\(host) is limiting requests for now. Try again in a few minutes."
    }
  }
}

/// Reads public repository facts from GitHub's and Hugging Face's APIs. No account or token is
/// used. `fetch` is injectable so tests never reach the network.
public struct AppCatalogClient: Sendable {
  public typealias Fetch = @Sendable (URL) async throws -> Data
  private let fetch: Fetch
  private let now: @Sendable () -> Date

  public init(
    fetch: @escaping Fetch = AppCatalogClient.liveFetch,
    now: @escaping @Sendable () -> Date = { .now }
  ) {
    self.fetch = fetch
    self.now = now
  }

  public static let maxResponseBytes = 4_194_304

  public func metadata(for reference: AppReference) async throws -> AppMetadata {
    switch reference.source {
    case .github:
      let url = URL(string: "https://api.github.com/repos/\(reference.fullName)")!
      return try Self.parseGitHubRepository(await fetch(url))
    case .huggingFace:
      let kind = reference.kind == .space ? "spaces" : "models"
      // blobs=true adds each file's size, so the full download size is known before anyone
      // fetches the weights.
      let url = URL(string: "https://huggingface.co/api/\(kind)/\(reference.fullName)?blobs=true")!
      return try Self.parseHuggingFaceItem(await fetch(url), reference: reference)
    }
  }

  /// GitHub has no trending API, so "trending" is the most-starred repositories created in the
  /// last 30 days, alongside Hugging Face's own trending models.
  public func explore(_ category: AppExploreCategory) async throws -> [AppCandidate] {
    async let github = try? fetchGitHub(category)
    async let huggingFace = try? fetchHuggingFace(category)
    let results = await [huggingFace, github]
    guard results.contains(where: { $0 != nil }) else {
      throw AppCatalogError.unavailable("GitHub and Hugging Face")
    }
    // Interleave so neither source buries the other.
    let lists = results.map { $0 ?? [] }
    var merged: [AppCandidate] = []
    for index in 0..<(lists.map(\.count).max() ?? 0) {
      for list in lists where index < list.count { merged.append(list[index]) }
    }
    return merged
  }

  private func fetchGitHub(_ category: AppExploreCategory) async throws -> [AppCandidate] {
    let since = ISO8601DateFormatter.string(
      from: now().addingTimeInterval(-30 * 86_400), timeZone: .gmt, formatOptions: [.withFullDate])
    let query: String
    switch category {
    case .trending: query = "created:>\(since) stars:>50"
    case .image: query = "topic:text-to-image pushed:>\(since) stars:>100"
    case .video: query = "topic:video-generation pushed:>\(since) stars:>50"
    }
    var components = URLComponents(string: "https://api.github.com/search/repositories")!
    components.queryItems = [
      .init(name: "q", value: query), .init(name: "sort", value: "stars"),
      .init(name: "order", value: "desc"), .init(name: "per_page", value: "20"),
    ]
    return try Self.parseGitHubSearch(await fetch(components.url!))
  }

  private func fetchHuggingFace(_ category: AppExploreCategory) async throws -> [AppCandidate] {
    var components = URLComponents(string: "https://huggingface.co/api/models")!
    var items: [URLQueryItem] = [
      .init(name: "sort", value: "trendingScore"), .init(name: "limit", value: "20"),
    ]
    switch category {
    case .trending: break
    case .image: items.append(.init(name: "pipeline_tag", value: "text-to-image"))
    case .video: items.append(.init(name: "pipeline_tag", value: "text-to-video"))
    }
    components.queryItems = items
    return try Self.parseHuggingFaceList(await fetch(components.url!))
  }

  // MARK: Parsing

  static func object(_ data: Data) throws -> Any {
    guard data.count <= maxResponseBytes else { throw AppCatalogError.unavailable("the catalog") }
    return try JSONSerialization.jsonObject(with: data)
  }

  static func gitHubMetadata(_ item: [String: Any]) -> AppMetadata {
    let topics = (item["topics"] as? [String] ?? []).prefix(20).map { String($0.prefix(50)) }
    let license = (item["license"] as? [String: Any])?["spdx_id"] as? String
    // GitHub reports a repository's size in kilobytes.
    let kilobytes = (item["size"] as? Int).map { Int64(max($0, 0)) }
    return AppMetadata(
      displayName: AppMetadata.clean(item["name"] as? String ?? "", limit: 100),
      summary: AppMetadata.clean(item["description"] as? String ?? "", limit: 500),
      popularity: item["stargazers_count"] as? Int ?? 0,
      license: license == "NOASSERTION" ? nil : license,
      topics: Array(topics),
      capability: AppCapability.infer(pipelineTag: nil, topics: Array(topics)),
      downloadBytes: kilobytes.map { $0 * 1024 })
  }

  public static func parseGitHubRepository(_ data: Data) throws -> AppMetadata {
    guard let item = try object(data) as? [String: Any], item["full_name"] is String else {
      throw AppCatalogError.unavailable("GitHub")
    }
    return gitHubMetadata(item)
  }

  public static func parseGitHubSearch(_ data: Data) throws -> [AppCandidate] {
    guard let root = try object(data) as? [String: Any],
      let items = root["items"] as? [[String: Any]]
    else { throw AppCatalogError.unavailable("GitHub") }
    return items.compactMap { item in
      guard let fullName = item["full_name"] as? String,
        let reference = AppReference.parse(fullName), reference.source == .github
      else { return nil }
      return AppCandidate(reference: reference, metadata: gitHubMetadata(item))
    }
  }

  static func huggingFaceMetadata(_ item: [String: Any], reference: AppReference) -> AppMetadata {
    let tags = (item["tags"] as? [String] ?? []).prefix(30).map { String($0.prefix(50)) }
    let pipeline = item["pipeline_tag"] as? String
    let license = tags.first { $0.hasPrefix("license:") }.map { String($0.dropFirst(8)) }
    let cardSummary = (item["cardData"] as? [String: Any])?["short_description"] as? String
    let summary =
      cardSummary
      ?? [
        pipeline.map { $0.replacingOccurrences(of: "-", with: " ").capitalized + " model" },
        (item["library_name"] as? String).map { "for \($0)" },
      ]
      .compactMap { $0 }.joined(separator: " ")
    let topics = tags.filter { !$0.contains(":") }
    let siblings = (item["siblings"] as? [[String: Any]] ?? []).compactMap { $0["size"] as? Int }
    // The current files' sizes are what a download takes; usedStorage also counts every past
    // revision, so it is only a fallback.
    let bytes =
      siblings.isEmpty
      ? (item["usedStorage"] as? Int).map(Int64.init)
      : siblings.reduce(Int64(0)) { $0 + Int64(max($1, 0)) }
    return AppMetadata(
      displayName: reference.name, summary: AppMetadata.clean(summary, limit: 500),
      popularity: item["likes"] as? Int ?? 0, license: license, topics: Array(topics),
      capability: AppCapability.infer(pipelineTag: pipeline, topics: Array(topics)),
      downloadBytes: bytes)
  }

  public static func parseHuggingFaceItem(_ data: Data, reference: AppReference) throws
    -> AppMetadata
  {
    guard let item = try object(data) as? [String: Any], item["id"] is String else {
      throw AppCatalogError.unavailable("Hugging Face")
    }
    return huggingFaceMetadata(item, reference: reference)
  }

  public static func parseHuggingFaceList(_ data: Data) throws -> [AppCandidate] {
    guard let items = try object(data) as? [[String: Any]] else {
      throw AppCatalogError.unavailable("Hugging Face")
    }
    return items.compactMap { item in
      guard let id = item["id"] as? String, let reference = AppReference.parse("hf:" + id)
      else { return nil }
      return AppCandidate(
        reference: reference, metadata: huggingFaceMetadata(item, reference: reference))
    }
  }

  // MARK: Network

  /// An ephemeral, cookie-free GET with a short timeout and a size cap. Redirects must stay on
  /// the same host.
  public static let liveFetch: Fetch = { url in
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 20
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: url)
    request.setValue("Otto", forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let host = url.host ?? "the catalog"
    let (data, response) = try await session.data(for: request)
    guard let http = (response as Any) as? HTTPURLResponse, http.url?.host == url.host else {
      throw AppCatalogError.unavailable(host)
    }
    switch http.statusCode {
    case 200: break
    case 404, 401: throw AppCatalogError.notFound(url.lastPathComponent)
    case 403, 429:
      throw AppCatalogError.rateLimited(host == "api.github.com" ? "GitHub" : "Hugging Face")
    default: throw AppCatalogError.unavailable(host)
    }
    guard data.count <= maxResponseBytes else { throw AppCatalogError.unavailable(host) }
    return data
  }
}
