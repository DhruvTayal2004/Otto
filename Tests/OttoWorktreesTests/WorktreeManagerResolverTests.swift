import Foundation
import OttoWorktrees
import Testing

@Suite("Isolated worktrees for any Git checkout")
struct WorktreeManagerResolverTests {
  @Test("A repository other than the workspace gets its own worktree, kept out of that repository")
  func foreignRepository() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let repository = try fixture.repository("client-site")

    let handle = try await fixture.resolver.create(name: "Fix header", in: repository.path)

    #expect(handle.repositoryPath == GitRepositoryLocator.canonicalPath(repository.path))
    #expect(
      handle.path.hasPrefix(GitRepositoryLocator.canonicalPath(fixture.external.path) + "/")
        || handle.path.hasPrefix(fixture.external.path + "/"))
    #expect(handle.launchDirectory == handle.path)
    #expect(FileManager.default.fileExists(atPath: handle.path + "/README.md"))
    // Nothing untracked appears in the person's checkout, and its files are untouched.
    #expect(try git(["status", "--porcelain"], at: repository).isEmpty)
    #expect(try git(["branch", "--list", handle.branch], at: repository).contains(handle.branch))

    // The follow-up tools act on the repository the worktree came from, not the workspace.
    let manager = fixture.resolver.manager(for: handle)
    let worktree = URL(fileURLWithPath: handle.path)
    try Data("changed\n".utf8).write(to: worktree.appending(path: "README.md"))
    #expect(try await manager.status(handle).dirty)
    try git(["commit", "-am", "agent change"], at: worktree)
    let integration = try await manager.integrate(handle)
    #expect(integration.commits.count == 1)
    #expect(
      try String(contentsOf: repository.appending(path: "README.md"), encoding: .utf8)
        == "changed\n")
    #expect(try git(["log", "--oneline"], at: fixture.workspace).split(separator: "\n").count == 1)
    try await manager.cleanup(handle)
    #expect(!FileManager.default.fileExists(atPath: handle.path))
  }

  @Test("A linked worktree branches from its own commit, and a subfolder is kept")
  func linkedWorktreeAndSubfolder() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let repository = try fixture.repository("app")
    let linked = fixture.root.appending(path: "app-feature")
    try git(["worktree", "add", "-b", "feature", linked.path], at: repository)
    try FileManager.default.createDirectory(
      at: linked.appending(path: "Sources/Core"), withIntermediateDirectories: true)
    try Data("feature\n".utf8).write(to: linked.appending(path: "Sources/Core/file.txt"))
    try git(["add", "."], at: linked)
    try git(["commit", "-m", "feature work"], at: linked)

    let handle = try await fixture.resolver.create(
      name: "Reviewer", in: linked.appending(path: "Sources/Core").path)

    #expect(handle.repositoryPath == GitRepositoryLocator.canonicalPath(linked.path))
    #expect(handle.startDirectory == handle.path + "/Sources/Core")
    #expect(handle.launchDirectory == handle.path + "/Sources/Core")
    // Branched from the linked worktree's commit, not the main checkout's.
    #expect(FileManager.default.fileExists(atPath: handle.path + "/Sources/Core/file.txt"))
    #expect(!FileManager.default.fileExists(atPath: repository.path + "/Sources"))
    try await fixture.resolver.manager(for: handle).cleanup(handle)
  }

  @Test("The workspace itself keeps its existing manager and layout")
  func workspaceUnchanged() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let handle = try await fixture.resolver.create(name: "Local", in: fixture.workspace.path)
    #expect(handle.repositoryPath == nil)
    #expect(handle.startDirectory == nil)
    #expect(handle.path.contains("/primary-worktrees/"))
    try await fixture.resolver.manager(for: handle).cleanup(handle)
  }

  @Test("Folders that cannot be branched are refused in plain language")
  func refusals() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let plain = fixture.root.appending(path: "notes")
    try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
    await #expect(throws: WorktreeError.self) {
      try await fixture.resolver.create(name: "x", in: plain.path)
    }
    do {
      _ = try await fixture.resolver.create(name: "x", in: plain.path)
    } catch {
      #expect(error.localizedDescription.contains("not inside one"))
    }

    let empty = fixture.root.appending(path: "empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    try git(["init"], at: empty)
    do {
      _ = try await fixture.resolver.create(name: "x", in: empty.path)
      Issue.record("A repository without a commit must be refused")
    } catch {
      #expect(error.localizedDescription.contains("no commit yet"))
    }
    // Nothing was created for either refusal.
    #expect(!FileManager.default.fileExists(atPath: fixture.external.path))
  }

  @Test("Two repositories with the same folder name do not share a worktree folder")
  func sameNameRepositories() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let first = try fixture.repository("one/site")
    let second = try fixture.repository("two/site")
    let a = try await fixture.resolver.create(name: "a", in: first.path)
    let b = try await fixture.resolver.create(name: "b", in: second.path)
    #expect(
      URL(fileURLWithPath: a.path).deletingLastPathComponent()
        != URL(fileURLWithPath: b.path).deletingLastPathComponent())
  }
}

private struct Fixture {
  let root: URL
  let workspace: URL
  let external: URL
  let resolver: WorktreeManagerResolver

  init() throws {
    root = URL(fileURLWithPath: "/tmp/otto-wt-\(UUID().uuidString.prefix(10))")
    workspace = root.appending(path: "workspace")
    external = root.appending(path: "external")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    try Self.seed(workspace)
    resolver = WorktreeManagerResolver(
      primary: GitWorktreeManager(
        repositoryPath: workspace.path,
        worktreeRootPath: root.appending(path: "primary-worktrees").path),
      primaryRepositoryPath: workspace.path,
      externalWorktreeRootPath: external.path)
  }

  func repository(_ name: String) throws -> URL {
    let url = root.appending(path: name)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try Self.seed(url)
    return url
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  static func seed(_ url: URL) throws {
    try git(["init"], at: url)
    try git(["config", "user.email", "otto@example.invalid"], at: url)
    try git(["config", "user.name", "Otto Tests"], at: url)
    try Data("baseline\n".utf8).write(to: url.appending(path: "README.md"))
    try git(["add", "README.md"], at: url)
    try git(["commit", "-m", "baseline"], at: url)
  }
}

@discardableResult
private func git(_ arguments: [String], at directory: URL) throws -> String {
  let process = Process()
  let pipe = Pipe()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
  process.arguments = ["-C", directory.path] + arguments
  process.standardOutput = pipe
  process.standardError = FileHandle.nullDevice
  try process.run()
  process.waitUntilExit()
  let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
  return text.trimmingCharacters(in: .whitespacesAndNewlines)
}
