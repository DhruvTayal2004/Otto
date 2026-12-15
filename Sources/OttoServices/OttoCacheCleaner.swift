import Foundation
import OttoModels

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Measures and safely prunes Otto's regenerable build and app caches.
///
/// Safety invariants:
/// - Never follows symlinks when measuring or deleting.
/// - Never deletes a SwiftPM task cache or worktree `.build` directory that has a live or unknown lock owner, or
///   was modified within `configuration.activeGraceInterval` (15 minutes by default).
/// - Inside worktree roots, only ever removes directories literally named `.build`, leaving source
///   files, `.git` metadata, and uncommitted work completely untouched.
public struct OttoCacheCleaner: Sendable {
  public static let lastAutomaticPruneKey = "otto.cache.lastAutomaticPruneAt"
  public static let defaultSwiftPMByteCap: UInt64 = 5 * 1024 * 1024 * 1024
  public static let defaultActiveGraceInterval: TimeInterval = 15 * 60
  public static let defaultAutomaticPruneInterval: TimeInterval = 24 * 60 * 60
  public static let defaultStartupDelay: Duration = .seconds(30)

  public struct Locations: Sendable, Equatable {
    public var swiftPMCacheRoot: URL
    public var appCacheDirectories: [URL]
    public var worktreeRoots: [URL]

    public init(
      swiftPMCacheRoot: URL,
      appCacheDirectories: [URL] = [],
      worktreeRoots: [URL] = []
    ) {
      self.swiftPMCacheRoot = swiftPMCacheRoot.standardizedFileURL
      self.appCacheDirectories = Self.deduplicated(appCacheDirectories)
      self.worktreeRoots = Self.deduplicated(worktreeRoots)
    }

    public static func live(
      workspacePaths: [String] = [],
      homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
      fileManager: FileManager = .default
    ) -> Locations {
      let cachesRoot =
        homeDirectory
        .appending(path: "Library", directoryHint: .isDirectory)
        .appending(path: "Caches", directoryHint: .isDirectory)

      let preferredSwiftPM =
        cachesRoot
        .appending(path: OttoNames.applicationSupportFolder, directoryHint: .isDirectory)
        .appending(path: "SwiftPM", directoryHint: .isDirectory)
      let legacySwiftPM =
        cachesRoot
        .appending(path: OttoNames.legacyApplicationSupportFolder, directoryHint: .isDirectory)
        .appending(path: "SwiftPM", directoryHint: .isDirectory)
      let swiftPMRoot: URL =
        if !fileManager.fileExists(atPath: preferredSwiftPM.path),
          fileManager.fileExists(atPath: legacySwiftPM.path)
        {
          legacySwiftPM
        } else {
          preferredSwiftPM
        }

      let appCaches = [
        cachesRoot.appending(path: OttoNames.releaseBundleIdentifier, directoryHint: .isDirectory),
        cachesRoot.appending(
          path: OttoNames.developmentBundleIdentifier, directoryHint: .isDirectory),
      ]

      var worktrees: [URL] = []
      for workspace in workspacePaths where !workspace.isEmpty {
        let root = URL(fileURLWithPath: workspace, isDirectory: true)
        worktrees.append(
          root.appending(path: OttoNames.agentWorktreesFolder, directoryHint: .isDirectory))
        worktrees.append(
          root.appending(path: OttoNames.legacyAgentWorktreesFolder, directoryHint: .isDirectory))
        let parent = root.deletingLastPathComponent()
        worktrees.append(parent.appending(path: "Otto-worktrees", directoryHint: .isDirectory))
        worktrees.append(parent.appending(path: "Muse-worktrees", directoryHint: .isDirectory))
      }

      return Locations(
        swiftPMCacheRoot: swiftPMRoot,
        appCacheDirectories: appCaches,
        worktreeRoots: worktrees
      )
    }

    private static func deduplicated(_ urls: [URL]) -> [URL] {
      var seen: Set<String> = []
      var result: [URL] = []
      for url in urls {
        let standardized = url.standardizedFileURL
        if seen.insert(standardized.path).inserted {
          result.append(standardized)
        }
      }
      return result
    }
  }

  public struct Configuration: Sendable, Equatable {
    public var swiftPMByteCap: UInt64
    public var activeGraceInterval: TimeInterval
    public var automaticPruneInterval: TimeInterval

    public init(
      swiftPMByteCap: UInt64 = OttoCacheCleaner.defaultSwiftPMByteCap,
      activeGraceInterval: TimeInterval = OttoCacheCleaner.defaultActiveGraceInterval,
      automaticPruneInterval: TimeInterval = OttoCacheCleaner.defaultAutomaticPruneInterval
    ) {
      self.swiftPMByteCap = swiftPMByteCap
      self.activeGraceInterval = activeGraceInterval
      self.automaticPruneInterval = automaticPruneInterval
    }
  }

  public struct CacheSummary: Sendable, Equatable {
    public var swiftPMBytes: UInt64
    public var appCacheBytes: UInt64
    public var worktreeBuildBytes: UInt64
    public var swiftPMTaskCount: Int
    public var worktreeBuildCount: Int
    public var activeProtectedCount: Int

    public var totalBytes: UInt64 {
      swiftPMBytes + appCacheBytes + worktreeBuildBytes
    }

    public init(
      swiftPMBytes: UInt64 = 0,
      appCacheBytes: UInt64 = 0,
      worktreeBuildBytes: UInt64 = 0,
      swiftPMTaskCount: Int = 0,
      worktreeBuildCount: Int = 0,
      activeProtectedCount: Int = 0
    ) {
      self.swiftPMBytes = swiftPMBytes
      self.appCacheBytes = appCacheBytes
      self.worktreeBuildBytes = worktreeBuildBytes
      self.swiftPMTaskCount = swiftPMTaskCount
      self.worktreeBuildCount = worktreeBuildCount
      self.activeProtectedCount = activeProtectedCount
    }
  }

  public struct PruneReport: Sendable, Equatable {
    public var reclaimedBytes: UInt64
    public var removedSwiftPMTasks: Int
    public var removedWorktreeBuilds: Int
    public var removedAppCacheItems: Int
    public var skippedActiveItems: Int
    public var remainingBytes: UInt64
    public var maintenanceDeferred: Bool

    public var formattedReclaimed: String {
      OttoCacheCleaner.formatByteCount(reclaimedBytes)
    }

    public init(
      reclaimedBytes: UInt64 = 0,
      removedSwiftPMTasks: Int = 0,
      removedWorktreeBuilds: Int = 0,
      removedAppCacheItems: Int = 0,
      skippedActiveItems: Int = 0,
      remainingBytes: UInt64 = 0,
      maintenanceDeferred: Bool = false
    ) {
      self.reclaimedBytes = reclaimedBytes
      self.removedSwiftPMTasks = removedSwiftPMTasks
      self.removedWorktreeBuilds = removedWorktreeBuilds
      self.removedAppCacheItems = removedAppCacheItems
      self.skippedActiveItems = skippedActiveItems
      self.remainingBytes = remainingBytes
      self.maintenanceDeferred = maintenanceDeferred
    }
  }

  private struct CandidateDirectory {
    var url: URL
    var sizeBytes: UInt64
    var lastModified: Date
    var isActive: Bool
  }

  public let locations: Locations
  public let configuration: Configuration

  public init(
    locations: Locations,
    configuration: Configuration = Configuration()
  ) {
    self.locations = locations
    self.configuration = configuration
  }

  public static func formatByteCount(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
  }

  public static func shouldRunAutomaticPrune(
    lastPruneAt: Date?,
    now: Date = .now,
    interval: TimeInterval = defaultAutomaticPruneInterval
  ) -> Bool {
    guard let lastPruneAt else { return true }
    return now.timeIntervalSince(lastPruneAt) >= interval
  }

  /// Computes current reclaimable cache size across SwiftPM task caches, app caches, and
  /// inactive worktree `.build` directories. Active/recently modified build directories are
  /// excluded from the reclaimable total and counted in `activeProtectedCount`.
  public func summary(now: Date = .now) -> CacheSummary {
    let fileManager = FileManager.default
    let swiftPMTasks = discoverSwiftPMTasks(now: now, fileManager: fileManager)
    let worktreeBuilds = discoverWorktreeBuilds(now: now, fileManager: fileManager)

    let reclaimableSwiftPM = swiftPMTasks.filter { !$0.isActive }
    let reclaimableBuilds = worktreeBuilds.filter { !$0.isActive }
    let activeCount =
      swiftPMTasks.count - reclaimableSwiftPM.count
      + worktreeBuilds.count - reclaimableBuilds.count

    let appCacheBytes = measureAppCaches(fileManager: fileManager)

    return CacheSummary(
      swiftPMBytes: reclaimableSwiftPM.reduce(0) { $0 + $1.sizeBytes },
      appCacheBytes: appCacheBytes,
      worktreeBuildBytes: reclaimableBuilds.reduce(0) { $0 + $1.sizeBytes },
      swiftPMTaskCount: reclaimableSwiftPM.count,
      worktreeBuildCount: reclaimableBuilds.count,
      activeProtectedCount: activeCount
    )
  }

  /// Runs a lightweight maintenance pass suitable for automatic background execution:
  /// - LRU-prunes `swiftPMCacheRoot` down to `configuration.swiftPMByteCap` (keeping the most
  ///   recently used task caches and never touching active/recently-modified ones).
  /// - Removes inactive `.build` directories inside managed worktree roots.
  public func pruneForMaintenance(now: Date = .now) -> PruneReport {
    prune(swiftPMByteCap: configuration.swiftPMByteCap, includeAppCaches: false, now: now)
  }

  /// Cleans all reclaimable Otto caches (user-initiated from Settings):
  /// - Removes all inactive SwiftPM task caches (still preserving active/recently-modified ones).
  /// - Removes all inactive worktree `.build` directories.
  /// - Removes regenerable items inside Otto's app cache directories.
  public func cleanAll(now: Date = .now) -> PruneReport {
    prune(swiftPMByteCap: 0, includeAppCaches: true, now: now)
  }

  /// Runs `pruneForMaintenance(now:)` if at least `configuration.automaticPruneInterval` has
  /// elapsed since the last recorded automatic prune in `defaults`.
  @discardableResult
  public func runAutomaticPruneIfDue(
    defaults: UserDefaults = .standard,
    now: Date = .now
  ) -> PruneReport? {
    let stored = defaults.object(forKey: Self.lastAutomaticPruneKey) as? Double
    let lastDate = stored.map(Date.init(timeIntervalSince1970:))
    guard
      Self.shouldRunAutomaticPrune(
        lastPruneAt: lastDate,
        now: now,
        interval: configuration.automaticPruneInterval
      )
    else { return nil }

    let report = pruneForMaintenance(now: now)
    guard !report.maintenanceDeferred else { return nil }
    defaults.set(now.timeIntervalSince1970, forKey: Self.lastAutomaticPruneKey)
    return report
  }

  // MARK: - Private implementation

  private func prune(
    swiftPMByteCap: UInt64,
    includeAppCaches: Bool,
    now: Date
  ) -> PruneReport {
    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: locations.swiftPMCacheRoot.path) {
      try? fileManager.createDirectory(
        at: locations.swiftPMCacheRoot, withIntermediateDirectories: true)
    }
    guard Self.isRealDirectory(locations.swiftPMCacheRoot, fileManager: fileManager) else {
      return PruneReport(remainingBytes: summary(now: now).totalBytes, maintenanceDeferred: true)
    }
    let pruneLock = locations.swiftPMCacheRoot.appending(path: ".prune.lock")
    var acquired = false
    do {
      try fileManager.createDirectory(at: pruneLock, withIntermediateDirectories: false)
      acquired = true
      try Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8).write(
        to: pruneLock.appending(path: "pid"))
    } catch {
      if acquired { try? fileManager.removeItem(at: pruneLock) }
      return PruneReport(remainingBytes: summary(now: now).totalBytes, maintenanceDeferred: true)
    }
    defer { try? fileManager.removeItem(at: pruneLock) }
    var reclaimedBytes: UInt64 = 0
    var removedSwiftPMTasks = 0
    var removedWorktreeBuilds = 0
    var removedAppCacheItems = 0
    var skippedActiveItems = 0

    // 1. SwiftPM LRU pruning
    let swiftPMTasks = discoverSwiftPMTasks(now: now, fileManager: fileManager)
    var swiftPMTotal = swiftPMTasks.reduce(UInt64(0)) { $0 + $1.sizeBytes }
    let activeSwiftPM = swiftPMTasks.filter(\.isActive)
    if swiftPMTotal > swiftPMByteCap {
      skippedActiveItems += activeSwiftPM.count
      let oldestFirst =
        swiftPMTasks
        .filter { !$0.isActive }
        .sorted { lhs, rhs in
          if lhs.lastModified != rhs.lastModified {
            return lhs.lastModified < rhs.lastModified
          }
          return lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }

      for candidate in oldestFirst where swiftPMTotal > swiftPMByteCap {
        guard
          !Self.hasLiveLock(
            at: candidate.url.appending(path: "active.lock"), fileManager: fileManager)
        else {
          skippedActiveItems += 1
          continue
        }
        if Self.removeItemSafely(at: candidate.url, fileManager: fileManager) {
          reclaimedBytes += candidate.sizeBytes
          swiftPMTotal =
            swiftPMTotal >= candidate.sizeBytes ? swiftPMTotal - candidate.sizeBytes : 0
          removedSwiftPMTasks += 1
        }
      }
    }

    // 2. Inactive worktree .build pruning
    let worktreeBuilds = discoverWorktreeBuilds(now: now, fileManager: fileManager)
    for candidate in worktreeBuilds {
      if candidate.isActive
        || Self.hasLiveLock(at: candidate.url.appending(path: ".lock"), fileManager: fileManager)
        || Self.hasSourceSnapshot(in: candidate.url, fileManager: fileManager)
      {
        skippedActiveItems += 1
        continue
      }
      if Self.removeItemSafely(at: candidate.url, fileManager: fileManager) {
        reclaimedBytes += candidate.sizeBytes
        removedWorktreeBuilds += 1
      }
    }

    // 3. App cache directories (manual clean only)
    if includeAppCaches {
      for cacheDir in locations.appCacheDirectories {
        guard Self.isRealDirectory(cacheDir, fileManager: fileManager) else { continue }
        guard
          let children = try? fileManager.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
          )
        else { continue }
        for child in children {
          guard !Self.isSymbolicLink(child, fileManager: fileManager) else { continue }
          if child.lastPathComponent == ".lock" || child.lastPathComponent == "active.lock" {
            continue
          }
          let itemBytes = Self.measureSize(of: child, fileManager: fileManager)
          if Self.removeItemSafely(at: child, fileManager: fileManager) {
            reclaimedBytes += itemBytes
            removedAppCacheItems += 1
          }
        }
      }
    }

    let after = summary(now: now)
    return PruneReport(
      reclaimedBytes: reclaimedBytes,
      removedSwiftPMTasks: removedSwiftPMTasks,
      removedWorktreeBuilds: removedWorktreeBuilds,
      removedAppCacheItems: removedAppCacheItems,
      skippedActiveItems: skippedActiveItems,
      remainingBytes: after.totalBytes
    )
  }

  private func discoverSwiftPMTasks(now: Date, fileManager: FileManager) -> [CandidateDirectory] {
    guard Self.isRealDirectory(locations.swiftPMCacheRoot, fileManager: fileManager) else {
      return []
    }
    guard
      let children = try? fileManager.contentsOfDirectory(
        at: locations.swiftPMCacheRoot,
        includingPropertiesForKeys: nil,
        options: []
      )
    else { return [] }

    var candidates: [CandidateDirectory] = []
    for child in children {
      let name = child.lastPathComponent
      if name.hasPrefix(".") { continue }
      guard Self.isRealDirectory(child, fileManager: fileManager),
        ["build", "cache", "logs"].contains(where: {
          Self.isRealDirectory(child.appending(path: $0), fileManager: fileManager)
        })
      else { continue }
      let lastModified = Self.effectiveModificationDate(of: child, fileManager: fileManager)
      let lockURL = child.appending(path: "active.lock")
      let isActive =
        Self.hasLiveLock(at: lockURL, fileManager: fileManager)
        || now.timeIntervalSince(lastModified) < configuration.activeGraceInterval
      let sizeBytes = Self.measureSize(of: child, fileManager: fileManager)
      candidates.append(
        CandidateDirectory(
          url: child,
          sizeBytes: sizeBytes,
          lastModified: lastModified,
          isActive: isActive
        ))
    }
    return candidates
  }

  private func discoverWorktreeBuilds(now: Date, fileManager: FileManager) -> [CandidateDirectory] {
    var candidates: [CandidateDirectory] = []
    var seenBuildPaths: Set<String> = []

    for worktreeRoot in locations.worktreeRoots {
      guard Self.isRealDirectory(worktreeRoot, fileManager: fileManager) else { continue }
      guard
        let worktrees = try? fileManager.contentsOfDirectory(
          at: worktreeRoot,
          includingPropertiesForKeys: nil,
          options: []
        )
      else { continue }

      for worktree in worktrees {
        if worktree.lastPathComponent.hasPrefix(".") { continue }
        guard Self.isRealDirectory(worktree, fileManager: fileManager) else { continue }
        let buildDir = worktree.appending(path: ".build", directoryHint: .isDirectory)
          .standardizedFileURL
        guard seenBuildPaths.insert(buildDir.path).inserted else { continue }
        guard Self.isRealDirectory(buildDir, fileManager: fileManager) else { continue }

        let lastModified = Self.effectiveModificationDate(of: buildDir, fileManager: fileManager)
        let lockURL = buildDir.appending(path: ".lock")
        let isActive =
          Self.hasLiveLock(at: lockURL, fileManager: fileManager)
          || Self.hasSourceSnapshot(in: buildDir, fileManager: fileManager)
          || now.timeIntervalSince(lastModified) < configuration.activeGraceInterval
        let sizeBytes = Self.measureSize(of: buildDir, fileManager: fileManager)
        candidates.append(
          CandidateDirectory(
            url: buildDir,
            sizeBytes: sizeBytes,
            lastModified: lastModified,
            isActive: isActive
          ))
      }
    }
    return candidates
  }

  private func measureAppCaches(fileManager: FileManager) -> UInt64 {
    var total: UInt64 = 0
    for cacheDir in locations.appCacheDirectories {
      guard Self.isRealDirectory(cacheDir, fileManager: fileManager) else { continue }
      guard
        let children = try? fileManager.contentsOfDirectory(
          at: cacheDir,
          includingPropertiesForKeys: nil,
          options: []
        )
      else { continue }
      for child in children {
        guard !Self.isSymbolicLink(child, fileManager: fileManager) else { continue }
        if child.lastPathComponent == ".lock" || child.lastPathComponent == "active.lock" {
          continue
        }
        total += Self.measureSize(of: child, fileManager: fileManager)
      }
    }
    return total
  }

  // MARK: - Filesystem helpers

  private static func isRealDirectory(_ url: URL, fileManager: FileManager) -> Bool {
    guard
      let attrs = try? fileManager.attributesOfItem(atPath: url.path),
      let type = attrs[.type] as? FileAttributeType
    else { return false }
    return type == .typeDirectory
  }

  private static func isSymbolicLink(_ url: URL, fileManager: FileManager) -> Bool {
    guard
      let attrs = try? fileManager.attributesOfItem(atPath: url.path),
      let type = attrs[.type] as? FileAttributeType
    else { return false }
    return type == .typeSymbolicLink
  }

  private static func effectiveModificationDate(of directory: URL, fileManager: FileManager) -> Date
  {
    var latest =
      (try? fileManager.attributesOfItem(atPath: directory.path)[.modificationDate] as? Date)
      ?? .distantPast
    if let children = try? fileManager.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey],
      options: []
    ) {
      for child in children {
        guard
          let values = try? child.resourceValues(
            forKeys: [.contentModificationDateKey, .isSymbolicLinkKey]),
          values.isSymbolicLink != true,
          let childDate = values.contentModificationDate
        else { continue }
        if childDate > latest {
          latest = childDate
        }
      }
    }
    return latest
  }

  /// Wrapper snapshots can remain in use while their task lock lives under a custom state root.
  /// Keep them conservatively: their age and the absence of a local SwiftPM lock prove nothing.
  private static func hasSourceSnapshot(in buildURL: URL, fileManager: FileManager) -> Bool {
    (try? fileManager.attributesOfItem(atPath: buildURL.appending(path: "swift-source.nosync").path))
      != nil
  }

  private static func hasLiveLock(at lockURL: URL, fileManager: FileManager) -> Bool {
    if isSymbolicLink(lockURL, fileManager: fileManager) { return true }
    let pidFileURL: URL
    if isRealDirectory(lockURL, fileManager: fileManager) {
      pidFileURL = lockURL.appending(path: "pid")
    } else if fileManager.fileExists(atPath: lockURL.path) {
      pidFileURL = lockURL
    } else {
      return false
    }

    guard
      let raw = try? String(contentsOf: pidFileURL, encoding: .utf8),
      let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
      pid > 0
    else { return true }

    if kill(pid, 0) == 0 {
      return true
    }
    return errno == EPERM
  }

  private static func measureSize(of url: URL, fileManager: FileManager) -> UInt64 {
    if isSymbolicLink(url, fileManager: fileManager) {
      return 0
    }
    if !isRealDirectory(url, fileManager: fileManager) {
      let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
        .uint64Value
      return size ?? 0
    }

    var total: UInt64 = 0
    let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
    guard
      let enumerator = fileManager.enumerator(
        at: url,
        includingPropertiesForKeys: keys,
        options: []
      )
    else { return 0 }

    for case let itemURL as URL in enumerator {
      guard let values = try? itemURL.resourceValues(forKeys: Set(keys)) else { continue }
      if values.isSymbolicLink == true {
        enumerator.skipDescendants()
        continue
      }
      if values.isRegularFile == true, let size = values.fileSize, size > 0 {
        total += UInt64(size)
      }
    }
    return total
  }

  @discardableResult
  private static func removeItemSafely(at url: URL, fileManager: FileManager) -> Bool {
    do {
      try fileManager.removeItem(at: url)
      return true
    } catch {
      // SwiftPM checkouts can contain read-only files; relax owner write permissions and retry.
      makeWritableTree(at: url, fileManager: fileManager)
      do {
        try fileManager.removeItem(at: url)
        return true
      } catch {
        return false
      }
    }
  }

  private static func makeWritableTree(at url: URL, fileManager: FileManager) {
    func ensureWritable(_ item: URL, isDirectory: Bool) {
      guard
        let attrs = try? fileManager.attributesOfItem(atPath: item.path),
        let permissions = attrs[.posixPermissions] as? NSNumber
      else { return }
      let mode = permissions.uint16Value
      let needed: UInt16 = isDirectory ? 0o700 : 0o200
      if (mode & needed) != needed {
        try? fileManager.setAttributes([.posixPermissions: mode | needed], ofItemAtPath: item.path)
      }
    }

    guard !isSymbolicLink(url, fileManager: fileManager) else { return }
    let rootIsDir = isRealDirectory(url, fileManager: fileManager)
    ensureWritable(url, isDirectory: rootIsDir)
    guard rootIsDir else { return }

    if let enumerator = fileManager.enumerator(
      at: url,
      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
      options: []
    ) {
      for case let item as URL in enumerator {
        guard
          let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        else { continue }
        if values.isSymbolicLink == true {
          enumerator.skipDescendants()
          continue
        }
        ensureWritable(item, isDirectory: values.isDirectory == true)
      }
    }
  }
}
