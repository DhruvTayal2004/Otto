import Foundation

public enum AppCloneError: Error, LocalizedError, Equatable {
  case failed(String)
  case timedOut

  public var errorDescription: String? {
    switch self {
    case .failed(let detail):
      detail.isEmpty ? "The download failed." : "The download failed: \(detail)"
    case .timedOut: "The download took too long and was stopped."
    }
  }
}

/// Downloads a repository into its own folder without running anything from it.
///
/// git is started with the person's and the system's git config switched off, hooks pointed at
/// /dev/null, only HTTPS allowed, no submodules, symlinks written as plain files so nothing can
/// point outside the folder, and Git LFS downloads (model weights) skipped. Cloning never runs
/// repository code; the app's own setup only runs after the person approves it.
public struct AppRepositoryCloner: Sendable {
  public typealias Clone = @Sendable (_ source: URL, _ destination: URL) async throws -> Void
  private let clone: Clone

  public init(clone: @escaping Clone = AppRepositoryCloner.liveClone) {
    self.clone = clone
  }

  public func callAsFunction(_ source: URL, into destination: URL) async throws {
    try await clone(source, destination)
  }

  public static let timeout: TimeInterval = 600

  static func arguments(source: URL, destination: URL) -> [String] {
    [
      "-c", "core.hooksPath=/dev/null",
      "-c", "core.symlinks=false",
      "-c", "protocol.allow=never",
      "-c", "protocol.https.allow=always",
      "-c", "submodule.recurse=false",
      "-c", "credential.helper=",
      "clone", "--depth", "1", "--single-branch", "--no-tags", "--no-recurse-submodules",
      "--", source.absoluteString, destination.path,
    ]
  }

  static let environment: [String: String] = [
    "GIT_TERMINAL_PROMPT": "0",
    "GIT_LFS_SKIP_SMUDGE": "1",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_ASKPASS": "/usr/bin/true",
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
  ]

  public static let liveClone: Clone = { source, destination in
    guard source.scheme == "https",
      ["github.com", "huggingface.co"].contains(source.host ?? "")
    else { throw AppCloneError.failed("Only GitHub and Hugging Face are allowed.") }
    try await Task.detached(priority: .utility) {
      let process = Process()
      let output = Pipe()
      _ = fcntl(output.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
      process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
      process.arguments = arguments(source: source, destination: destination)
      process.environment = environment.merging(
        ["HOME": destination.deletingLastPathComponent().path]) { current, _ in current }
      process.currentDirectoryURL = destination.deletingLastPathComponent()
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = output
      process.standardError = output
      try process.run()
      let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
      DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
      // Drain while git runs so a chatty clone cannot fill the pipe and stall.
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      deadline.cancel()
      if process.terminationReason == .uncaughtSignal { throw AppCloneError.timedOut }
      guard process.terminationStatus == 0 else {
        let text = String(decoding: data.suffix(2_000), as: UTF8.self)
        // With prompts off, git reports a missing or private repository as a failed sign-in.
        if text.contains("could not read Username") || text.contains("Repository not found") {
          throw AppCloneError.failed("the repository wasn't found, or it's private.")
        }
        let line =
          text.split(separator: "\n").last { $0.lowercased().contains("fatal") }
          ?? text.split(separator: "\n").last ?? ""
        throw AppCloneError.failed(String(line.prefix(300)))
      }
    }.value
  }
}
