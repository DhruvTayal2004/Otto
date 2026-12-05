import Foundation
import OttoModels
import OttoTools

public struct AppSummaryOutput: Codable, Sendable, Equatable {
  public var name: String
  /// Pass this to apps.get.
  public var app: String
  public var source: String
  public var repository: String
  public var capability: String
  public var summary: String
  public var status: String
  public var runApproved: Bool
  /// The person's categories for this app, e.g. ["Image", "Video"].
  public var categories: [String]
}

public struct AppListInput: Codable, Sendable {
  /// imageGeneration, videoGeneration, voice or tool.
  public var capability: String?
  /// A category name from the Apps page, e.g. "Video" or one the person made.
  public var category: String?
  public init(capability: String? = nil, category: String? = nil) {
    self.capability = capability
    self.category = category
  }
}

public struct AppListOutput: Codable, Sendable, Equatable {
  public var apps: [AppSummaryOutput]
}

public struct AppGetInput: Codable, Sendable {
  public var app: String
  public init(app: String) { self.app = app }
}

public struct AppDetailOutput: Codable, Sendable, Equatable {
  public var name: String
  public var app: String
  public var source: String
  public var repository: String
  public var url: String
  public var summary: String
  public var capability: String
  public var license: String?
  /// Space the app takes on this Mac, in bytes.
  public var sizeOnDisk: Int64?
  /// Full size on GitHub or Hugging Face (for a model, including weights not yet downloaded).
  public var downloadSize: Int64?
  public var popularity: Int
  public var status: String
  public var statusMessage: String?
  /// The app's files. Run its commands from here.
  public var folder: String
  public var runApproved: Bool
  public var setup: [String]
  public var run: String?
  public var notes: String
  /// What the agent may and may not do with this app right now.
  public var guidance: String
  public var categories: [String]
}

public struct AppAddInput: Codable, Sendable {
  public var link: String
  public init(link: String) { self.link = link }
}

public struct AppExploreInput: Codable, Sendable {
  /// trending, image or video.
  public var category: String?
  public init(category: String? = nil) { self.category = category }
}

public struct AppCandidateOutput: Codable, Sendable, Equatable {
  public var name: String
  public var link: String
  public var source: String
  public var summary: String
  public var capability: String
  public var popularity: Int
  public var installed: Bool
}

public struct AppReplacementOutput: Codable, Sendable, Equatable {
  public var installed: String
  public var suggested: String
  public var link: String
  public var reason: String
}

public struct AppExploreOutput: Codable, Sendable, Equatable {
  public var candidates: [AppCandidateOutput]
  public var replacements: [AppReplacementOutput]
}

public struct AppListTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "apps.list",
    description:
      "Lists the apps installed in Otto's Apps library: open-source GitHub and Hugging Face "
      + "repositories (image and video generators, voice tools, utilities). Use apps.get for "
      + "an app's folder and how to run it.",
    inputSchema: .objectSchema(properties: [
      "capability": .stringSchema(
        description: "Optional filter: imageGeneration, videoGeneration, voice or tool"),
      "category": .stringSchema(
        description:
          "Optional filter: a category from the Apps page, built in (Image, Video, Voice, "
          + "Tools) or one the person made"),
    ]),
    outputSchema: .objectSchema(), requiredScopes: [.agentRead], riskLevel: .read)
  private let handler: @Sendable (AppListInput) async throws -> AppListOutput
  public init(handler: @escaping @Sendable (AppListInput) async throws -> AppListOutput) {
    self.handler = handler
  }
  public func call(_ input: AppListInput, context: ToolContext) async throws -> AppListOutput {
    try await handler(input)
  }
}

public struct AppGetTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "apps.get",
    description:
      "Shows one installed app: what it does, its folder, its setup and run commands, and "
      + "whether the person approved running it. Never run an app's commands unless runApproved "
      + "is true.",
    inputSchema: .objectSchema(
      properties: [
        "app": .stringSchema(description: "The app id from apps.list, owner/name, or name")
      ],
      required: ["app"]),
    outputSchema: .objectSchema(), requiredScopes: [.agentRead], riskLevel: .read)
  private let handler: @Sendable (String) async throws -> AppDetailOutput
  public init(handler: @escaping @Sendable (String) async throws -> AppDetailOutput) {
    self.handler = handler
  }
  public func call(_ input: AppGetInput, context: ToolContext) async throws -> AppDetailOutput {
    try await handler(input.app)
  }
}

public struct AppExploreTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "apps.explore",
    description:
      "Finds trending open-source repositories on GitHub and Hugging Face that could be added "
      + "as apps, and suggests more popular replacements for installed image, video and voice "
      + "apps.",
    inputSchema: .objectSchema(properties: [
      "category": .stringSchema(description: "trending (default), image or video")
    ]),
    outputSchema: .objectSchema(), requiredScopes: [.agentRead], riskLevel: .read)
  private let handler: @Sendable (AppExploreInput) async throws -> AppExploreOutput
  public init(handler: @escaping @Sendable (AppExploreInput) async throws -> AppExploreOutput) {
    self.handler = handler
  }
  public func call(_ input: AppExploreInput, context: ToolContext) async throws -> AppExploreOutput
  {
    try await handler(input)
  }
}

public struct AppAddTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "apps.add",
    description:
      "Adds a GitHub or Hugging Face repository to the Apps library and downloads it into its "
      + "own folder. Downloading runs none of its code. The person confirms first.",
    inputSchema: .objectSchema(
      properties: [
        "link": .stringSchema(description: "Repository link, e.g. https://github.com/owner/name")
      ],
      required: ["link"]),
    outputSchema: .objectSchema(), requiredScopes: [.canvasWrite], riskLevel: .consequential,
    requiresConfirmation: true)
  private let handler: @Sendable (String) async throws -> AppDetailOutput
  public init(handler: @escaping @Sendable (String) async throws -> AppDetailOutput) {
    self.handler = handler
  }
  public func call(_ input: AppAddInput, context: ToolContext) async throws -> AppDetailOutput {
    try await handler(input.link)
  }
}

public struct AppApproveRunTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "apps.approve_run",
    description:
      "Asks the person to let agents run an installed app's setup and run commands on this Mac. "
      + "This is third-party code: call it only when a task needs the app.",
    inputSchema: .objectSchema(
      properties: ["app": .stringSchema(description: "The app id from apps.list")],
      required: ["app"]),
    outputSchema: .objectSchema(), requiredScopes: [.canvasWrite], riskLevel: .consequential,
    requiresConfirmation: true)
  private let handler: @Sendable (String) async throws -> AppDetailOutput
  public init(handler: @escaping @Sendable (String) async throws -> AppDetailOutput) {
    self.handler = handler
  }
  public func call(_ input: AppGetInput, context: ToolContext) async throws -> AppDetailOutput {
    try await handler(input.app)
  }
}

extension ApplicationServices {
  func registerAppsTools() async throws {
    try await registry.register(
      AppListTool { [weak self] input in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.appListOutput(
          capability: input.capability, category: input.category)
      })
    try await registry.register(
      AppGetTool { [weak self] name in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.appDetail(named: name)
      })
    try await registry.register(
      AppExploreTool { [weak self] input in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.appExplore(category: input.category)
      })
    try await registry.register(
      AppAddTool { [weak self] link in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.appAdd(link: link)
      })
    try await registry.register(
      AppApproveRunTool { [weak self] name in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.appApproveRun(named: name)
      })
  }

  /// One short line per downloaded app for the launch prompt, capped like skills.
  func appPromptLines() -> [String] {
    appLibrary.apps.filter { $0.status == .ready }.prefix(30).map { app in
      // Names and summaries come from GitHub or Hugging Face: keep them to one plain line.
      let name = AppMetadata.clean(app.name, limit: 80)
      let summary = AppMetadata.clean(app.metadata.summary, limit: 160)
      let approval = app.runApproved ? "approved to run" : "not approved to run"
      let names = categoryNames(app)
      let shelves = names.isEmpty ? "no category" : names.joined(separator: " and ").lowercased()
      return "\(name) (\(app.id), \(shelves), \(approval))"
        + (summary.isEmpty ? "" : " — \(summary)")
    }
  }

  func appListOutput(capability: String?, category: String? = nil) throws -> AppListOutput {
    var apps = appLibrary.apps
    if let category, !category.isEmpty {
      guard let shelf = appLibrary.category(named: category) else {
        throw ToolRegistryError.invalidInput(
          "No category called \(category). Categories: "
            + appLibrary.categories.map(\.name).joined(separator: ", ") + ".")
      }
      apps = appLibrary.apps(in: shelf.id)
    }
    if let capability, !capability.isEmpty {
      guard let wanted = AppCapability(rawValue: capability) else {
        throw ToolRegistryError.invalidInput(
          "capability must be imageGeneration, videoGeneration, voice or tool.")
      }
      apps = apps.filter { $0.metadata.capability == wanted }
    }
    return AppListOutput(
      apps: apps.map { app in
        AppSummaryOutput(
          name: app.name, app: app.id, source: app.reference.source.title,
          repository: app.reference.fullName, capability: app.metadata.capability.rawValue,
          summary: app.metadata.summary, status: app.status.rawValue,
          runApproved: app.runApproved, categories: categoryNames(app))
      })
  }

  func categoryNames(_ app: InstalledApp) -> [String] {
    appLibrary.categoryIDs(of: app).compactMap { appLibrary.category(id: $0)?.name }
  }

  func appDetail(named name: String) throws -> AppDetailOutput {
    guard let app = appLibrary.app(named: name) else {
      throw ToolRegistryError.invalidInput(
        AppLibraryStore.AppError.unknownApp(name).localizedDescription)
    }
    return appDetail(app)
  }

  func appDetail(_ app: InstalledApp) -> AppDetailOutput {
    let guidance: String
    switch (app.status, app.runApproved) {
    case (.downloading, _):
      guidance = "Still downloading. Call apps.get again in a minute to see when it is ready."
    case (.failed, _):
      guidance = "The download failed. The person can retry it in Apps, or call apps.add again."
    case (.ready, true):
      guidance =
        "Approved to run. From the folder, run the setup commands once, then the run command, "
        + "in a terminal. Tell the person what you ran."
    case (.ready, false):
      guidance =
        "Downloaded but not approved to run. Do not run its setup or run commands or any file "
        + "in its folder. You may read its files. Ask the person to approve it in Apps, or call "
        + "apps.approve_run."
    }
    return AppDetailOutput(
      name: app.name, app: app.id, source: app.reference.source.title,
      repository: app.reference.fullName, url: app.reference.webURL.absoluteString,
      summary: app.metadata.summary, capability: app.metadata.capability.rawValue,
      license: app.metadata.license, sizeOnDisk: app.sizeBytes,
      downloadSize: app.metadata.downloadBytes, popularity: app.metadata.popularity,
      status: app.status.rawValue, statusMessage: app.statusMessage,
      folder: appLibrary.folder(of: app).path, runApproved: app.runApproved,
      setup: app.recipe?.setup ?? [], run: app.recipe?.run, notes: app.recipe?.notes ?? "",
      guidance: guidance, categories: categoryNames(app))
  }

  func appExplore(category: String?) async throws -> AppExploreOutput {
    let shelf: AppExploreCategory
    if let category, !category.isEmpty {
      guard let parsed = AppExploreCategory(rawValue: category) else {
        throw ToolRegistryError.invalidInput("category must be trending, image or video.")
      }
      shelf = parsed
    } else {
      shelf = .trending
    }
    let candidates = try await appLibrary.explore(shelf)
    let names = Dictionary(appLibrary.apps.map { ($0.id, $0.name) }) { first, _ in first }
    return AppExploreOutput(
      candidates: candidates.prefix(30).map { candidate in
        AppCandidateOutput(
          name: candidate.metadata.displayName, link: candidate.reference.webURL.absoluteString,
          source: candidate.reference.source.title, summary: candidate.metadata.summary,
          capability: candidate.metadata.capability.rawValue,
          popularity: candidate.metadata.popularity,
          installed: appLibrary.isInstalled(candidate.reference))
      },
      replacements: appLibrary.replacements.map { replacement in
        AppReplacementOutput(
          installed: names[replacement.installed] ?? replacement.installed,
          suggested: replacement.candidate.metadata.displayName,
          link: replacement.candidate.reference.webURL.absoluteString,
          reason:
            "Same kind of app, \(replacement.candidate.metadata.popularity) "
            + "\(replacement.candidate.reference.source == .github ? "stars" : "likes") and trending."
        )
      })
  }

  /// How long apps.add waits for a download before answering "still downloading".
  nonisolated static let addWait: Duration = .seconds(20)

  /// Starts the download and answers once it finishes, or after `addWait` with the app still
  /// downloading, so a large repository never holds the agent's tool call open for minutes.
  func appAdd(link: String) async throws -> AppDetailOutput {
    guard let reference = AppReference.parse(link) else {
      throw ToolRegistryError.invalidInput(
        AppLibraryStore.AppError.unrecognizedLink.localizedDescription)
    }
    let library = appLibrary
    let download = Task { @MainActor in try await library.add(reference) }
    let finished = await withTaskGroup(of: Result<InstalledApp, Error>?.self) { group in
      group.addTask { await download.result }
      group.addTask {
        try? await Task.sleep(for: Self.addWait)
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
    switch finished {
    case .success(let app):
      return appDetail(app)
    case .failure(let error as AppLibraryStore.AppError):
      throw ToolRegistryError.invalidInput(error.localizedDescription)
    case .failure(let error):
      throw error
    case nil:
      guard let pending = appLibrary.app(id: reference.slug) else {
        throw ToolRegistryError.invalidInput("\(reference.fullName) didn't start downloading.")
      }
      return appDetail(pending)
    }
  }

  func appApproveRun(named name: String) throws -> AppDetailOutput {
    guard let app = appLibrary.app(named: name) else {
      throw ToolRegistryError.invalidInput(
        AppLibraryStore.AppError.unknownApp(name).localizedDescription)
    }
    do {
      try appLibrary.setRunApproved(true, for: app.id)
    } catch let error as AppLibraryStore.AppError {
      throw ToolRegistryError.invalidInput(error.localizedDescription)
    }
    return appDetail(appLibrary.app(id: app.id) ?? app)
  }
}
