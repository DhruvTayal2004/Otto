import Foundation
import OttoTools

/// The permission mode Otto launched the harness with. Mirrors `AgentPermissionMode`'s raw values.
public enum HarnessPermissionMode: String, Sendable, CaseIterable {
  case readOnly
  case workspaceWrite
  case unrestricted
}

public enum HarnessLocalToolError: Error, LocalizedError, Equatable {
  case invalidArguments(String)
  case permissionDenied(String)
  case failed(String)

  public var errorDescription: String? {
    switch self {
    case .invalidArguments(let detail), .permissionDenied(let detail), .failed(let detail):
      detail
    }
  }
}

/// Fast, silent, in-process tools for routine file, search and short command work, so the model
/// never needs an Otto terminal tab (terminal.run + terminal.wait) to read a file or run `ls`.
/// Otto's permission mode is enforced here, before anything touches the disk.
public struct HarnessLocalTools: HarnessToolExecutor {
  public static let readFile = "read_file"
  public static let editFile = "edit_file"
  public static let writeFile = "write_file"
  public static let glob = "glob"
  public static let grep = "grep"
  public static let execCommand = "exec_command"

  public static let names: Set<String> = [readFile, editFile, writeFile, glob, grep, execCommand]
  /// Tools that never change anything and can run concurrently with each other.
  public static let readOnlyNames: Set<String> = [readFile, glob, grep]

  static let skippedDirectories: Set<String> = [
    ".git", ".build", "node_modules", ".swiftpm", "DerivedData", ".next", "__pycache__",
  ]
  static let maximumOutputCharacters = 60_000

  public let workingDirectory: URL
  public let permissionMode: HarnessPermissionMode

  public init(workingDirectory: URL, permissionMode: HarnessPermissionMode) {
    self.workingDirectory = workingDirectory.standardizedFileURL
    self.permissionMode = permissionMode
  }

  public func handles(_ name: String) -> Bool { Self.names.contains(name) }

  public func isParallelSafe(_ call: HarnessToolCall) -> Bool {
    Self.readOnlyNames.contains(call.name)
  }

  // MARK: Definitions

  public static var definitions: [HarnessTool] {
    func schema(_ properties: [String: JSONValue], required: [String]) -> JSONValue {
      .object([
        "type": .string("object"),
        "properties": .object(properties),
        "required": .array(required.map(JSONValue.string)),
        "additionalProperties": .bool(false),
      ])
    }
    func field(_ type: String, _ description: String) -> JSONValue {
      .object(["type": .string(type), "description": .string(description)])
    }
    return [
      HarnessTool(
        name: readFile,
        description:
          "Read a text file. Returns numbered lines. Use offset/limit for large files. Relative paths are resolved against the working directory.",
        inputSchema: schema(
          [
            "path": field("string", "File path, absolute or relative to the working directory."),
            "offset": field("integer", "1-based line to start from."),
            "limit": field("integer", "Maximum lines to return (default 2000)."),
          ], required: ["path"])),
      HarnessTool(
        name: editFile,
        description:
          "Replace an exact string in a file. old_string must match exactly once unless replace_all is true. Read the file first.",
        inputSchema: schema(
          [
            "path": field("string", "File to edit."),
            "old_string": field("string", "Exact text to replace."),
            "new_string": field("string", "Replacement text."),
            "replace_all": field("boolean", "Replace every occurrence."),
          ], required: ["path", "old_string", "new_string"])),
      HarnessTool(
        name: writeFile,
        description:
          "Create or overwrite a file with the given content. Parent directories are created.",
        inputSchema: schema(
          [
            "path": field("string", "File to write."),
            "content": field("string", "Complete file content."),
          ], required: ["path", "content"])),
      HarnessTool(
        name: glob,
        description:
          "List files matching a glob pattern such as **/*.swift or src/*.ts. A pattern without / matches file names at any depth. Skips .git, .build and node_modules.",
        inputSchema: schema(
          [
            "pattern": field("string", "Glob pattern."),
            "path": field("string", "Directory to search (default: working directory)."),
          ], required: ["pattern"])),
      HarnessTool(
        name: grep,
        description:
          "Search file contents with a regular expression (ripgrep syntax). Returns path:line:text.",
        inputSchema: schema(
          [
            "pattern": field("string", "Regular expression."),
            "path": field("string", "File or directory to search (default: working directory)."),
            "glob": field("string", "Only search files matching this glob, e.g. *.swift."),
            "case_insensitive": field("boolean", "Ignore case."),
            "max_results": field("integer", "Maximum matching lines (default 200)."),
          ], required: ["pattern"])),
      HarnessTool(
        name: execCommand,
        description:
          "Run a short shell command headlessly and return its exit code and output. For builds, tests, git, ls and similar. Not for servers or anything interactive.",
        inputSchema: schema(
          [
            "command": field("string", "Command line, run with /bin/zsh -c."),
            "working_directory": field(
              "string", "Directory to run in (default: working directory)."),
            "timeout_seconds": field("integer", "Timeout in seconds (default 30, max 120)."),
          ], required: ["command"])),
    ]
  }

  // MARK: Execution

  public func execute(_ call: HarnessToolCall) async throws -> String {
    let arguments = Arguments(call.arguments)
    switch call.name {
    case Self.readFile:
      return try readFile(arguments)
    case Self.editFile:
      try requireWrite(call.name)
      return try editFile(arguments)
    case Self.writeFile:
      try requireWrite(call.name)
      return try writeFile(arguments)
    case Self.glob:
      return try globFiles(arguments)
    case Self.grep:
      return try await grepFiles(arguments)
    case Self.execCommand:
      guard permissionMode != .readOnly else {
        throw HarnessLocalToolError.permissionDenied(
          "exec_command is blocked: this agent runs in read-only mode. Use read_file, glob and grep, or ask the person to change the permission mode."
        )
      }
      return try await execCommand(arguments)
    default:
      throw HarnessLocalToolError.invalidArguments("Unknown local tool: \(call.name)")
    }
  }

  private func requireWrite(_ name: String) throws {
    guard permissionMode != .readOnly else {
      throw HarnessLocalToolError.permissionDenied(
        "\(name) is blocked: this agent runs in read-only mode and cannot change files.")
    }
  }

  // MARK: Paths

  func resolve(_ path: String) -> URL {
    let expanded = (path as NSString).expandingTildeInPath
    let url =
      expanded.hasPrefix("/")
      ? URL(fileURLWithPath: expanded) : workingDirectory.appending(path: expanded)
    return url.standardizedFileURL
  }

  /// The real location a path refers to: `..` folded and every symlink in its existing ancestors
  /// resolved, so a link inside the workspace cannot point a write outside it.
  static func canonical(_ url: URL, depth: Int = 0) -> URL {
    var existing = url.standardizedFileURL
    var remainder: [String] = []
    while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
      // A dangling link is not a new name: it points somewhere (perhaps outside the
      // workspace), so judge it by its destination.
      if depth < 16,
        let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: existing.path)
      {
        let target =
          destination.hasPrefix("/")
          ? URL(fileURLWithPath: destination)
          : existing.deletingLastPathComponent().appending(path: destination)
        var resolved = canonical(target, depth: depth + 1).path
        for component in remainder {
          resolved += (resolved.hasSuffix("/") ? "" : "/") + component
        }
        return URL(fileURLWithPath: resolved)
      }
      remainder.insert(existing.lastPathComponent, at: 0)
      existing = existing.deletingLastPathComponent()
    }
    // No further standardising: Foundation drops a leading /private only for paths that exist,
    // which would make the same directory compare unequal to itself.
    var resolved = realPath(existing.path)
    for component in remainder {
      resolved += (resolved.hasSuffix("/") ? "" : "/") + component
    }
    return URL(fileURLWithPath: resolved)
  }

  private static func realPath(_ path: String) -> String {
    guard let pointer = realpath(path, nil) else { return path }
    defer { free(pointer) }
    return String(cString: pointer)
  }

  /// Where a write may go. In workspace-write mode the target must lie inside the working
  /// directory once symlinks and `..` are resolved.
  func writableURL(_ path: String) throws -> URL {
    let target = Self.canonical(resolve(path))
    guard permissionMode == .workspaceWrite else { return target }
    let root = Self.canonical(workingDirectory).path
    let rootPrefix = root.hasSuffix("/") ? root : root + "/"
    guard target.path == root || target.path.hasPrefix(rootPrefix) else {
      throw HarnessLocalToolError.permissionDenied(
        "Writing to \(path) is blocked: workspace-write mode only allows changes inside \(root).")
    }
    return target
  }

  // MARK: Files

  private func readFile(_ arguments: Arguments) throws -> String {
    let path = try arguments.requiredString("path")
    let url = resolve(path)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
      throw HarnessLocalToolError.failed("File not found: \(url.path)")
    }
    guard !isDirectory.boolValue else {
      throw HarnessLocalToolError.failed("\(url.path) is a directory. Use glob to list it.")
    }
    let data = try Data(contentsOf: url)
    if data.prefix(8_192).contains(0) {
      return "\(url.path) is a binary file (\(data.count) bytes)."
    }
    let text = String(decoding: data, as: UTF8.self)
    var lines = text.components(separatedBy: "\n")
    if text.hasSuffix("\n") { lines.removeLast() }
    if lines.isEmpty { return "\(url.path) is empty." }
    let offset = max(1, arguments.int("offset") ?? 1)
    let limit = max(1, min(arguments.int("limit") ?? 2_000, 10_000))
    guard offset <= lines.count else {
      return "\(url.path) has \(lines.count) lines; offset \(offset) is past the end."
    }
    let end = min(lines.count, offset - 1 + limit)
    var output = ""
    for index in (offset - 1)..<end {
      var line = lines[index]
      if line.count > 2_000 { line = String(line.prefix(2_000)) + "… [line truncated]" }
      output += String(format: "%6d\t", index + 1) + line + "\n"
      if output.count > Self.maximumOutputCharacters {
        output += "[Output truncated at line \(index + 1). Use offset to read further.]\n"
        return output
      }
    }
    if end < lines.count {
      output += "[\(lines.count - end) more lines. Use offset \(end + 1) to continue.]\n"
    }
    return output
  }

  private func editFile(_ arguments: Arguments) throws -> String {
    let path = try arguments.requiredString("path")
    let old = try arguments.requiredString("old_string")
    let new = try arguments.requiredString("new_string", allowEmpty: true)
    let replaceAll = arguments.bool("replace_all") ?? false
    guard !old.isEmpty else {
      throw HarnessLocalToolError.invalidArguments("old_string must not be empty.")
    }
    guard old != new else {
      throw HarnessLocalToolError.invalidArguments("old_string and new_string are identical.")
    }
    let url = try writableURL(path)
    guard let original = try? String(contentsOf: url, encoding: .utf8) else {
      throw HarnessLocalToolError.failed("Cannot read \(url.path) as UTF-8 text.")
    }
    let occurrences = original.components(separatedBy: old).count - 1
    guard occurrences > 0 else {
      throw HarnessLocalToolError.failed(
        "old_string was not found in \(url.path). Read the file and copy the text exactly.")
    }
    guard occurrences == 1 || replaceAll else {
      throw HarnessLocalToolError.failed(
        "old_string appears \(occurrences) times in \(url.path). Include more surrounding text or set replace_all."
      )
    }
    let updated: String
    if replaceAll {
      updated = original.replacingOccurrences(of: old, with: new)
    } else {
      let range = original.range(of: old)!
      updated = original.replacingCharacters(in: range, with: new)
    }
    try Data(updated.utf8).write(to: url, options: .atomic)
    return
      "Edited \(url.path) (\(replaceAll ? occurrences : 1) replacement\(replaceAll && occurrences != 1 ? "s" : ""))."
  }

  private func writeFile(_ arguments: Arguments) throws -> String {
    let path = try arguments.requiredString("path")
    let content = try arguments.requiredString("content", allowEmpty: true)
    let url = try writableURL(path)
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    {
      throw HarnessLocalToolError.failed("\(url.path) is a directory.")
    }
    let existed = FileManager.default.fileExists(atPath: url.path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = Data(content.utf8)
    try data.write(to: url, options: .atomic)
    return "\(existed ? "Overwrote" : "Created") \(url.path) (\(data.count) bytes)."
  }

  // MARK: Search

  private func globFiles(_ arguments: Arguments) throws -> String {
    let pattern = try arguments.requiredString("pattern")
    let base = arguments.string("path").map(resolve) ?? workingDirectory
    let regex = try Self.globRegex(pattern)
    let matchNameOnly = !pattern.contains("/")
    let limit = 500
    var matches: [String] = []
    var truncated = false
    Self.walk(base) { relative in
      let subject = matchNameOnly ? (relative as NSString).lastPathComponent : relative
      if Self.matches(regex, subject) {
        guard matches.count < limit else {
          truncated = true
          return false
        }
        matches.append(relative)
      }
      return true
    }
    guard !matches.isEmpty else { return "No files match \(pattern) under \(base.path)." }
    matches.sort()
    var output = "Base: \(base.path)\n" + matches.joined(separator: "\n")
    if truncated { output += "\n[More than \(limit) matches; narrow the pattern.]" }
    return output
  }

  private func grepFiles(_ arguments: Arguments) async throws -> String {
    let pattern = try arguments.requiredString("pattern")
    let base = arguments.string("path").map(resolve) ?? workingDirectory
    let fileGlob = arguments.string("glob")
    let caseInsensitive = arguments.bool("case_insensitive") ?? false
    let limit = max(1, min(arguments.int("max_results") ?? 200, 2_000))
    if await Self.ripgrepAvailable() {
      var rgArguments = [
        "rg", "--line-number", "--no-heading", "--color", "never", "--max-columns", "400",
        "--max-columns-preview",
      ]
      if caseInsensitive { rgArguments.append("--ignore-case") }
      if let fileGlob { rgArguments += ["--glob", fileGlob] }
      for directory in Self.skippedDirectories { rgArguments += ["--glob", "!\(directory)"] }
      rgArguments += ["--regexp", pattern, "--", base.path]
      let result = try await HarnessProcess.run(
        executable: "/usr/bin/env", arguments: rgArguments, workingDirectory: workingDirectory,
        timeout: .seconds(60), outputLimit: 400_000)
      // ripgrep exits 1 for "no matches" and 2 for errors.
      if result.exitCode == 1 { return "No matches for \(pattern) under \(base.path)." }
      if result.exitCode != 0 && result.output.isEmpty {
        throw HarnessLocalToolError.failed("grep failed (exit \(result.exitCode)).")
      }
      let lines = result.output.split(separator: "\n", omittingEmptySubsequences: true)
      var output = lines.prefix(limit).joined(separator: "\n")
      if lines.count > limit { output += "\n[More than \(limit) matches; narrow the search.]" }
      return output.isEmpty ? "No matches for \(pattern) under \(base.path)." : output
    }
    return try fallbackGrep(
      pattern: pattern, base: base, fileGlob: fileGlob, caseInsensitive: caseInsensitive,
      limit: limit)
  }

  func fallbackGrep(
    pattern: String, base: URL, fileGlob: String?, caseInsensitive: Bool, limit: Int
  ) throws -> String {
    let expression: NSRegularExpression
    do {
      expression = try NSRegularExpression(
        pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    } catch {
      throw HarnessLocalToolError.invalidArguments("Invalid regular expression: \(pattern)")
    }
    let globRegex = try fileGlob.map(Self.globRegex)
    var results: [String] = []
    var truncated = false
    func search(_ url: URL, display: String) {
      guard let data = try? Data(contentsOf: url), data.count < 4_000_000,
        !data.prefix(8_192).contains(0)
      else { return }
      let text = String(decoding: data, as: UTF8.self)
      for (index, line) in text.components(separatedBy: "\n").enumerated() {
        let range = NSRange(line.startIndex..., in: line)
        guard expression.firstMatch(in: line, range: range) != nil else { continue }
        guard results.count < limit else {
          truncated = true
          return
        }
        results.append("\(display):\(index + 1):\(line.prefix(400))")
      }
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: base.path, isDirectory: &isDirectory) else {
      throw HarnessLocalToolError.failed("Path not found: \(base.path)")
    }
    if isDirectory.boolValue {
      Self.walk(base) { relative in
        if let globRegex,
          !Self.matches(globRegex, (relative as NSString).lastPathComponent),
          !Self.matches(globRegex, relative)
        {
          return true
        }
        search(base.appending(path: relative), display: base.appending(path: relative).path)
        return !truncated
      }
    } else {
      search(base, display: base.path)
    }
    guard !results.isEmpty else { return "No matches for \(pattern) under \(base.path)." }
    return results.joined(separator: "\n")
      + (truncated ? "\n[More than \(limit) matches; narrow the search.]" : "")
  }

  /// Visits regular files below `base` as relative paths, skipping build and VCS directories.
  /// `visit` returns false to stop.
  static func walk(_ base: URL, maximumEntries: Int = 200_000, _ visit: (String) -> Bool) {
    guard
      let enumerator = FileManager.default.enumerator(
        at: base, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
        options: [])
    else { return }
    let basePath = base.standardizedFileURL.path
    var seen = 0
    for case let url as URL in enumerator {
      seen += 1
      if seen > maximumEntries { return }
      let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
      if values?.isDirectory == true {
        if skippedDirectories.contains(url.lastPathComponent) { enumerator.skipDescendants() }
        continue
      }
      guard values?.isRegularFile == true else { continue }
      var relative = url.standardizedFileURL.path
      if relative.hasPrefix(basePath + "/") {
        relative = String(relative.dropFirst(basePath.count + 1))
      }
      if !visit(relative) { return }
    }
  }

  static func globRegex(_ pattern: String) throws -> NSRegularExpression {
    var regex = "^"
    var index = pattern.startIndex
    var inBraces = false
    while index < pattern.endIndex {
      let character = pattern[index]
      let next = pattern.index(after: index)
      switch character {
      case "*":
        if next < pattern.endIndex, pattern[next] == "*" {
          let afterStars = pattern.index(after: next)
          if afterStars < pattern.endIndex, pattern[afterStars] == "/" {
            regex += "(?:.*/)?"
            index = pattern.index(after: afterStars)
          } else {
            regex += ".*"
            index = afterStars
          }
          continue
        }
        regex += "[^/]*"
      case "?": regex += "[^/]"
      case "{":
        inBraces = true
        regex += "(?:"
      case "}" where inBraces:
        inBraces = false
        regex += ")"
      case "," where inBraces: regex += "|"
      default: regex += NSRegularExpression.escapedPattern(for: String(character))
      }
      index = next
    }
    regex += "$"
    do {
      return try NSRegularExpression(pattern: regex)
    } catch {
      throw HarnessLocalToolError.invalidArguments("Invalid glob pattern: \(pattern)")
    }
  }

  static func matches(_ regex: NSRegularExpression, _ value: String) -> Bool {
    regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
  }

  private static let ripgrepProbe = RipgrepProbe()

  static func ripgrepAvailable() async -> Bool { await ripgrepProbe.available() }

  // MARK: Commands

  private func execCommand(_ arguments: Arguments) async throws -> String {
    let command = try arguments.requiredString("command")
    let directory = arguments.string("working_directory").map(resolve) ?? workingDirectory
    let timeout = max(1, min(arguments.int("timeout_seconds") ?? 30, 120))
    let result = try await HarnessProcess.run(
      executable: "/bin/zsh", arguments: ["-c", command], workingDirectory: directory,
      timeout: .seconds(timeout), outputLimit: Self.maximumOutputCharacters)
    var output = result.timedOut ? "Timed out after \(timeout)s and was stopped.\n" : ""
    output += "Exit code: \(result.exitCode)\n"
    output += result.output.isEmpty ? "(no output)" : result.output
    return output
  }

  // MARK: Arguments

  struct Arguments {
    let object: [String: JSONValue]

    init(_ value: JSONValue) {
      if case .object(let object) = value { self.object = object } else { self.object = [:] }
    }

    func string(_ key: String) -> String? {
      guard case .string(let value) = object[key], !value.isEmpty else { return nil }
      return value
    }

    func requiredString(_ key: String, allowEmpty: Bool = false) throws -> String {
      if case .string(let value) = object[key], allowEmpty || !value.isEmpty { return value }
      throw HarnessLocalToolError.invalidArguments("Missing required argument: \(key)")
    }

    func int(_ key: String) -> Int? {
      switch object[key] {
      case .number(let value): Int(value)
      case .string(let value): Int(value)
      default: nil
      }
    }

    func bool(_ key: String) -> Bool? {
      switch object[key] {
      case .bool(let value): value
      case .string(let value): value == "true"
      default: nil
      }
    }
  }
}

private actor RipgrepProbe {
  private var cached: Bool?

  func available() async -> Bool {
    if let cached { return cached }
    let result = try? await HarnessProcess.run(
      executable: "/usr/bin/env", arguments: ["rg", "--version"],
      workingDirectory: URL(fileURLWithPath: "/"), timeout: .seconds(5), outputLimit: 1_000)
    let available = result?.exitCode == 0
    cached = available
    return available
  }
}

/// Runs a process headlessly with combined, bounded output and a timeout. Never attaches a
/// terminal, and stdin is closed so nothing can wait for input.
enum HarnessProcess {
  struct Result: Sendable {
    var exitCode: Int32
    var output: String
    var timedOut: Bool
  }

  /// Environment variables never handed to commands the model runs.
  static let withheldEnvironment: Set<String> = [
    "OTTO_MODEL_API_KEY", "MUSE_MODEL_API_KEY", "OTTO_CONTROL_TOKEN", "MUSE_CONTROL_TOKEN",
  ]

  static func run(
    executable: String,
    arguments: [String],
    workingDirectory: URL,
    timeout: Duration,
    outputLimit: Int
  ) async throws -> Result {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: workingDirectory.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw HarnessLocalToolError.failed("Working directory not found: \(workingDirectory.path)")
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = workingDirectory
    process.environment = ProcessInfo.processInfo.environment.filter {
      !withheldEnvironment.contains($0.key)
    }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    process.standardInput = FileHandle.nullDevice
    let buffer = OutputBuffer(limit: outputLimit)
    pipe.fileHandleForReading.readabilityHandler = { handle in
      let data = handle.availableData
      if data.isEmpty {
        handle.readabilityHandler = nil
      } else {
        buffer.append(data)
      }
    }
    let exit = ExitSignal()
    process.terminationHandler = { finished in exit.finish(finished.terminationStatus) }
    try process.run()
    let pid = process.processIdentifier
    let watchdog = Task {
      try await Task.sleep(for: timeout)
      exit.markTimedOut()
      terminateTree(pid)
    }
    let status = await withTaskCancellationHandler {
      await exit.wait()
    } onCancel: {
      terminateTree(pid)
    }
    watchdog.cancel()
    // Let the reader deliver what is already in the pipe, without waiting on descendants (a
    // command that backgrounded a server) that keep it open.
    try? await Task.sleep(for: .milliseconds(60))
    pipe.fileHandleForReading.readabilityHandler = nil
    try? pipe.fileHandleForReading.close()
    return Result(exitCode: status, output: buffer.text, timedOut: exit.timedOut)
  }

  private static func terminateTree(_ pid: Int32) {
    guard pid > 0 else { return }
    let children = Process()
    children.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    children.arguments = ["-TERM", "-P", String(pid)]
    try? children.run()
    children.waitUntilExit()
    kill(pid, SIGTERM)
  }

  private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var head = Data()
    private var tail = Data()
    private var dropped = 0
    private let limit: Int

    init(limit: Int) { self.limit = max(1_000, limit) }

    func append(_ data: Data) {
      lock.withLock {
        if head.count < limit / 2 {
          let room = limit / 2 - head.count
          head.append(data.prefix(room))
          let rest = data.dropFirst(room)
          if !rest.isEmpty { appendTail(rest) }
        } else {
          appendTail(data)
        }
      }
    }

    private func appendTail(_ data: Data) {
      tail.append(data)
      let excess = tail.count - limit / 2
      if excess > 0 {
        tail.removeFirst(excess)
        dropped += excess
      }
    }

    var text: String {
      lock.withLock {
        let start = String(decoding: head, as: UTF8.self)
        let end = String(decoding: tail, as: UTF8.self)
        return dropped > 0
          ? "\(start)\n[… \(dropped) bytes of output omitted …]\n\(end)" : start + end
      }
    }
  }

  private final class ExitSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32?
    private var waiter: CheckedContinuation<Int32, Never>?
    private var didTimeOut = false

    func finish(_ value: Int32) {
      let resume: CheckedContinuation<Int32, Never>? = lock.withLock {
        guard status == nil else { return nil }
        status = value
        defer { waiter = nil }
        return waiter
      }
      resume?.resume(returning: value)
    }

    func wait() async -> Int32 {
      await withCheckedContinuation { continuation in
        let ready: Int32? = lock.withLock {
          if let status { return status }
          waiter = continuation
          return nil
        }
        if let ready { continuation.resume(returning: ready) }
      }
    }

    func markTimedOut() { lock.withLock { didTimeOut = true } }
    var timedOut: Bool { lock.withLock { didTimeOut } }
  }
}
