import Combine
import Foundation

/// The apps in this space: GitHub and Hugging Face repositories, each downloaded into its own
/// folder under `.otto/apps/<slug>/repo`. Stored with the space, so each space has its own.
///
/// Adding an app downloads it and works out how it would run. Nothing from it runs until the
/// person approves it (`setRunApproved`), and Otto itself never runs it.
@MainActor
public final class AppLibraryStore: ObservableObject {
  private struct State: Codable {
    var schemaVersion = 1
    var apps: [InstalledApp] = []
    /// The person's own categories. Built-in ones are not stored. Optional so files written
    /// before categories existed still decode.
    var categories: [AppCategory]?
  }

  public enum AppError: Error, LocalizedError, Equatable {
    case unrecognizedLink
    case alreadyAdded(String)
    case unknownApp(String)
    case busy(String)
    case unsafePath
    case emptyCategoryName
    case categoryNameTooLong
    case duplicateCategory(String)
    case unknownCategory(String)
    case builtInCategory(String)

    public var errorDescription: String? {
      switch self {
      case .unrecognizedLink:
        "That isn't a GitHub or Hugging Face repository link. Paste one like https://github.com/owner/name."
      case .alreadyAdded(let name): "\(name) is already in your apps."
      case .unknownApp(let name): "There is no app called \"\(name)\". Call apps.list to see them."
      case .busy(let name): "\(name) is still downloading."
      case .unsafePath: "That folder isn't inside Otto's apps folder, so Otto left it alone."
      case .emptyCategoryName: "Give the category a name."
      case .categoryNameTooLong:
        "Keep category names under \(AppLibraryStore.maxCategoryName) characters."
      case .duplicateCategory(let name): "There is already a category called \"\(name)\"."
      case .unknownCategory(let name): "There is no category called \"\(name)\"."
      case .builtInCategory(let name): "\(name) is built in, so it can't be renamed or deleted."
      }
    }
  }

  @Published private var state = State()
  /// Slugs being downloaded right now.
  @Published public private(set) var inProgress: Set<String> = []
  @Published public private(set) var persistenceError: String?
  /// The explorer's last results, per shelf.
  @Published public private(set) var explored: [AppExploreCategory: [AppCandidate]] = [:]

  public let root: URL
  private let fileURL: URL
  private let fileManager: FileManager
  private let catalog: AppCatalogClient
  private let cloner: AppRepositoryCloner

  public init(
    workspacePath: String, catalog: AppCatalogClient = AppCatalogClient(),
    cloner: AppRepositoryCloner = AppRepositoryCloner(), fileManager: FileManager = .default
  ) {
    self.fileManager = fileManager
    self.catalog = catalog
    self.cloner = cloner
    root = URL(fileURLWithPath: workspacePath).appending(path: ".otto/apps", directoryHint: .isDirectory)
    fileURL = root.appending(path: "apps.json")
    do {
      if var saved = try WorkspaceJSONFile.load(State.self, from: fileURL, fileManager: fileManager)
      {
        // A download cut off when Otto quit is not half-installed; say so and offer a retry.
        for index in saved.apps.indices where saved.apps[index].status == .downloading {
          saved.apps[index].status = .failed
          saved.apps[index].statusMessage = "The download was interrupted. Try again."
        }
        state = saved
      }
    } catch {
      persistenceError = error.localizedDescription
    }
  }

  public var apps: [InstalledApp] { state.apps.sorted { $0.addedAt > $1.addedAt } }

  // MARK: Categories

  public nonisolated static let maxCategoryName = 40

  /// Built-in categories first, then the person's own in the order they made them.
  public var categories: [AppCategory] { AppCategory.builtIn + (state.categories ?? []) }

  public func category(id: String) -> AppCategory? { categories.first { $0.id == id } }

  /// Finds a category by id or name, ignoring case.
  public func category(named reference: String) -> AppCategory? {
    let key = reference.trimmingCharacters(in: .whitespacesAndNewlines)
    return category(id: key)
      ?? categories.first { $0.name.caseInsensitiveCompare(key) == .orderedSame }
  }

  /// The categories an app is on, in category order. Apps nobody has sorted yet use their defaults.
  public func categoryIDs(of app: InstalledApp) -> [String] {
    let ids = app.categoryIDs ?? AppCategory.defaultIDs(for: app.metadata)
    return categories.map(\.id).filter(ids.contains)
  }

  public func apps(in categoryID: String?) -> [InstalledApp] {
    guard let categoryID else { return apps }
    return apps.filter { categoryIDs(of: $0).contains(categoryID) }
  }

  @discardableResult
  public func createCategory(named name: String) throws -> AppCategory {
    let clean = try validCategoryName(name, excluding: nil)
    let created = AppCategory(id: "custom-\(UUID().uuidString.lowercased())", name: clean)
    var next = state
    next.categories = (next.categories ?? []) + [created]
    try save(next)
    return created
  }

  public func renameCategory(_ id: String, to name: String) throws {
    let existing = try customCategory(id)
    let clean = try validCategoryName(name, excluding: id)
    var next = state
    next.categories = next.categories?.map {
      $0.id == existing.id ? AppCategory(id: $0.id, name: clean, symbol: $0.symbol) : $0
    }
    try save(next)
  }

  /// Deletes one of the person's categories and takes every app off it. The apps stay.
  public func deleteCategory(_ id: String) throws {
    let existing = try customCategory(id)
    var next = state
    next.categories?.removeAll { $0.id == existing.id }
    next.apps = next.apps.map { app in
      var app = app
      app.categoryIDs = app.categoryIDs?.filter { $0 != existing.id }
      return app
    }
    try save(next)
  }

  /// Puts an app on a category, or takes it off.
  public func setCategory(_ categoryID: String, assigned: Bool, for appID: String) throws {
    guard var app = app(id: appID) else { throw AppError.unknownApp(appID) }
    guard category(id: categoryID) != nil else { throw AppError.unknownCategory(categoryID) }
    var ids = categoryIDs(of: app)
    if assigned, !ids.contains(categoryID) { ids.append(categoryID) }
    if !assigned { ids.removeAll { $0 == categoryID } }
    app.categoryIDs = categories.map(\.id).filter(ids.contains)
    app.updatedAt = .now
    try upsert(app)
  }

  private func customCategory(_ id: String) throws -> AppCategory {
    guard let found = category(id: id) else { throw AppError.unknownCategory(id) }
    guard !found.isBuiltIn else { throw AppError.builtInCategory(found.name) }
    return found
  }

  private func validCategoryName(_ name: String, excluding id: String?) throws -> String {
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { throw AppError.emptyCategoryName }
    guard clean.count <= Self.maxCategoryName else { throw AppError.categoryNameTooLong }
    if let clash = categories.first(where: {
      $0.id != id && $0.name.caseInsensitiveCompare(clean) == .orderedSame
    }) {
      throw AppError.duplicateCategory(clash.name)
    }
    return clean
  }

  public func app(id: String) -> InstalledApp? { state.apps.first { $0.id == id } }

  /// Finds an app by slug, `owner/name`, name, or a pasted link.
  public func app(named reference: String) -> InstalledApp? {
    let key = reference.trimmingCharacters(in: .whitespacesAndNewlines)
    if let exact = app(id: key.lowercased()) { return exact }
    if let parsed = AppReference.parse(key), let match = app(id: parsed.slug) { return match }
    let matches = state.apps.filter {
      $0.name.caseInsensitiveCompare(key) == .orderedSame
        || $0.reference.fullName.caseInsensitiveCompare(key) == .orderedSame
    }
    return matches.count == 1 ? matches[0] : nil
  }

  /// The folder an app's files are in.
  public func folder(of app: InstalledApp) -> URL {
    root.appending(path: app.id, directoryHint: .isDirectory).appending(
      path: "repo", directoryHint: .isDirectory)
  }

  public func isInstalled(_ reference: AppReference) -> Bool { app(id: reference.slug) != nil }

  // MARK: Adding

  /// Adds the repository behind `link` and downloads it. Returns once the download finishes or
  /// fails; the app is listed (as downloading) from the start.
  @discardableResult
  public func add(link: String) async throws -> InstalledApp {
    guard let reference = AppReference.parse(link) else { throw AppError.unrecognizedLink }
    return try await add(reference)
  }

  @discardableResult
  public func add(_ reference: AppReference, metadata known: AppMetadata? = nil) async throws
    -> InstalledApp
  {
    if let existing = app(id: reference.slug) {
      guard existing.status == .failed else { throw AppError.alreadyAdded(existing.name) }
    }
    guard !inProgress.contains(reference.slug) else { throw AppError.busy(reference.fullName) }
    inProgress.insert(reference.slug)
    defer { inProgress.remove(reference.slug) }

    var metadata = known ?? AppMetadata(displayName: reference.name)
    if known == nil {
      // The host may be rate limiting; the download itself does not need these facts.
      if let fetched = try? await catalog.metadata(for: reference) { metadata = fetched }
    }
    var app =
      app(id: reference.slug)
      ?? InstalledApp(reference: reference, metadata: metadata)
    app.metadata = metadata
    if app.categoryIDs == nil { app.categoryIDs = AppCategory.defaultIDs(for: metadata) }
    app.status = .downloading
    app.statusMessage = nil
    // New files mean a new decision: an approval never carries over to a fresh download.
    app.runApproved = false
    app.approvedAt = nil
    app.updatedAt = .now
    try upsert(app)

    let destination = root.appending(path: reference.slug, directoryHint: .isDirectory)
      .appending(path: "repo", directoryHint: .isDirectory)
    do {
      try safeRemove(destination.deletingLastPathComponent())
      try fileManager.createDirectory(
        at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
      try await cloner(reference.cloneURL, into: destination)
      app.recipe = detectRecipe(reference: reference, folder: destination, capability: metadata.capability)
      app.sizeBytes = folderSize(destination)
      app.status = .ready
    } catch {
      app.status = .failed
      app.statusMessage = error.localizedDescription
    }
    app.updatedAt = .now
    try upsert(app)
    return app
  }

  // MARK: Managing

  /// Lets agents run an app's setup and start commands, or takes that back.
  public func setRunApproved(_ approved: Bool, for id: String) throws {
    guard var app = app(id: id) else { throw AppError.unknownApp(id) }
    app.runApproved = approved
    app.approvedAt = approved ? .now : nil
    app.updatedAt = .now
    try upsert(app)
  }

  /// Removes an app and deletes its folder.
  public func remove(_ id: String) throws {
    guard let app = app(id: id) else { throw AppError.unknownApp(id) }
    guard !inProgress.contains(id) else { throw AppError.busy(app.name) }
    try safeRemove(root.appending(path: app.id, directoryHint: .isDirectory))
    var next = state
    next.apps.removeAll { $0.id == id }
    try save(next)
  }

  /// Adds `replacement.candidate`, and removes the old app only once the new one downloaded.
  @discardableResult
  public func swap(_ replacement: AppReplacement) async throws -> InstalledApp {
    let oldCategories = app(id: replacement.installed).map(categoryIDs(of:))
    var added = try await add(
      replacement.candidate.reference, metadata: replacement.candidate.metadata)
    guard added.status == .ready else { return added }
    // The replacement takes over the old app's shelves.
    if let oldCategories {
      added.categoryIDs = oldCategories
      try upsert(added)
    }
    try remove(replacement.installed)
    return added
  }

  // MARK: Exploring

  @discardableResult
  public func explore(_ category: AppExploreCategory) async throws -> [AppCandidate] {
    let results = try await catalog.explore(category)
    explored[category] = results
    return results
  }

  /// Popular alternatives to installed image, video and voice apps, from what was explored.
  public var replacements: [AppReplacement] {
    var seen = Set<String>()
    let trending = explored.values.flatMap { $0 }.filter { seen.insert($0.id).inserted }
    return AppReplacement.suggestions(installed: state.apps, trending: trending)
  }

  // MARK: Files

  private func detectRecipe(reference: AppReference, folder: URL, capability: AppCapability)
    -> AppRunRecipe
  {
    let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
    let packageURL = folder.appending(path: "package.json")
    var packageJSON: Data?
    // Symlinks were written as plain files, so this only ever reads inside the folder.
    if let size = try? packageURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 1_000_000 {
      packageJSON = try? Data(contentsOf: packageURL)
    }
    return AppRunRecipe.detect(
      reference: reference, files: Set(names), packageJSON: packageJSON, capability: capability)
  }

  private func folderSize(_ folder: URL) -> Int64 {
    guard
      let walker = fileManager.enumerator(
        at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
    else { return 0 }
    var total: Int64 = 0
    for case let url as URL in walker {
      total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
        .totalFileAllocatedSize ?? 0)
    }
    return total
  }

  /// Deletes `folder` only when it sits directly inside the apps folder.
  private func safeRemove(_ folder: URL) throws {
    let candidate = folder.standardizedFileURL.resolvingSymlinksInPath()
    let base = root.standardizedFileURL.resolvingSymlinksInPath()
    guard candidate.deletingLastPathComponent().path == base.path,
      AppReference.validPart(candidate.lastPathComponent)
    else { throw AppError.unsafePath }
    guard fileManager.fileExists(atPath: candidate.path) else { return }
    try fileManager.removeItem(at: candidate)
  }

  private func upsert(_ app: InstalledApp) throws {
    var next = state
    if let index = next.apps.firstIndex(where: { $0.id == app.id }) {
      next.apps[index] = app
    } else {
      next.apps.append(app)
    }
    try save(next)
  }

  private func save(_ next: State) throws {
    try WorkspaceJSONFile.save(next, to: fileURL, fileManager: fileManager)
    state = next
    persistenceError = nil
  }
}
