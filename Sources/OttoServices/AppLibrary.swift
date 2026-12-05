import Foundation

/// Where an app comes from. Each source has one fixed host; Otto never clones from anywhere else.
public enum AppSource: String, Codable, CaseIterable, Identifiable, Sendable {
  case github
  case huggingFace

  public var id: String { rawValue }
  public var title: String { self == .github ? "GitHub" : "Hugging Face" }
}

/// What a repository is on its host. Hugging Face keeps models and Spaces apart.
public enum AppRepositoryKind: String, Codable, Sendable {
  case repository
  case model
  case space
}

/// What an app is for, so the library can group image and video tools and agents can pick the
/// right one for a request ("make a video").
public enum AppCapability: String, Codable, CaseIterable, Identifiable, Sendable {
  case imageGeneration
  case videoGeneration
  case voice
  case tool

  /// A capability added by a newer Otto reads as a general tool rather than failing the file.
  public init(from decoder: Decoder) throws {
    self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .tool
  }

  public var id: String { rawValue }
  public var title: String {
    switch self {
    case .imageGeneration: "Image"
    case .videoGeneration: "Video"
    case .voice: "Voice"
    case .tool: "Tool"
    }
  }

  static let videoTags: Set<String> = [
    "text-to-video", "image-to-video", "video-generation", "video-diffusion", "ai-video",
  ]
  static let imageTags: Set<String> = [
    "text-to-image", "image-to-image", "image-generation", "stable-diffusion", "diffusion",
    "flux", "comfyui", "diffusers",
  ]
  static let voiceTags: Set<String> = [
    "text-to-speech", "text-to-audio", "tts", "voice-cloning", "speech-synthesis",
  ]

  /// Every capability the tags point to, most specific first. Empty when none match.
  public static func matches(pipelineTag: String?, topics: [String]) -> [AppCapability] {
    let tags = Set(([pipelineTag].compactMap { $0 } + topics).map { $0.lowercased() })
    let shelves: [(Set<String>, AppCapability)] = [
      (videoTags, .videoGeneration), (imageTags, .imageGeneration), (voiceTags, .voice),
    ]
    return shelves.filter { !tags.isDisjoint(with: $0.0) }.map(\.1)
  }

  /// Hugging Face's `pipeline_tag` and GitHub topics, mapped to a capability.
  public static func infer(pipelineTag: String?, topics: [String]) -> AppCapability {
    matches(pipelineTag: pipelineTag, topics: topics).first ?? .tool
  }
}

/// A shelf on the Apps page. Image, Video, Voice and Tools are built in; people add their own.
/// An app can sit on several shelves (ComfyUI makes images and video).
public struct AppCategory: Codable, Equatable, Hashable, Identifiable, Sendable {
  public var id: String
  public var name: String
  public var isBuiltIn: Bool
  /// SF Symbol shown on the shelf's chip.
  public var symbol: String

  public init(id: String, name: String, isBuiltIn: Bool = false, symbol: String = "tag") {
    self.id = id
    self.name = name
    self.isBuiltIn = isBuiltIn
    self.symbol = symbol
  }

  public static let image = AppCategory(
    id: "image", name: "Image", isBuiltIn: true, symbol: "photo")
  public static let video = AppCategory(id: "video", name: "Video", isBuiltIn: true, symbol: "film")
  public static let voice = AppCategory(
    id: "voice", name: "Voice", isBuiltIn: true, symbol: "waveform")
  public static let tools = AppCategory(
    id: "tools", name: "Tools", isBuiltIn: true, symbol: "shippingbox")
  public static let builtIn: [AppCategory] = [.image, .video, .voice, .tools]

  static func id(for capability: AppCapability) -> String {
    switch capability {
    case .imageGeneration: AppCategory.image.id
    case .videoGeneration: AppCategory.video.id
    case .voice: AppCategory.voice.id
    case .tool: AppCategory.tools.id
    }
  }

  /// Where a new app starts: its main capability plus any other its tags clearly point to
  /// (a Hugging Face pipeline tag, GitHub topics). Tools when nothing matches.
  public static func defaultIDs(for metadata: AppMetadata) -> [String] {
    let matched = AppCapability.matches(pipelineTag: nil, topics: metadata.topics)
    var ids = [id(for: metadata.capability)]
    for capability in matched where !ids.contains(id(for: capability)) {
      ids.append(id(for: capability))
    }
    if ids.count > 1 { ids.removeAll { $0 == AppCategory.tools.id } }
    return ids
  }
}

/// A repository someone pasted or picked, reduced to the parts Otto trusts. Clone and web URLs
/// are rebuilt from these parts; the pasted text is never handed to git.
public struct AppReference: Codable, Equatable, Hashable, Sendable {
  public var source: AppSource
  public var kind: AppRepositoryKind
  public var owner: String
  public var name: String

  public init(source: AppSource, kind: AppRepositoryKind, owner: String, name: String) {
    self.source = source
    self.kind = kind
    self.owner = owner
    self.name = name
  }

  public var fullName: String { "\(owner)/\(name)" }

  /// Folder-safe and unique per source, e.g. `github-comfyanonymous-comfyui`.
  public var slug: String {
    let prefix: String
    switch (source, kind) {
    case (.github, _): prefix = "github"
    case (.huggingFace, .space): prefix = "hf-space"
    case (.huggingFace, _): prefix = "hf"
    }
    let raw = "\(prefix)-\(owner)-\(name)".lowercased()
    return String(raw.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" })
  }

  public var webURL: URL {
    switch (source, kind) {
    case (.github, _): URL(string: "https://github.com/\(fullName)")!
    case (.huggingFace, .space): URL(string: "https://huggingface.co/spaces/\(fullName)")!
    case (.huggingFace, _): URL(string: "https://huggingface.co/\(fullName)")!
    }
  }

  public var cloneURL: URL {
    source == .github ? URL(string: "https://github.com/\(fullName).git")! : webURL
  }

  /// Reads a GitHub or Hugging Face link, `owner/name` (GitHub), or `hf:owner/name`.
  /// Anything else, including other hosts, credentials in the URL and odd characters, is nil.
  public static func parse(_ text: String) -> AppReference? {
    var input = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !input.isEmpty, input.count <= 300, !input.contains(where: \.isWhitespace) else {
      return nil
    }
    if input.lowercased().hasPrefix("hf:") {
      let parts = input.dropFirst(3).split(separator: "/").map(String.init)
      guard parts.count == 2 else { return nil }
      return make(.huggingFace, .model, parts[0], parts[1])
    }
    if !input.contains("://") {
      let parts = input.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
      if parts.count == 2, !parts[0].contains(".") {
        return make(.github, .repository, parts[0], stripGit(parts[1]))
      }
      input = "https://" + input
    }
    guard let components = URLComponents(string: input),
      let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
      components.user == nil, components.password == nil, components.port == nil,
      let host = components.host?.lowercased()
    else { return nil }
    let path = components.path.split(separator: "/").map(String.init)
    switch host {
    case "github.com", "www.github.com":
      guard path.count >= 2 else { return nil }
      return make(.github, .repository, path[0], stripGit(path[1]))
    case "huggingface.co", "www.huggingface.co", "hf.co":
      if path.first == "spaces" {
        guard path.count >= 3 else { return nil }
        return make(.huggingFace, .space, path[1], path[2])
      }
      // Datasets and account pages are not apps.
      guard path.count >= 2, !["datasets", "docs", "blog", "organizations"].contains(path[0])
      else { return nil }
      return make(.huggingFace, .model, path[0], stripGit(path[1]))
    default:
      return nil
    }
  }

  private static func stripGit(_ name: String) -> String {
    name.lowercased().hasSuffix(".git") ? String(name.dropLast(4)) : name
  }

  private static func make(
    _ source: AppSource, _ kind: AppRepositoryKind, _ owner: String, _ name: String
  ) -> AppReference? {
    guard validPart(owner), validPart(name) else { return nil }
    return AppReference(source: source, kind: kind, owner: owner, name: name)
  }

  static func validPart(_ part: String) -> Bool {
    guard !part.isEmpty, part.count <= 100, !part.hasPrefix("."), !part.hasPrefix("-") else {
      return false
    }
    return part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
  }
}

/// Facts about a repository from its host, used to describe it before and after download.
public struct AppMetadata: Codable, Equatable, Sendable {
  public var displayName: String
  public var summary: String
  /// Stars on GitHub, likes on Hugging Face.
  public var popularity: Int
  public var license: String?
  public var topics: [String]
  public var capability: AppCapability
  /// How big the repository is on its host, everything included: for a Hugging Face model that
  /// is the full set of weights, which Otto does not download until asked. Nil when unknown.
  public var downloadBytes: Int64?

  public init(
    displayName: String, summary: String = "", popularity: Int = 0, license: String? = nil,
    topics: [String] = [], capability: AppCapability = .tool, downloadBytes: Int64? = nil
  ) {
    self.displayName = displayName
    self.summary = summary
    self.popularity = popularity
    self.license = license
    self.topics = topics
    self.capability = capability
    self.downloadBytes = downloadBytes
  }

  /// Text from a repository host is untrusted: one line, no control characters, capped.
  public static func clean(_ text: String, limit: Int) -> String {
    let flat = text.unicodeScalars.map { scalar -> Character in
      CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
        ? " " : Character(scalar)
    }
    let collapsed = String(flat).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return String(collapsed.prefix(limit))
  }
}

/// How to set up and start an app, worked out from its files. Otto only shows these; a person
/// approves an app before any agent runs them.
public struct AppRunRecipe: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case node, python, docker, rust, go, make, huggingFaceModel, unknown

    public init(from decoder: Decoder) throws {
      self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
  }

  public var kind: Kind
  public var setup: [String]
  public var run: String?
  public var notes: String

  public init(kind: Kind, setup: [String] = [], run: String? = nil, notes: String = "") {
    self.kind = kind
    self.setup = setup
    self.run = run
    self.notes = notes
  }

  /// `files` are names at the top of the repository; `packageJSON` is its package.json, if any.
  public static func detect(
    reference: AppReference, files: Set<String>, packageJSON: Data? = nil,
    capability: AppCapability = .tool
  ) -> AppRunRecipe {
    let lower = Set(files.map { $0.lowercased() })
    let entry = ["app.py", "main.py", "run.py", "server.py", "webui.py"].first(
      where: lower.contains)
    let isPython =
      lower.contains("requirements.txt") || lower.contains("pyproject.toml")
      || lower.contains("setup.py")
    if lower.contains("package.json") {
      let scripts =
        packageJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?[
          "scripts"] as? [String: Any] ?? [:]
      let run =
        scripts["start"] != nil
        ? "npm start" : scripts["dev"] != nil ? "npm run dev" : nil
      // A Python app with a small package.json for its web assets is still a Python app.
      if run != nil || !(isPython && entry != nil) {
        return AppRunRecipe(
          kind: .node, setup: ["npm install"], run: run,
          notes: run == nil ? "No start script; see the README." : "")
      }
    }
    if isPython {
      let install =
        lower.contains("requirements.txt")
        ? ".venv/bin/pip install -r requirements.txt" : ".venv/bin/pip install -e ."
      return AppRunRecipe(
        kind: .python, setup: ["python3 -m venv .venv", install],
        run: entry.map { ".venv/bin/python \($0)" },
        notes: entry == nil ? "No obvious entry point; see the README." : "")
    }
    if lower.contains("dockerfile") {
      let tag = reference.slug
      return AppRunRecipe(
        kind: .docker, setup: ["docker build -t \(tag) ."], run: "docker run --rm \(tag)")
    }
    if lower.contains("cargo.toml") {
      return AppRunRecipe(kind: .rust, setup: ["cargo build --release"], run: "cargo run --release")
    }
    if lower.contains("go.mod") {
      return AppRunRecipe(kind: .go, setup: ["go build ./..."], run: "go run .")
    }
    if lower.contains("makefile") {
      return AppRunRecipe(
        kind: .make, setup: ["make"], notes: "See the README for how to start it.")
    }
    if reference.source == .huggingFace, reference.kind == .model {
      let pipeline =
        capability == .tool
        ? "transformers pipeline" : "diffusers DiffusionPipeline"
      return AppRunRecipe(
        kind: .huggingFaceModel, setup: ["git lfs pull"],
        notes:
          "Model weights are not downloaded yet. After approval, fetch them with git lfs pull, "
          + "then load \(reference.fullName) with a \(pipeline). Large models need a GPU.")
    }
    return AppRunRecipe(
      kind: .unknown, notes: "Otto could not tell how to run this; see the README.")
  }
}

public enum AppInstallStatus: String, Codable, Sendable {
  public init(from decoder: Decoder) throws {
    self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .failed
  }

  /// Being downloaded into its folder.
  case downloading
  /// Downloaded. Nothing from it has run.
  case ready
  case failed
}

/// One app in the library: a repository downloaded into its own folder under `.otto/apps`.
public struct InstalledApp: Codable, Equatable, Identifiable, Sendable {
  public var id: String { reference.slug }
  public var reference: AppReference
  public var metadata: AppMetadata
  public var status: AppInstallStatus
  public var statusMessage: String?
  public var recipe: AppRunRecipe?
  /// True once the person allowed agents to run the recipe. Downloading never sets it.
  public var runApproved: Bool
  public var approvedAt: Date?
  public var addedAt: Date
  public var updatedAt: Date
  public var sizeBytes: Int64?
  /// Shelves this app is on. Nil for apps saved before categories existed: they show on their
  /// default shelves until the person changes them.
  public var categoryIDs: [String]?

  public init(
    reference: AppReference, metadata: AppMetadata, status: AppInstallStatus = .downloading,
    statusMessage: String? = nil, recipe: AppRunRecipe? = nil, runApproved: Bool = false,
    approvedAt: Date? = nil, addedAt: Date = .now, updatedAt: Date = .now, sizeBytes: Int64? = nil
  ) {
    self.reference = reference
    self.metadata = metadata
    self.status = status
    self.statusMessage = statusMessage
    self.recipe = recipe
    self.runApproved = runApproved
    self.approvedAt = approvedAt
    self.addedAt = addedAt
    self.updatedAt = updatedAt
    self.sizeBytes = sizeBytes
  }

  public var name: String { metadata.displayName }
}

/// A repository from the explorer, not yet in the library.
public struct AppCandidate: Codable, Equatable, Identifiable, Sendable {
  public var id: String { reference.slug }
  public var reference: AppReference
  public var metadata: AppMetadata

  public init(reference: AppReference, metadata: AppMetadata) {
    self.reference = reference
    self.metadata = metadata
  }
}

/// A trending repository that does the same job as an installed app and is much more popular.
public struct AppReplacement: Codable, Equatable, Identifiable, Sendable {
  public var id: String { installed + "→" + candidate.id }
  /// Slug of the installed app.
  public var installed: String
  public var candidate: AppCandidate

  /// Suggests at most one replacement per installed image, video or voice app: the most popular
  /// trending candidate with the same capability that has at least twice its popularity.
  /// General tools are not compared, since two "tools" rarely do the same job.
  public static func suggestions(installed: [InstalledApp], trending: [AppCandidate])
    -> [AppReplacement]
  {
    let installedSlugs = Set(installed.map(\.id))
    return installed.compactMap { app in
      guard app.metadata.capability != .tool else { return nil }
      let popularity = min(max(app.metadata.popularity, 0), Int.max / 4)
      let floor = max(popularity * 2, popularity + 100)
      let best =
        trending
        .filter {
          $0.metadata.capability == app.metadata.capability && !installedSlugs.contains($0.id)
            // Stars and likes aren't comparable, so only like is weighed against like.
            && $0.reference.source == app.reference.source
            && $0.metadata.popularity >= floor
        }
        .max { $0.metadata.popularity < $1.metadata.popularity }
      return best.map { AppReplacement(installed: app.id, candidate: $0) }
    }
  }
}
