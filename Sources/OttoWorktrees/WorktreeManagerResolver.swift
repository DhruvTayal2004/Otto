import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Where a folder sits inside a Git checkout.
public struct GitRepositoryLocation: Sendable, Equatable {
  /// The checkout's top-level folder, with symlinks resolved.
  public var root: String
  /// The folder's path below `root`; empty when the folder is the top level.
  public var relativeSubpath: String
}

public enum GitRepositoryLocator {
  /// Finds the checkout that contains `directory`. Works for a plain repository, a linked
  /// worktree and a subfolder of either. Throws a plain-language error for a folder outside any
  /// checkout, a bare repository and a repository without a first commit, because none of them
  /// can be branched into a worktree.
  public static func locate(_ directory: String) throws -> GitRepositoryLocation {
    let folder = canonicalPath(directory)
    let url = URL(fileURLWithPath: folder, isDirectory: true)
    guard (try? gitOutput(["rev-parse", "--is-inside-work-tree"], at: url)) == "true",
      let top = try? gitOutput(["rev-parse", "--show-toplevel"], at: url), top.hasPrefix("/")
    else { throw WorktreeError.notARepository(directory) }
    let root = canonicalPath(top)
    guard (try? gitOutput(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], at: url)) != nil
    else { throw WorktreeError.noCommitToBranchFrom(root) }
    let relative =
      folder == root
      ? "" : folder.hasPrefix(root + "/") ? String(folder.dropFirst(root.count + 1)) : ""
    return GitRepositoryLocation(root: root, relativeSubpath: relative)
  }

  /// The real path of `path`: symlinks resolved and `/tmp`-style aliases expanded, so two
  /// spellings of one folder compare equal. Falls back to a standardised path when the folder
  /// cannot be read.
  public static func canonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else {
      return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }
    defer { free(resolved) }
    return String(cString: resolved)
  }
}

/// Picks the worktree manager for the repository a worktree belongs to. The Otto workspace keeps
/// its long-standing manager and layout. Any other checkout gets a manager bound to that
/// checkout, with its worktrees kept under Otto's own folder so nothing untracked appears in the
/// person's repository.
public struct WorktreeManagerResolver: Sendable {
  private let primary: GitWorktreeManager
  private let primaryPath: String
  private let externalRoot: URL

  /// `externalWorktreeRootPath` defaults to `.otto/worktrees` inside the workspace.
  public init(
    primary: GitWorktreeManager, primaryRepositoryPath: String,
    externalWorktreeRootPath: String? = nil
  ) {
    self.primary = primary
    primaryPath = GitRepositoryLocator.canonicalPath(primaryRepositoryPath)
    externalRoot =
      URL(
        fileURLWithPath: externalWorktreeRootPath
          ?? URL(fileURLWithPath: primaryRepositoryPath, isDirectory: true)
          .appending(path: ".otto/worktrees").path,
        isDirectory: true
      ).standardizedFileURL
  }

  public func manager(for handle: WorktreeHandle) -> GitWorktreeManager {
    guard let repository = handle.repositoryPath else { return primary }
    return externalManager(repository: repository)
  }

  /// Creates an isolated worktree of the checkout that contains `directory`, branching from that
  /// checkout's current commit. The checkout's own files are never touched: Git only adds a
  /// branch and the worktree's bookkeeping.
  public func create(name: String, in directory: String) async throws -> WorktreeHandle {
    let folder = GitRepositoryLocator.canonicalPath(directory)
    if folder == primaryPath { return try await primary.create(name: name) }
    let location = try GitRepositoryLocator.locate(folder)
    var handle: WorktreeHandle
    if location.root == primaryPath {
      handle = try await primary.create(name: name)
    } else {
      handle = try await externalManager(repository: location.root).create(name: name)
      handle.repositoryPath = location.root
    }
    // Start in the same subfolder the caller asked for, when the branch has it.
    if !location.relativeSubpath.isEmpty {
      let candidate = URL(fileURLWithPath: handle.path, isDirectory: true)
        .appending(path: location.relativeSubpath).path
      var isDirectory: ObjCBool = false
      if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory),
        isDirectory.boolValue
      {
        handle.startDirectory = candidate
      }
    }
    return handle
  }

  private func externalManager(repository: String) -> GitWorktreeManager {
    GitWorktreeManager(
      repositoryPath: repository,
      worktreeRootPath: externalRoot.appending(path: Self.folderName(for: repository)).path)
  }

  /// A readable, collision-free folder per repository: its name plus a hash of its full path.
  static func folderName(for repository: String) -> String {
    let name = URL(fileURLWithPath: repository).lastPathComponent.lowercased()
    let slug = String(
      name.map { $0.isLetter || $0.isNumber ? $0 : "-" }.split(separator: "-")
        .joined(separator: "-").prefix(40))
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in repository.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x0000_0100_0000_01b3
    }
    let suffix = String(hash, radix: 16)
    return slug.isEmpty ? "repo-\(suffix)" : "\(slug)-\(suffix)"
  }
}
