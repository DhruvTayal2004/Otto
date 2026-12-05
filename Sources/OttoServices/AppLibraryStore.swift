import Combine
import Foundation

/// The apps in this space: GitHub and Hugging Face repositories, each downloaded into its own
/// folder under `.otto/apps/<slug>/repo`. Stored with the space, so each space has its own.
///
/// Adding an app downloads it and works out how it would run. Agents are told not to run it
/// until the person approves it (`setRunApproved`), and Otto itself never runs it.
///
/// Approvals are kept outside the space, in Otto's Application Support folder, and tied to the
/// downloaded commit: a copied or edited `apps.json` cannot approve anything, and run commands are
/// worked out again from the files each time the library loads.
@MainActor
public final class AppLibraryStore: ObservableObject {
  private struct State: Codable {
    var schemaVersion = 1
    var apps: [InstalledApp] = []
    /// The person's own categories. Built-in ones are not stored. Optional so files written
    /// before categories existed still decode.
    var categories: [AppCategory]?

    init() {}

    /// One unreadable app (say, written by a newer Otto) is skipped; the rest still load.
    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      schemaVersion = (try? container.decode(Int.self, forKey: .schemaVersion)) ?? 1
      apps = (try container.decodeIfPresent([Lossy<InstalledApp>].self, forKey: .apps) ?? [])
        .compactMap(\.value)
      categories = try? container.decodeIfPresent([AppCategory].self, forKey: .categories)
    }
  }

  private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
  }

  /// One approval: when it was given, and for which downloaded commit.
  private struct Approval: Codable {
    var commit: String?
    var approvedAt: Date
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
    case slugConflict(String)
    case notDownloaded(String)
    case notEnoughSpace(String)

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
      case .slugConflict(let other):
        "Otto can't add this: its folder name clashes with \(other), which is already in your apps."
      case .notDownloaded(let name): "\(name) isn't downloaded, so there is nothing to approve."
      case .notEnoughSpace(let needed):
        "There isn't enough free space. Free up at least \(needed) and try again."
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
  private let approvalsURL: URL
  private let fileManager: FileManager
  private let catalog: AppCatalogClient
  private let cloner: AppRepositoryCloner
  private var approvals: [String: Approval] = [:]

  /// Space kept free beyond the download itself, so adding an app never fills the disk.
  public nonisolated static let spareBytes: Int64 = 1_000_000_000

  /// - Parameter approvalsDirectory: where approvals live, outside the space. Defaults to
  ///   `~/Library/Application Support/Otto/AppApprovals`.
  public init(
    workspacePath: String, catalog: AppCatalogClient = AppCatalogClient(),
    cloner: AppRepositoryCloner = AppRepositoryCloner(), approvalsDirectory: URL? = nil,
    fileManager: FileManager = .default
  ) {
    self.fileManager = fileManager
    self.catalog = catalog
    self.cloner = cloner
    root = URL(fileURLWithPath: workspacePath).appending(
      path: ".otto/apps", directoryHint: .isDirectory)
    fileURL = root.appending(path: "apps.json")
    let directory =
      approvalsDirectory
      ?? (fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory()))
      .appending(path: "Otto/AppApprovals", directoryHint: .isDirectory)
    approvalsURL = directory.appending(path: "\(Self.spaceKey(root.path)).json")
    approvals =
      (try? WorkspaceJSONFile.load(
        [String: Approval].self, from: approvalsURL, fileManager: fileManager)) ?? [:]
    load()
  }

  private func load() {
    let saved: State?
    do {
      saved = try WorkspaceJSONFile.load(State.self, from: fileURL, fileManager: fileManager)
    } catch {
      // Never overwrite a file Otto can't read: keep it beside the new one and start empty.
      let aside = fileURL.deletingLastPathComponent().appending(
        path: "apps.json.unreadable-\(Int(Date().timeIntervalSince1970))")
      try? fileManager.moveItem(at: fileURL, to: aside)
      persistenceError =
        "Otto couldn't read the saved apps list, so it kept a copy at \(aside.lastPathComponent) and started a new one."
      return
    }
    guard var saved else { return }
    for index in saved.apps.indices {
      var app = saved.apps[index]
      // A download cut off when Otto quit is not half-installed; say so and offer a retry.
      if app.status == .downloading {
        app.status = .failed
        app.statusMessage = "The download was interrupted. Try again."
      }
      // Run commands come from the files, never from the saved list.
      app.recipe =
        app.status == .ready
        ? Self.recipe(
          reference: app.reference, folder: folder(of: app), capability: app.metadata.capability)
        : nil
      app.runApproved = false
      app.approvedAt = nil
      if app.status == .ready, let approval = approvals[app.id],
        approval.commit == nil || approval.commit == Self.headCommit(of: folder(of: app))
      {
        app.runApproved = true
        app.approvedAt = approval.approvedAt
      }
      saved.apps[index] = app
    }
    state = saved
  }

  /// A short stable name for this space's approvals file.
  nonisolated static func spaceKey(_ path: String) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in path.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x0000_0100_0000_01b3
    }
    return String(hash, radix: 16)
  }

  public var apps: [InstalledApp] { state.apps.sorted { $0.addedAt > $1.addedAt } }

  /// Space all apps take on this Mac.
  public var totalBytes: Int64 { state.apps.reduce(0) { $0 + max($1.sizeBytes ?? 0, 0) } }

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

  /// True once an app is downloaded or downloading. A failed one can be added again.
  public func isInstalled(_ reference: AppReference) -> Bool {
    guard let app = app(id: reference.slug) else { return false }
    return app.status != .failed
  }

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
      // Different repositories can share a folder name (my_repo and my-repo); never mix them.
      guard Self.sameRepository(existing.reference, reference) else {
        throw AppError.slugConflict(existing.reference.fullName)
      }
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
    let needed =
      Self.spareBytes + (reference.source == .github ? max(metadata.downloadBytes ?? 0, 0) : 0)
    if let free = freeBytes(), free < needed {
      throw AppError.notEnoughSpace(
        ByteCountFormatter.string(fromByteCount: needed - free, countStyle: .file))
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
    app.recipe = nil
    app.sizeBytes = nil
    app.updatedAt = .now
    try forgetApproval(app.id)
    try upsert(app)

    let destination = root.appending(path: reference.slug, directoryHint: .isDirectory)
      .appending(path: "repo", directoryHint: .isDirectory)
    let outcome: (status: AppInstallStatus, message: String?, recipe: AppRunRecipe?, size: Int64?)
    do {
      try await removeFolder(destination.deletingLastPathComponent())
      try fileManager.createDirectory(
        at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
      try await cloner(reference.cloneURL, into: destination)
      let capability = metadata.capability
      let measured = await Task.detached(priority: .utility) {
        (
          Self.recipe(reference: reference, folder: destination, capability: capability),
          Self.folderSize(destination)
        )
      }.value
      outcome = (.ready, nil, measured.0, measured.1)
    } catch {
      outcome = (.failed, error.localizedDescription, nil, nil)
    }
    // Read the app again: the person may have changed its categories while it downloaded.
    var finished = self.app(id: reference.slug) ?? app
    finished.status = outcome.status
    finished.statusMessage = outcome.message
    finished.recipe = outcome.recipe
    finished.sizeBytes = outcome.size
    finished.updatedAt = .now
    try upsert(finished)
    return finished
  }

  // MARK: Managing

  /// Lets agents run an app's setup and start commands, or takes that back. The approval is for
  /// the commit that is downloaded now; a new download needs a new approval.
  public func setRunApproved(_ approved: Bool, for id: String) throws {
    guard var app = app(id: id) else { throw AppError.unknownApp(id) }
    if approved {
      guard app.status == .ready else { throw AppError.notDownloaded(app.name) }
      let now = Date()
      var next = approvals
      next[id] = Approval(commit: Self.headCommit(of: folder(of: app)), approvedAt: now)
      try saveApprovals(next)
      app.approvedAt = now
    } else {
      try forgetApproval(id)
      app.approvedAt = nil
    }
    app.runApproved = approved
    app.updatedAt = .now
    try upsert(app)
  }

  /// Deletes an app and everything Otto keeps for it: its folder (the code and anything it
  /// downloaded since), its approval and its place in categories. Returns the space freed.
  @discardableResult
  public func remove(_ id: String) async throws -> Int64 {
    guard let app = app(id: id) else { throw AppError.unknownApp(id) }
    guard !inProgress.contains(id) else { throw AppError.busy(app.name) }
    let folder = root.appending(path: app.id, directoryHint: .isDirectory)
    let freed = await Task.detached(priority: .utility) { Self.folderSize(folder) }.value
    try await removeFolder(folder)
    try forgetApproval(id)
    var next = state
    next.apps.removeAll { $0.id == id }
    try save(next)
    return freed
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
    try await remove(replacement.installed)
    return added
  }

  /// Fetches an app's facts again (for example its full download size, for apps added before
  /// Otto showed it). Categories, approval and files are untouched. Quietly does nothing offline.
  public func refreshDetails(_ id: String) async {
    guard let app = app(id: id), app.status == .ready,
      let fetched = try? await catalog.metadata(for: app.reference),
      var current = self.app(id: id)
    else { return }
    current.categoryIDs = categoryIDs(of: current)
    current.metadata = fetched
    try? upsert(current)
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

  nonisolated static func sameRepository(_ a: AppReference, _ b: AppReference) -> Bool {
    a.source == b.source && a.kind == b.kind
      && a.fullName.caseInsensitiveCompare(b.fullName) == .orderedSame
  }

  nonisolated static func recipe(
    reference: AppReference, folder: URL, capability: AppCapability
  ) -> AppRunRecipe {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    let packageURL = folder.appending(path: "package.json")
    var packageJSON: Data?
    // Symlinks were written as plain files, so this only ever reads inside the folder.
    if let size = try? packageURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 1_000_000
    {
      packageJSON = try? Data(contentsOf: packageURL)
    }
    return AppRunRecipe.detect(
      reference: reference, files: Set(names), packageJSON: packageJSON, capability: capability)
  }

  nonisolated static func folderSize(_ folder: URL) -> Int64 {
    guard
      let walker = FileManager.default.enumerator(
        at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
    else { return 0 }
    var total: Int64 = 0
    for case let url as URL in walker {
      total += Int64(
        (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
          .totalFileAllocatedSize ?? 0)
    }
    return total
  }

  /// The commit a clone is at, read from `.git` without running git.
  nonisolated static func headCommit(of folder: URL) -> String? {
    let git = folder.appending(path: ".git", directoryHint: .isDirectory)
    func read(_ path: String) -> String? {
      guard let data = try? Data(contentsOf: git.appending(path: path)), data.count < 100_000
      else { return nil }
      return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func isHash(_ text: String) -> Bool {
      (text.count == 40 || text.count == 64) && text.allSatisfy(\.isHexDigit)
    }
    guard let head = read("HEAD") else { return nil }
    guard head.hasPrefix("ref: ") else { return isHash(head) ? head : nil }
    let ref = String(head.dropFirst(5))
    guard ref.hasPrefix("refs/"), !ref.contains("..") else { return nil }
    if let direct = read(ref), isHash(direct) { return direct }
    for line in (read("packed-refs") ?? "").split(separator: "\n") {
      let parts = line.split(separator: " ")
      if parts.count == 2, parts[1] == ref, isHash(String(parts[0])) { return String(parts[0]) }
    }
    return nil
  }

  private func freeBytes() -> Int64? {
    var probe = root
    while !fileManager.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
      probe = probe.deletingLastPathComponent()
    }
    return (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
      .volumeAvailableCapacityForImportantUsage
  }

  /// Deletes `folder` only when it sits directly inside the apps folder. The deleting happens off
  /// the main thread, since a folder can hold gigabytes of weights.
  private func removeFolder(_ folder: URL) async throws {
    let candidate = folder.standardizedFileURL.resolvingSymlinksInPath()
    let base = root.standardizedFileURL.resolvingSymlinksInPath()
    guard candidate.deletingLastPathComponent().path == base.path,
      AppReference.validPart(candidate.lastPathComponent)
    else { throw AppError.unsafePath }
    try await Task.detached(priority: .utility) {
      guard FileManager.default.fileExists(atPath: candidate.path) else { return }
      try FileManager.default.removeItem(at: candidate)
    }.value
  }

  private func forgetApproval(_ id: String) throws {
    guard approvals[id] != nil else { return }
    var next = approvals
    next[id] = nil
    try saveApprovals(next)
  }

  private func saveApprovals(_ next: [String: Approval]) throws {
    try WorkspaceJSONFile.save(next, to: approvalsURL, fileManager: fileManager)
    approvals = next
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
