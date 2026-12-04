import Foundation
import OttoTools
import Testing

@testable import OttoHarness

@Suite("Otto Harness built-in local tools and permission enforcement")
struct HarnessLocalToolsTests {
  private static func call(_ name: String, _ arguments: [String: JSONValue]) -> HarnessToolCall {
    HarnessToolCall(id: UUID().uuidString, name: name, arguments: .object(arguments))
  }

  private static func tools(_ directory: TestDirectory, _ mode: HarnessPermissionMode)
    -> HarnessLocalTools
  {
    HarnessLocalTools(workingDirectory: directory.url, permissionMode: mode)
  }

  @Test("read_file returns numbered lines and honours offset and limit")
  func readFile() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    try "one\ntwo\nthree\nfour\n".write(
      to: directory.url.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
    let tools = Self.tools(directory, .readOnly)
    let all = try await tools.execute(Self.call("read_file", ["path": .string("notes.txt")]))
    #expect(all.contains("     1\tone") && all.contains("     4\tfour"))
    let slice = try await tools.execute(
      Self.call(
        "read_file", ["path": .string("notes.txt"), "offset": .number(2), "limit": .number(2)]))
    #expect(slice.contains("     2\ttwo") && slice.contains("     3\tthree"))
    #expect(!slice.contains("one") && !slice.contains("\tfour"))
    #expect(slice.contains("Use offset 4 to continue"))
    await #expect(throws: HarnessLocalToolError.self) {
      try await tools.execute(Self.call("read_file", ["path": .string("missing.txt")]))
    }
  }

  @Test("edit_file replaces exactly one match, or all with replace_all")
  func editFile() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let file = directory.url.appending(path: "code.swift")
    try "let a = 1\nlet b = 1\n".write(to: file, atomically: true, encoding: .utf8)
    let tools = Self.tools(directory, .workspaceWrite)

    await #expect(throws: HarnessLocalToolError.self) {
      try await tools.execute(
        Self.call(
          "edit_file",
          [
            "path": .string("code.swift"), "old_string": .string("= 1"),
            "new_string": .string("= 2"),
          ]))
    }
    _ = try await tools.execute(
      Self.call(
        "edit_file",
        [
          "path": .string("code.swift"), "old_string": .string("let a = 1"),
          "new_string": .string("let a = 3"),
        ]))
    #expect(try String(contentsOf: file, encoding: .utf8) == "let a = 3\nlet b = 1\n")
    _ = try await tools.execute(
      Self.call(
        "edit_file",
        [
          "path": .string("code.swift"), "old_string": .string("let"),
          "new_string": .string("var"), "replace_all": .bool(true),
        ]))
    #expect(try String(contentsOf: file, encoding: .utf8) == "var a = 3\nvar b = 1\n")
    await #expect(throws: HarnessLocalToolError.self) {
      try await tools.execute(
        Self.call(
          "edit_file",
          [
            "path": .string("code.swift"), "old_string": .string("absent"),
            "new_string": .string("x"),
          ]))
    }
  }

  @Test("write_file creates parent directories")
  func writeFile() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let result = try await Self.tools(directory, .workspaceWrite).execute(
      Self.call("write_file", ["path": .string("a/b/c.txt"), "content": .string("hello")]))
    #expect(result.hasPrefix("Created"))
    #expect(
      try String(contentsOf: directory.url.appending(path: "a/b/c.txt"), encoding: .utf8)
        == "hello")
  }

  @Test("glob matches paths and names and skips build and VCS directories")
  func globFiles() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    for path in [
      "Sources/A.swift", "Sources/Sub/B.swift", ".build/C.swift", "node_modules/D.swift", "E.md",
    ] {
      let url = directory.url.appending(path: path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try "x".write(to: url, atomically: true, encoding: .utf8)
    }
    let tools = Self.tools(directory, .readOnly)
    let deep = try await tools.execute(Self.call("glob", ["pattern": .string("**/*.swift")]))
    #expect(deep.contains("Sources/A.swift") && deep.contains("Sources/Sub/B.swift"))
    #expect(!deep.contains("C.swift") && !deep.contains("D.swift"))
    let byName = try await tools.execute(Self.call("glob", ["pattern": .string("*.{md,txt}")]))
    #expect(byName.contains("E.md") && !byName.contains("swift"))
    let shallow = try await tools.execute(
      Self.call("glob", ["pattern": .string("Sources/*.swift")]))
    #expect(shallow.contains("Sources/A.swift") && !shallow.contains("B.swift"))
  }

  @Test("grep finds matching lines with ripgrep or the built-in fallback")
  func grepFiles() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    try "alpha\nNeedle here\nomega\n".write(
      to: directory.url.appending(path: "a.txt"), atomically: true, encoding: .utf8)
    try "nothing\n".write(
      to: directory.url.appending(path: "b.swift"), atomically: true, encoding: .utf8)
    let tools = Self.tools(directory, .readOnly)
    let result = try await tools.execute(
      Self.call("grep", ["pattern": .string("needle"), "case_insensitive": .bool(true)]))
    #expect(result.contains("a.txt:2:Needle here"))
    let none = try await tools.execute(
      Self.call("grep", ["pattern": .string("needle"), "glob": .string("*.swift")]))
    #expect(none.hasPrefix("No matches"))

    let fallback = try tools.fallbackGrep(
      pattern: "Needle", base: directory.url, fileGlob: "*.txt", caseInsensitive: false, limit: 10)
    #expect(fallback.contains("a.txt:2:Needle here"))
    #expect(
      try tools.fallbackGrep(
        pattern: "Needle", base: directory.url, fileGlob: "*.swift", caseInsensitive: false,
        limit: 10
      ).hasPrefix("No matches"))
  }

  @Test("exec_command runs headlessly, reports exit codes and times out")
  func execCommand() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let tools = Self.tools(directory, .workspaceWrite)
    let result = try await tools.execute(
      Self.call("exec_command", ["command": .string("pwd; echo oops >&2; exit 3")]))
    #expect(result.contains("Exit code: 3"))
    #expect(result.contains("oops"))
    #expect(result.contains(directory.url.lastPathComponent))

    let started = Date()
    let slow = try await tools.execute(
      Self.call("exec_command", ["command": .string("sleep 20"), "timeout_seconds": .number(1)]))
    #expect(slow.contains("Timed out after 1s"))
    #expect(Date().timeIntervalSince(started) < 10)
  }

  @Test("Commands never see Otto's model key or control token")
  func execWithholdsSecrets() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    setenv("OTTO_CONTROL_TOKEN", "secret-token-value", 1)
    defer { unsetenv("OTTO_CONTROL_TOKEN") }
    let result = try await Self.tools(directory, .unrestricted).execute(
      Self.call("exec_command", ["command": .string("echo token=${OTTO_CONTROL_TOKEN:-none}")]))
    #expect(result.contains("token=none"))
  }

  @Test("Read-only mode allows reading and searching and blocks every change")
  func readOnlyMode() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    try "keep".write(
      to: directory.url.appending(path: "f.txt"), atomically: true, encoding: .utf8)
    let tools = Self.tools(directory, .readOnly)
    _ = try await tools.execute(Self.call("read_file", ["path": .string("f.txt")]))
    _ = try await tools.execute(Self.call("glob", ["pattern": .string("*")]))
    _ = try await tools.execute(Self.call("grep", ["pattern": .string("keep")]))
    for blocked in [
      Self.call("write_file", ["path": .string("f.txt"), "content": .string("x")]),
      Self.call(
        "edit_file",
        ["path": .string("f.txt"), "old_string": .string("keep"), "new_string": .string("x")]),
      Self.call("exec_command", ["command": .string("touch g.txt")]),
    ] {
      do {
        _ = try await tools.execute(blocked)
        Issue.record("\(blocked.name) must be blocked in read-only mode")
      } catch let error as HarnessLocalToolError {
        guard case .permissionDenied(let message) = error else {
          Issue.record("Expected a permission error, got \(error)")
          continue
        }
        #expect(message.contains("read-only"))
      }
    }
    #expect(
      try String(contentsOf: directory.url.appending(path: "f.txt"), encoding: .utf8) == "keep")
    #expect(!FileManager.default.fileExists(atPath: directory.url.appending(path: "g.txt").path))
  }

  @Test("Workspace-write confines writes to the working directory, through .. and symlinks")
  func workspaceConfinement() async throws {
    let workspace = try TestDirectory()
    let outside = try TestDirectory()
    defer {
      workspace.remove()
      outside.remove()
    }
    try FileManager.default.createSymbolicLink(
      at: workspace.url.appending(path: "escape"), withDestinationURL: outside.url)
    let tools = Self.tools(workspace, .workspaceWrite)
    let attempts = [
      outside.url.appending(path: "absolute.txt").path,
      "../\(outside.url.lastPathComponent)/dotdot.txt",
      "sub/../../\(outside.url.lastPathComponent)/nested.txt",
      "escape/linked.txt",
    ]
    for path in attempts {
      await #expect(throws: HarnessLocalToolError.self, "\(path) must be blocked") {
        try await tools.execute(
          Self.call("write_file", ["path": .string(path), "content": .string("x")]))
      }
    }
    let leaked = try FileManager.default.contentsOfDirectory(atPath: outside.url.path)
    #expect(leaked.isEmpty)

    // Inside the workspace, including a `..` that stays inside, is fine.
    _ = try await tools.execute(
      Self.call("write_file", ["path": .string("a/../inside.txt"), "content": .string("ok")]))
    #expect(
      FileManager.default.fileExists(atPath: workspace.url.appending(path: "inside.txt").path))
    // exec_command is allowed in workspace-write mode.
    let exec = try await tools.execute(Self.call("exec_command", ["command": .string("echo hi")]))
    #expect(exec.contains("Exit code: 0"))
  }

  @Test("Unrestricted mode may write anywhere")
  func unrestrictedMode() async throws {
    let workspace = try TestDirectory()
    let outside = try TestDirectory()
    defer {
      workspace.remove()
      outside.remove()
    }
    let target = outside.url.appending(path: "free.txt")
    _ = try await Self.tools(workspace, .unrestricted).execute(
      Self.call("write_file", ["path": .string(target.path), "content": .string("ok")]))
    #expect(try String(contentsOf: target, encoding: .utf8) == "ok")
  }

  @Test("Local tool definitions are valid and named exactly")
  func definitions() {
    let names = HarnessLocalTools.definitions.map(\.name)
    #expect(Set(names) == HarnessLocalTools.names)
    #expect(
      HarnessToolNaming.safeNames(HarnessLocalTools.definitions).keys.sorted() == names.sorted())
    // An Otto tool with a colliding name is exposed under a suffix, never over a built-in.
    let mapped = HarnessToolNaming.safeNames(
      HarnessLocalTools.definitions
        + [HarnessTool(name: "read_file", description: "", inputSchema: .object([:]))])
    #expect(mapped["read_file"] == "read_file")
    #expect(mapped["read_file_2"] == "read_file")
  }
}

@Suite("Otto Harness image attachments")
struct HarnessImageTests {
  private static let png = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
  )!

  private static func prompt(_ paths: [String]) -> String {
    let listing = paths.map { "- \($0)" }.joined(separator: "\n")
    return """
      What is in this picture?

      [The user attached \(paths.count) image\(paths.count == 1 ? "" : "s"). View each \
      one with your image or file reading tool before answering:
      \(listing)]
      """
  }

  @Test("Attached images are detected; missing, oversized and unsupported files stay text")
  func detection() throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let image = directory.url.appending(path: "shot.png")
    try Self.png.write(to: image)
    let text = directory.url.appending(path: "notes.txt")
    try "x".write(to: text, atomically: true, encoding: .utf8)
    let huge = directory.url.appending(path: "huge.jpg")
    FileManager.default.createFile(atPath: huge.path, contents: nil)
    let handle = try FileHandle(forWritingTo: huge)
    try handle.truncate(atOffset: UInt64(HarnessImages.maximumBytes + 1))
    try handle.close()
    let missing = directory.url.appending(path: "gone.png").path

    let result = HarnessImages.extract(
      from: Self.prompt([image.path, text.path, huge.path, missing]))
    #expect(result.images.count == 1)
    #expect(result.images.first?.mimeType == "image/png")
    #expect(result.prompt.hasPrefix("What is in this picture?"))
    #expect(result.prompt.contains("included with this message"))
    #expect(result.prompt.contains(missing) && result.prompt.contains(huge.path))

    let none = HarnessImages.extract(from: Self.prompt([missing]))
    #expect(none.images.isEmpty)
    #expect(none.prompt == Self.prompt([missing]))
    #expect(HarnessImages.extract(from: "plain prompt").images.isEmpty)
  }

  private static func imageRequest(_ directory: TestDirectory) throws -> HarnessBackendRequest {
    let image = directory.url.appending(path: "shot.png")
    try png.write(to: image)
    return HarnessBackendRequest(
      systemInstructions: "sys", modelID: "m",
      input: .conversation([
        HarnessMessage(role: .user, content: "earlier"),
        HarnessMessage(role: .assistant, content: "reply"),
        HarnessMessage(
          role: .user, content: "Describe it",
          images: [HarnessImageAttachment(path: image.path, mimeType: "image/png")]),
      ]))
  }

  @Test("Chat Completions sends text and image_url data URLs")
  func chatCompletionsPayload() throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let body = try OpenAIChatCompletionsBackend(
      apiKey: "", providerID: "local", providerDisplayName: "Local",
      endpoint: URL(string: "http://127.0.0.1:1/v1/chat/completions")!
    ).requestBody(for: Self.imageRequest(directory))
    let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let messages = try #require(object["messages"] as? [[String: Any]])
    #expect(messages[1]["content"] as? String == "earlier")
    let blocks = try #require(messages.last?["content"] as? [[String: Any]])
    #expect(blocks[0]["type"] as? String == "text")
    #expect(blocks[0]["text"] as? String == "Describe it")
    #expect(blocks[1]["type"] as? String == "image_url")
    let url = (blocks[1]["image_url"] as? [String: Any])?["url"] as? String
    #expect(url == "data:image/png;base64,\(Self.png.base64EncodedString())")
  }

  @Test("Responses sends input_text and input_image")
  func responsesPayload() throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let body = try OpenAIResponsesBackend(apiKey: "").requestBody(for: Self.imageRequest(directory))
    let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let input = try #require(object["input"] as? [[String: Any]])
    #expect(input[1]["content"] as? String == "earlier")
    let blocks = try #require(input.last?["content"] as? [[String: Any]])
    #expect(blocks[0]["type"] as? String == "input_text")
    #expect(blocks[1]["type"] as? String == "input_image")
    #expect(
      blocks[1]["image_url"] as? String
        == "data:image/png;base64,\(Self.png.base64EncodedString())")
  }

  @Test("Anthropic sends a base64 image source")
  func anthropicPayload() throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let body = try AnthropicMessagesBackend(apiKey: "").requestBody(
      for: Self.imageRequest(directory))
    let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let messages = try #require(object["messages"] as? [[String: Any]])
    let blocks = try #require(messages.last?["content"] as? [[String: Any]])
    #expect(blocks[0]["type"] as? String == "text")
    #expect(blocks[1]["type"] as? String == "image")
    let source = try #require(blocks[1]["source"] as? [String: Any])
    #expect(source["type"] as? String == "base64")
    #expect(source["media_type"] as? String == "image/png")
    #expect(source["data"] as? String == Self.png.base64EncodedString())
  }

  @Test("An image deleted since it was attached is sent as a path note")
  func missingImageFallsBack() throws {
    let message = HarnessMessage(
      role: .user, content: "Look",
      images: [HarnessImageAttachment(path: "/nonexistent/x.png", mimeType: "image/png")])
    let body = try AnthropicMessagesBackend(apiKey: "").requestBody(
      for: HarnessBackendRequest(
        systemInstructions: "", modelID: "m", input: .conversation([message])))
    let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let content = (object["messages"] as? [[String: Any]])?.first?["content"] as? String
    #expect(content?.contains("[Image not resent: /nonexistent/x.png]") == true)
  }

  @Test("Sessions store the image path, never its bytes")
  func sessionsStorePathsOnly() async throws {
    let directory = try TestDirectory()
    defer { directory.remove() }
    let image = directory.url.appending(path: "shot.png")
    try Self.png.write(to: image)
    let store = HarnessSessionStore(rootURL: directory.url.appending(path: "sessions"))
    let backend = HandlerBackend { _, _ in HarnessBackendResponse(text: "A pixel") }
    let result = try await HarnessRunner(sessionStore: store).run(
      HarnessTurnRequest(
        providerID: "local", modelID: "m", systemInstructions: "", prompt: "What?",
        images: [HarnessImageAttachment(path: image.path, mimeType: "image/png")]),
      backend: backend)
    let file = directory.url.appending(path: "sessions/\(result.sessionID).json")
    let saved = try String(contentsOf: file, encoding: .utf8)
    #expect(saved.contains(image.path))
    #expect(!saved.contains(Self.png.base64EncodedString()))
    let loaded = try await store.load(sessionID: result.sessionID)
    #expect(loaded.messages.first?.images?.first?.path == image.path)
    #expect(
      HarnessCompactor.messageTokens(try #require(loaded.messages.first))
        > HarnessImages.estimatedTokensPerImage)
  }
}
