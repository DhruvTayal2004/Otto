import Foundation
import OttoWorktrees
import Testing

@Suite("Git worktree safety")
struct GitWorktreeManagerTests {
  @Test("Creates isolated branches and refuses to delete dirty worktrees")
  func lifecycle() async throws {
    let root = URL(fileURLWithPath: "/tmp/otto-git-\(UUID().uuidString.prefix(10))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init"], at: root)
    try runGit(["config", "user.email", "otto@example.invalid"], at: root)
    try runGit(["config", "user.name", "Otto Tests"], at: root)
    try Data("baseline\n".utf8).write(to: root.appending(path: "README.md"))
    try runGit(["add", "README.md"], at: root)
    try runGit(["commit", "-m", "baseline"], at: root)

    let worktreeRoot = root.appending(path: "worktrees")
    let manager = GitWorktreeManager(
      repositoryPath: root.path,
      worktreeRootPath: worktreeRoot.path
    )
    let handle = try await manager.create(name: "Auth review")
    #expect(handle.branch.hasPrefix("otto/auth-review-"))
    #expect(FileManager.default.fileExists(atPath: handle.path))

    let file = URL(fileURLWithPath: handle.path).appending(path: "README.md")
    try Data("changed\n".utf8).write(to: file)
    #expect(try await manager.isDirty(handle))
    await #expect(throws: WorktreeError.self) { try await manager.cleanup(handle) }
    #expect(FileManager.default.fileExists(atPath: handle.path))

    try Data("baseline\n".utf8).write(to: file)
    try await manager.cleanup(handle)
    #expect(!FileManager.default.fileExists(atPath: handle.path))
  }

  @Test("Status reconciles staged, unstaged, and untracked files")
  func comprehensiveStatus() async throws {
    let root = URL(fileURLWithPath: "/tmp/otto-git-status-\(UUID().uuidString.prefix(10))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init"], at: root)
    try runGit(["config", "user.email", "otto@example.invalid"], at: root)
    try runGit(["config", "user.name", "Otto Tests"], at: root)
    try Data("baseline\n".utf8).write(to: root.appending(path: "README.md"))
    try runGit(["add", "README.md"], at: root)
    try runGit(["commit", "-m", "baseline"], at: root)

    let manager = GitWorktreeManager(
      repositoryPath: root.path,
      worktreeRootPath: root.appending(path: "worktrees").path
    )
    let handle = try await manager.create(name: "Status fixture")
    let worktree = URL(fileURLWithPath: handle.path)
    try Data("staged\n".utf8).write(to: worktree.appending(path: "README.md"))
    try runGit(["add", "README.md"], at: worktree)
    try Data("untracked\n".utf8).write(to: worktree.appending(path: "NEW.md"))

    let status = try await manager.status(handle)
    #expect(status.dirty)
    #expect(status.changedFiles == 2)
    #expect(status.diff.contains("README.md"))
    await #expect(throws: WorktreeError.self) { try await manager.cleanup(handle) }
  }

  @Test("Overlapping worker changes are refused before integration")
  func conflictRefusal() async throws {
    let root = URL(fileURLWithPath: "/tmp/otto-git-conflict-\(UUID().uuidString.prefix(10))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init"], at: root)
    try runGit(["config", "user.email", "otto@example.invalid"], at: root)
    try runGit(["config", "user.name", "Otto Tests"], at: root)
    try Data("baseline\n".utf8).write(to: root.appending(path: "shared.txt"))
    try runGit(["add", "shared.txt"], at: root)
    try runGit(["commit", "-m", "baseline"], at: root)

    let manager = GitWorktreeManager(
      repositoryPath: root.path,
      worktreeRootPath: root.appending(path: "worktrees").path)
    let first = try await manager.create(name: "First worker")
    let second = try await manager.create(name: "Second worker")
    try Data("first\n".utf8).write(
      to: URL(fileURLWithPath: first.path).appending(path: "shared.txt"))
    try Data("second\n".utf8).write(
      to: URL(fileURLWithPath: second.path).appending(path: "shared.txt"))

    let report = try await manager.conflicts(between: [first, second])
    #expect(report.overlappingPaths == ["shared.txt"])
    await #expect(throws: WorktreeError.self) {
      try await manager.validateNoConflicts(between: [first, second])
    }
    #expect(
      try String(contentsOf: root.appending(path: "shared.txt"), encoding: .utf8)
        == "baseline\n")
  }

  @Test("Committed worktree changes integrate into a clean repository")
  func integration() async throws {
    let root = URL(fileURLWithPath: "/tmp/otto-git-integrate-\(UUID().uuidString.prefix(10))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init"], at: root)
    try runGit(["config", "user.email", "otto@example.invalid"], at: root)
    try runGit(["config", "user.name", "Otto Tests"], at: root)
    try Data("baseline\n".utf8).write(to: root.appending(path: "README.md"))
    try runGit(["add", "README.md"], at: root)
    try runGit(["commit", "-m", "baseline"], at: root)

    let manager = GitWorktreeManager(
      repositoryPath: root.path,
      worktreeRootPath: root.appending(path: "worktrees").path)
    let handle = try await manager.create(name: "Integrated worker")
    let worktree = URL(fileURLWithPath: handle.path)
    try Data("integrated\n".utf8).write(to: worktree.appending(path: "README.md"))
    try runGit(["add", "README.md"], at: worktree)
    try runGit(["commit", "-m", "integrated change"], at: worktree)

    let result = try await manager.integrate(handle)
    #expect(result.commits.count == 1)
    #expect(result.repositoryHead.count == 40)
    #expect(
      try String(contentsOf: root.appending(path: "README.md"), encoding: .utf8)
        == "integrated\n")
  }

  @Test("Worktrees made before the rename keep integrating after .muse-worktrees moves")
  func legacyWorktreeRoot() async throws {
    let root = URL(fileURLWithPath: "/tmp/otto-git-legacy-\(UUID().uuidString.prefix(10))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init"], at: root)
    try runGit(["config", "user.email", "otto@example.invalid"], at: root)
    try runGit(["config", "user.name", "Otto Tests"], at: root)
    try Data("baseline\n".utf8).write(to: root.appending(path: "README.md"))
    try Data(".otto-worktrees/\n".utf8).write(to: root.appending(path: ".gitignore"))
    try runGit(["add", "README.md", ".gitignore"], at: root)
    try runGit(["commit", "-m", "baseline"], at: root)

    // A worktree Muse created under the old folder name.
    let legacyPath = root.appending(path: ".muse-worktrees/old-agent").path
    try runGit(["worktree", "add", "-b", "muse/old-agent", legacyPath, "HEAD"], at: root)
    let legacyHandle = WorktreeHandle(branch: "muse/old-agent", path: legacyPath)

    // Creating a new worktree moves the folder and leaves a symlink behind.
    let manager = GitWorktreeManager(repositoryPath: root.path)
    let fresh = try await manager.create(name: "New agent")
    #expect(fresh.path.contains("/.otto-worktrees/"))
    #expect(
      (try? FileManager.default.destinationOfSymbolicLink(
        atPath: root.appending(path: ".muse-worktrees").path)) != nil)

    // The old handle still resolves, still passes path validation, and still integrates even
    // though the `.muse-worktrees` symlink is not ignored by the repository.
    let worktree = URL(fileURLWithPath: legacyHandle.path)
    try Data("legacy change\n".utf8).write(to: worktree.appending(path: "README.md"))
    try runGit(["add", "README.md"], at: worktree)
    try runGit(["commit", "-m", "legacy change"], at: worktree)
    let result = try await manager.integrate(legacyHandle)
    #expect(result.commits.count == 1)
    #expect(
      try String(contentsOf: root.appending(path: "README.md"), encoding: .utf8)
        == "legacy change\n")
  }

  @Test("Integration refuses dirty repositories without changing either checkout")
  func integrationRefusesDirtyRepository() async throws {
    let root = URL(fileURLWithPath: "/tmp/otto-git-dirty-\(UUID().uuidString.prefix(10))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init"], at: root)
    try runGit(["config", "user.email", "otto@example.invalid"], at: root)
    try runGit(["config", "user.name", "Otto Tests"], at: root)
    try Data("baseline\n".utf8).write(to: root.appending(path: "README.md"))
    try runGit(["add", "README.md"], at: root)
    try runGit(["commit", "-m", "baseline"], at: root)

    let manager = GitWorktreeManager(
      repositoryPath: root.path,
      worktreeRootPath: root.appending(path: "worktrees").path)
    let handle = try await manager.create(name: "Dirty target")
    let worktree = URL(fileURLWithPath: handle.path)
    try Data("worker\n".utf8).write(to: worktree.appending(path: "README.md"))
    try runGit(["add", "README.md"], at: worktree)
    try runGit(["commit", "-m", "worker change"], at: worktree)
    try Data("local uncommitted\n".utf8).write(to: root.appending(path: "README.md"))

    await #expect(throws: WorktreeError.self) { try await manager.integrate(handle) }
    #expect(
      try String(contentsOf: root.appending(path: "README.md"), encoding: .utf8)
        == "local uncommitted\n")
  }

  @Test(
    "Prunes .build directories in worktrees without touching sources and cleans them on removal")
  func prunesWorktreeBuildDirectory() async throws {
    let root = URL(fileURLWithPath: "/tmp/otto-git-build-\(UUID().uuidString.prefix(10))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init"], at: root)
    try runGit(["config", "user.email", "otto@example.invalid"], at: root)
    try runGit(["config", "user.name", "Otto Tests"], at: root)
    try Data(".build/\n".utf8).write(to: root.appending(path: ".gitignore"))
    try Data("baseline\n".utf8).write(to: root.appending(path: "README.md"))
    try runGit(["add", ".gitignore", "README.md"], at: root)
    try runGit(["commit", "-m", "baseline"], at: root)

    let manager = GitWorktreeManager(
      repositoryPath: root.path,
      worktreeRootPath: root.appending(path: "worktrees").path
    )
    let handle = try await manager.create(name: "Build cache")
    let worktree = URL(fileURLWithPath: handle.path)
    let buildDir = worktree.appending(path: ".build", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
    let artifact = buildDir.appending(path: "output.o")
    try Data(repeating: 0x55, count: 2_048).write(to: artifact)

    let lock = buildDir.appending(path: ".lock")
    try Data().write(to: lock)
    #expect(try await manager.pruneBuildDirectory(in: handle) == 0)
    do {
      try await manager.cleanup(handle)
      Issue.record("Cleanup must retain a worktree with an unknown build lock owner")
    } catch WorktreeError.activeBuild {
      #expect(FileManager.default.fileExists(atPath: handle.path))
    }
    try FileManager.default.removeItem(at: lock)

    let snapshot = buildDir.appending(path: "swift-source.nosync")
    try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: false)
    let externalLock = root.appending(path: "custom-state/person-selected-task/active.lock")
    try FileManager.default.createDirectory(at: externalLock, withIntermediateDirectories: true)
    try Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8).write(
      to: externalLock.appending(path: "pid"))
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -24 * 3600)], ofItemAtPath: snapshot.path)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -24 * 3600)], ofItemAtPath: buildDir.path)
    #expect(try await manager.pruneBuildDirectory(in: handle) == 0)
    do {
      try await manager.cleanup(handle)
      Issue.record(
        "Cleanup must retain a source snapshot even when the build uses a custom external task lock"
      )
    } catch WorktreeError.activeBuild {
      #expect(FileManager.default.fileExists(atPath: snapshot.path))
    }
    try FileManager.default.removeItem(at: snapshot)

    let reclaimed = try await manager.pruneBuildDirectory(in: handle)
    #expect(reclaimed == 2_048)
    #expect(!FileManager.default.fileExists(atPath: buildDir.path))
    #expect(FileManager.default.fileExists(atPath: worktree.appending(path: "README.md").path))

    // Recreate a read-only .build artifact and verify cleanup removes it cleanly.
    try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
    try Data(repeating: 0x66, count: 1_024).write(to: artifact)
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: artifact.path)

    try await manager.cleanup(handle)
    #expect(!FileManager.default.fileExists(atPath: handle.path))
  }

  private func runGit(_ arguments: [String], at directory: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", directory.path] + arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
  }
}
