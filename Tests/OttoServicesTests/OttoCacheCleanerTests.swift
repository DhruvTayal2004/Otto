import Foundation
import OttoServices
import Testing

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

@Suite("Otto cache cleaner")
struct OttoCacheCleanerTests {
  @Test("LRU prunes oldest SwiftPM task directories until under byte cap")
  func lruPruningUnderByteCap() throws {
    let fixture = try CacheFixture()
    defer { fixture.cleanup() }

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    try fixture.createSwiftPMTask(
      name: "task-oldest",
      bytes: 1_000,
      modifiedAt: now.addingTimeInterval(-3_600)
    )
    try fixture.createSwiftPMTask(
      name: "task-middle",
      bytes: 1_000,
      modifiedAt: now.addingTimeInterval(-2_400)
    )
    try fixture.createSwiftPMTask(
      name: "task-newest",
      bytes: 1_000,
      modifiedAt: now.addingTimeInterval(-1_200)
    )

    let cleaner = OttoCacheCleaner(
      locations: fixture.locations,
      configuration: .init(swiftPMByteCap: 1_500, activeGraceInterval: 900)
    )

    let before = cleaner.summary(now: now)
    #expect(before.swiftPMBytes == 3_000)
    #expect(before.swiftPMTaskCount == 3)

    let report = cleaner.pruneForMaintenance(now: now)
    #expect(report.removedSwiftPMTasks == 2)
    #expect(report.reclaimedBytes == 2_000)
    #expect(report.remainingBytes == 1_000)
    #expect(!FileManager.default.fileExists(atPath: fixture.swiftPMTaskURL("task-oldest").path))
    #expect(!FileManager.default.fileExists(atPath: fixture.swiftPMTaskURL("task-middle").path))
    #expect(FileManager.default.fileExists(atPath: fixture.swiftPMTaskURL("task-newest").path))
  }

  @Test("Preserves recently modified and live-locked SwiftPM task directories")
  func preservesActiveSwiftPMTasks() throws {
    let fixture = try CacheFixture()
    defer { fixture.cleanup() }

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    try fixture.createSwiftPMTask(
      name: "task-recent",
      bytes: 2_000,
      modifiedAt: now.addingTimeInterval(-300)  // 5 minutes ago (< 15 min grace)
    )
    let lockedDir = try fixture.createSwiftPMTask(
      name: "task-locked",
      bytes: 2_000,
      modifiedAt: now.addingTimeInterval(-7_200)  // 2 hours ago, but live PID lock
    )
    let lockDir = lockedDir.appending(path: "active.lock", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
    try Data("\(getpid())\n".utf8).write(to: lockDir.appending(path: "pid"))
    // Reset mtime on lockDir/lockedDir so only the live PID protects it.
    try fixture.setModificationDate(now.addingTimeInterval(-7_200), at: lockDir)
    try fixture.setModificationDate(now.addingTimeInterval(-7_200), at: lockedDir)

    try fixture.createSwiftPMTask(
      name: "task-stale",
      bytes: 1_500,
      modifiedAt: now.addingTimeInterval(-7_200)
    )

    let cleaner = OttoCacheCleaner(
      locations: fixture.locations,
      configuration: .init(swiftPMByteCap: 500, activeGraceInterval: 900)
    )

    let before = cleaner.summary(now: now)
    #expect(before.swiftPMBytes == 1_500)
    #expect(before.activeProtectedCount == 2)

    let report = cleaner.cleanAll(now: now)
    #expect(report.removedSwiftPMTasks == 1)
    #expect(report.reclaimedBytes == 1_500)
    #expect(report.skippedActiveItems == 2)
    #expect(FileManager.default.fileExists(atPath: fixture.swiftPMTaskURL("task-recent").path))
    #expect(FileManager.default.fileExists(atPath: fixture.swiftPMTaskURL("task-locked").path))
    #expect(!FileManager.default.fileExists(atPath: fixture.swiftPMTaskURL("task-stale").path))
  }

  @Test(
    "Prunes inactive worktree .build directories while leaving source files and active builds untouched"
  )
  func worktreeBuildPruningSafety() throws {
    let fixture = try CacheFixture()
    defer { fixture.cleanup() }

    let now = Date(timeIntervalSince1970: 1_800_000_000)

    // Inactive worktree with source code + old .build
    let staleWorktree = fixture.worktreeRoot.appending(
      path: "agent-stale", directoryHint: .isDirectory)
    let staleSource = staleWorktree.appending(path: "Sources/Feature.swift")
    try FileManager.default.createDirectory(
      at: staleSource.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("struct Feature {}\n".utf8).write(to: staleSource)
    let staleBuild = staleWorktree.appending(path: ".build", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: staleBuild, withIntermediateDirectories: true)
    let staleArtifact = staleBuild.appending(path: "debug.bin")
    try Data(repeating: 0xAA, count: 4_096).write(to: staleArtifact)
    try fixture.setModificationDate(now.addingTimeInterval(-3_600), at: staleArtifact)
    try fixture.setModificationDate(now.addingTimeInterval(-3_600), at: staleBuild)

    // Active worktree with recently modified .build
    let activeWorktree = fixture.worktreeRoot.appending(
      path: "agent-active", directoryHint: .isDirectory)
    let activeBuild = activeWorktree.appending(path: ".build", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: activeBuild, withIntermediateDirectories: true)
    let activeArtifact = activeBuild.appending(path: "debug.bin")
    try Data(repeating: 0xBB, count: 2_048).write(to: activeArtifact)
    try fixture.setModificationDate(now.addingTimeInterval(-120), at: activeArtifact)
    try fixture.setModificationDate(now.addingTimeInterval(-120), at: activeBuild)

    // Symlink target outside cache root must never be deleted
    let outsideFile = fixture.root.appending(path: "do-not-delete.txt")
    try Data("precious\n".utf8).write(to: outsideFile)
    let symlinkInCache = fixture.appCacheDir.appending(path: "escape-link")
    try FileManager.default.createSymbolicLink(at: symlinkInCache, withDestinationURL: outsideFile)

    // Regular regenerable app cache file
    let appCacheFile = fixture.appCacheDir.appending(path: "url-cache.db")
    try Data(repeating: 0xCC, count: 512).write(to: appCacheFile)

    // Hidden metadata is not a task cache. Maintenance locking is tested separately.
    let hiddenLock = fixture.swiftPMRoot.appending(path: ".metadata", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: hiddenLock, withIntermediateDirectories: true)

    let cleaner = OttoCacheCleaner(
      locations: fixture.locations,
      configuration: .init(swiftPMByteCap: 10_000, activeGraceInterval: 900)
    )

    let summary = cleaner.summary(now: now)
    #expect(summary.worktreeBuildBytes == 4_096)
    #expect(summary.worktreeBuildCount == 1)
    #expect(summary.appCacheBytes == 512)
    #expect(summary.activeProtectedCount == 1)
    #expect(summary.totalBytes == 4_608)

    let report = cleaner.cleanAll(now: now)
    #expect(report.removedWorktreeBuilds == 1)
    #expect(report.removedAppCacheItems == 1)
    #expect(report.reclaimedBytes == 4_608)
    #expect(report.skippedActiveItems == 1)
    #expect(report.remainingBytes == 0)

    #expect(!FileManager.default.fileExists(atPath: staleBuild.path))
    #expect(FileManager.default.fileExists(atPath: staleSource.path))
    #expect(FileManager.default.fileExists(atPath: activeBuild.path))
    #expect(FileManager.default.fileExists(atPath: outsideFile.path))
    #expect(FileManager.default.fileExists(atPath: hiddenLock.path))
    #expect(!FileManager.default.fileExists(atPath: appCacheFile.path))
  }

  @Test("Unrecognised folders and unknown lock owners are preserved")
  func preservesUnknownFoldersAndLocks() throws {
    let fixture = try CacheFixture()
    defer { fixture.cleanup() }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let task = try fixture.createSwiftPMTask(
      name: "locked", bytes: 500, modifiedAt: now.addingTimeInterval(-7200))
    try Data().write(to: task.appending(path: "active.lock"))
    try fixture.setModificationDate(now.addingTimeInterval(-7200), at: task)
    let unknown = fixture.swiftPMRoot.appending(path: "important")
    try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: unknown.appending(path: "source.swift"))
    try fixture.setModificationDate(now.addingTimeInterval(-7200), at: unknown)
    let cleaner = OttoCacheCleaner(
      locations: fixture.locations, configuration: .init(swiftPMByteCap: 0, activeGraceInterval: 0))
    let report = cleaner.cleanAll(now: now)
    #expect(report.removedSwiftPMTasks == 0)
    #expect(FileManager.default.fileExists(atPath: task.path))
    #expect(FileManager.default.fileExists(atPath: unknown.path))
  }

  @Test("Maintenance yields to the shared SwiftPM admission lock")
  func respectsSharedMaintenanceLock() throws {
    let fixture = try CacheFixture()
    defer { fixture.cleanup() }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let task = try fixture.createSwiftPMTask(
      name: "stale", bytes: 100, modifiedAt: now.addingTimeInterval(-7200))
    let lock = fixture.swiftPMRoot.appending(path: ".prune.lock")
    try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
    try Data("\(getpid())\n".utf8).write(to: lock.appending(path: "pid"))
    let cleaner = OttoCacheCleaner(
      locations: fixture.locations, configuration: .init(swiftPMByteCap: 0))
    #expect(cleaner.cleanAll(now: now).maintenanceDeferred)
    let suite = "otto.cache.deferred.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(cleaner.runAutomaticPruneIfDue(defaults: defaults, now: now) == nil)
    #expect(defaults.object(forKey: OttoCacheCleaner.lastAutomaticPruneKey) == nil)
    #expect(FileManager.default.fileExists(atPath: task.path))
    #expect(FileManager.default.fileExists(atPath: lock.path))
  }

  @Test("Live locations include runtime roots and sibling managed coding worktrees")
  func resolvesManagedWorktreeLocations() {
    let workspace = "/example/Documents/Muse Workspace"
    let locations = OttoCacheCleaner.Locations.live(workspacePaths: [workspace, workspace])
    let paths = locations.worktreeRoots.map(\.path)
    #expect(paths.contains("/example/Documents/Otto-worktrees"))
    #expect(paths.contains("/example/Documents/Muse-worktrees"))
    #expect(paths.contains("/example/Documents/Muse Workspace/.otto-worktrees"))
    #expect(Set(paths).count == paths.count)
  }

  @Test("Old worktree snapshots survive a build using a custom external task lock")
  func preservesSnapshotsWithExternalCustomLocks() throws {
    let fixture = try CacheFixture()
    defer { fixture.cleanup() }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let build = fixture.worktreeRoot.appending(path: "snapshot-worker/.build")
    let snapshot = build.appending(path: "swift-source.nosync")
    try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
    let source = snapshot.appending(path: "Package.swift")
    try Data("// compiler input".utf8).write(to: source)
    let externalLock = fixture.root.appending(path: "custom-state/person-selected-task/active.lock")
    try FileManager.default.createDirectory(at: externalLock, withIntermediateDirectories: true)
    try Data("\(getpid())\n".utf8).write(to: externalLock.appending(path: "pid"))
    for item in [source, snapshot, build] {
      try fixture.setModificationDate(now.addingTimeInterval(-24 * 3600), at: item)
    }
    let cleaner = OttoCacheCleaner(
      locations: fixture.locations, configuration: .init(activeGraceInterval: 0))
    let report = cleaner.cleanAll(now: now)
    #expect(report.removedWorktreeBuilds == 0)
    #expect(report.skippedActiveItems == 1)
    #expect(FileManager.default.fileExists(atPath: source.path))
    #expect(FileManager.default.fileExists(atPath: externalLock.path))
  }

  @Test("Automatic startup pruning is throttled to once per 24 hours")
  func automaticPruneThrottling() throws {
    let fixture = try CacheFixture()
    defer { fixture.cleanup() }

    let suiteName = "otto.cache.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    try fixture.createSwiftPMTask(
      name: "task-1",
      bytes: 2_000,
      modifiedAt: t0.addingTimeInterval(-3_600)
    )

    let cleaner = OttoCacheCleaner(
      locations: fixture.locations,
      configuration: .init(
        swiftPMByteCap: 500,
        activeGraceInterval: 900,
        automaticPruneInterval: 24 * 60 * 60
      )
    )

    let first = cleaner.runAutomaticPruneIfDue(defaults: defaults, now: t0)
    #expect(first?.removedSwiftPMTasks == 1)
    #expect(first?.reclaimedBytes == 2_000)

    // Add another stale cache 1 hour later: should be skipped due to 24h throttle.
    let t1 = t0.addingTimeInterval(3_600)
    try fixture.createSwiftPMTask(
      name: "task-2",
      bytes: 2_000,
      modifiedAt: t1.addingTimeInterval(-3_600)
    )
    let throttled = cleaner.runAutomaticPruneIfDue(defaults: defaults, now: t1)
    #expect(throttled == nil)
    #expect(FileManager.default.fileExists(atPath: fixture.swiftPMTaskURL("task-2").path))

    // 25 hours after first run: due again and prunes task-2.
    let t2 = t0.addingTimeInterval(25 * 60 * 60)
    let second = cleaner.runAutomaticPruneIfDue(defaults: defaults, now: t2)
    #expect(second?.removedSwiftPMTasks == 1)
    #expect(second?.reclaimedBytes == 2_000)
    #expect(!FileManager.default.fileExists(atPath: fixture.swiftPMTaskURL("task-2").path))
  }
}

private struct CacheFixture {
  let root: URL
  let swiftPMRoot: URL
  let appCacheDir: URL
  let worktreeRoot: URL

  var locations: OttoCacheCleaner.Locations {
    OttoCacheCleaner.Locations(
      swiftPMCacheRoot: swiftPMRoot,
      appCacheDirectories: [appCacheDir],
      worktreeRoots: [worktreeRoot]
    )
  }

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appending(
        path: "otto-cache-test-\(UUID().uuidString.prefix(10))", directoryHint: .isDirectory)
    swiftPMRoot = root.appending(path: "SwiftPM", directoryHint: .isDirectory)
    appCacheDir = root.appending(path: "io.openotto.desktop", directoryHint: .isDirectory)
    worktreeRoot = root.appending(path: ".otto-worktrees", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: swiftPMRoot, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: appCacheDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: worktreeRoot, withIntermediateDirectories: true)
  }

  func cleanup() {
    try? FileManager.default.removeItem(at: root)
  }

  func swiftPMTaskURL(_ name: String) -> URL {
    swiftPMRoot.appending(path: name, directoryHint: .isDirectory)
  }

  @discardableResult
  func createSwiftPMTask(name: String, bytes: Int, modifiedAt: Date) throws -> URL {
    let taskDir = swiftPMTaskURL(name)
    let buildDir = taskDir.appending(path: "build", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
    let payload = buildDir.appending(path: "artifact.o")
    try Data(repeating: 0x42, count: bytes).write(to: payload)
    try setModificationDate(modifiedAt, at: payload)
    try setModificationDate(modifiedAt, at: buildDir)
    try setModificationDate(modifiedAt, at: taskDir)
    return taskDir
  }

  func setModificationDate(_ date: Date, at url: URL) throws {
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
  }
}
