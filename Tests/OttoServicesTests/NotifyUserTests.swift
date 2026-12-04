import Foundation
import OttoApplicationTools
import OttoCore
import OttoMemory
import OttoModels
import OttoTools
import Testing

@testable import OttoServices

/// `notify.user` reaches the person through whatever is connected (issue #134); outgoing
/// Telegram media is validated and uploaded as multipart (issue #118); and the bootstrap's
/// ecosystem lines carry status, never secrets (issue #130).
@MainActor
@Suite(.serialized)
struct NotifyUserTests {
  // MARK: Routing

  @Test func autoRoutingFollowsUrgencyAndWhatIsConnected() {
    let everything = NotifyAvailability(telegram: true, macOS: true)
    #expect(
      NotifyRouting.plan(urgency: .urgent, channel: .auto, availability: everything).targets
        == [.telegram, .macos])
    #expect(
      NotifyRouting.plan(urgency: .normal, channel: .auto, availability: everything).targets
        == [.macos])
    #expect(
      NotifyRouting.plan(urgency: .low, channel: .auto, availability: everything).targets
        == [.home])

    let noTelegram = NotifyAvailability(
      telegram: false, telegramReason: "Telegram is not connected.", macOS: true)
    let urgent = NotifyRouting.plan(urgency: .urgent, channel: .auto, availability: noTelegram)
    #expect(urgent.targets == [.macos, .home])
    #expect(urgent.skipped == [.init(channel: .telegram, reason: "Telegram is not connected.")])

    let nothing = NotifyAvailability(telegram: false, macOS: false)
    #expect(
      NotifyRouting.plan(urgency: .normal, channel: .auto, availability: nothing).targets
        == [.home])
    let asked = NotifyRouting.plan(urgency: .low, channel: .telegram, availability: nothing)
    #expect(asked.targets == [.home], "An unavailable channel falls back to Home")
    #expect(asked.skipped.map(\.channel) == [.telegram])
    #expect(
      NotifyRouting.plan(urgency: .urgent, channel: .macos, availability: nothing).targets
        == [.home])
  }

  @Test func rateLimiterCapsEachSender() {
    var limiter = NotifyRateLimiter(limit: 2, window: 60)
    let now = Date(timeIntervalSince1970: 1_000)
    let results = [
      limiter.allow("a", now: now), limiter.allow("a", now: now), limiter.allow("a", now: now),
      limiter.allow("b", now: now), limiter.allow("a", now: now.addingTimeInterval(61)),
    ]
    #expect(results == [true, true, false, true, true])
  }

  // MARK: Tool

  @Test func notifyUserIsRegisteredAndDeliversThroughWhatIsAvailable() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "otto-notify-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
    await services.start()
    let names = await services.registry.definitions().map(\.name)
    #expect(names.contains("notify.user"))

    let context = ToolContext(
      actorID: "otto-agent-test", scopes: [.agentRead], source: .agent,
      interactionPrivileges: [])
    func call(_ input: NotifyUserInput) async throws -> NotifyUserOutput {
      try await services.registry.call(
        name: "notify.user", input: try JSONValue.encode(input), context: context
      ).decode(NotifyUserOutput.self)
    }

    // No Telegram and no Mac app: an urgent message still lands on Home, saying why.
    var output = try await call(
      NotifyUserInput(
        title: "Build broke", body: "main fails to compile", urgency: .urgent,
        mediaPath: "/tmp/does-not-matter.png"))
    #expect(output.delivered == [.home])
    #expect(output.skipped.contains { $0.channel == .telegram })
    #expect(!output.mediaDelivered)
    #expect(output.summary == "Delivered to the Home brief.")
    #expect(services.dailyBrief.items.contains { $0.title == "Build broke" && $0.needsYou })

    // With the app's handler, normal urgency becomes a Mac notification.
    var posted: [UserNotificationRequest] = []
    services.userNotificationHandler = { request in
      posted.append(request)
      return true
    }
    output = try await call(NotifyUserInput(title: "Report ready", body: "See Documents."))
    #expect(output.delivered == [.macos])
    #expect(posted.map(\.title) == ["Report ready"])
    #expect(posted.first?.urgency == .normal)

    // Mac notifications switched off: it falls back to Home rather than vanishing.
    services.userNotificationHandler = { _ in false }
    output = try await call(NotifyUserInput(title: "Later", body: "Low key.", channel: .macos))
    #expect(output.delivered == [.home])
    #expect(output.skipped.contains { $0.channel == .macos })

    // Empty or oversized input is refused before anything is sent.
    await #expect(throws: (any Error).self) {
      _ = try await call(NotifyUserInput(title: " ", body: "x"))
    }
    await #expect(throws: (any Error).self) {
      _ = try await call(
        NotifyUserInput(
          title: "x", body: String(repeating: "y", count: NotifyUserTool.maxBodyLength + 1)))
    }

    // One sender cannot flood the person.
    var limited = false
    for index in 0..<10 {
      let result = try await call(NotifyUserInput(title: "Ping \(index)", body: "again"))
      if result.delivered.isEmpty, result.summary.hasPrefix("Not sent") { limited = true }
    }
    #expect(limited)
    await services.shutdown()
  }

  @Test func ecosystemLinesNameChannelsWithoutSecrets() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "otto-eco-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
    _ = try services.botConnections.save(
      BotIntegration(
        id: "linear", name: "Linear", kind: .mcpServer, keychainRef: "bot.integration.linear.ref"))
    let lines = await services.connectedEcosystemLines()
    #expect(lines.first == "Telegram — not configured")
    #expect(lines.contains("MCP servers — Linear"))
    #expect(lines.contains("Home brief — available"))
    #expect(lines.contains("Mac notifications — unavailable in this run"))
    #expect(!lines.joined().contains("bot.integration.linear.ref"))
    #expect(lines.allSatisfy { ConnectedEcosystem.sanitized([$0]) == [$0] })
  }

  // MARK: Telegram media

  @Test func mediaValidationRoutesByTypeAndRefusesUnsafeFiles() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "otto-media-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func file(_ name: String, bytes: Int = 16) throws -> String {
      let url = root.appending(path: name)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(repeating: 7, count: bytes).write(to: url)
      return url.path
    }
    let photo = try TelegramOutgoingMedia.validate(path: try file("chart.PNG"))
    #expect(photo.kind == .photo && photo.mimeType == "image/png")
    #expect(try TelegramOutgoingMedia.validate(path: try file("demo.mov")).kind == .video)
    let pdf = try TelegramOutgoingMedia.validate(path: try file("report.pdf"))
    #expect(pdf.kind == .document && pdf.mimeType == "application/pdf")
    #expect(
      try TelegramOutgoingMedia.validate(path: try file("blob.xyz")).mimeType
        == "application/octet-stream")
    // A photo over sendPhoto's 10 MB limit goes as a document instead.
    let big = try TelegramOutgoingMedia.validate(
      path: try file("huge.jpg", bytes: TelegramOutgoingMedia.Kind.photo.maxBytes + 1))
    #expect(big.kind == .document)

    func refusal(_ path: String) -> TelegramOutgoingMedia.ValidationError? {
      do {
        _ = try TelegramOutgoingMedia.validate(path: path)
        return nil
      } catch { return error as? TelegramOutgoingMedia.ValidationError }
    }
    #expect(refusal("relative/chart.png") == .notAbsolute)
    #expect(refusal(root.appending(path: "missing.png").path) == .missing)
    #expect(refusal(root.path) == .notRegularFile)
    #expect(refusal(try file("empty.png", bytes: 0)) == .empty)
    #expect(refusal(try file(".ssh/id_ed25519")) == .sensitiveLocation)
    #expect(refusal(try file("project/.env")) == .sensitiveLocation)
    #expect(refusal(try file("server.pem")) == .sensitiveLocation)
    // A symlink is judged by what it points at.
    let link = root.appending(path: "innocent.png")
    try FileManager.default.createSymbolicLink(
      atPath: link.path, withDestinationPath: try file(".aws/credentials"))
    #expect(refusal(link.path) == .sensitiveLocation)
  }

  @Test func multipartBodyCarriesFieldsAndFileSafely() throws {
    let body = TelegramOutgoingMedia.multipartBody(
      boundary: "B", fields: [("chat_id", "123"), ("caption", "Hi")], fileField: "photo",
      fileName: "a\"b\r\n.png", mimeType: "image/png", fileData: Data([1, 2, 3]))
    let text = String(decoding: body, as: UTF8.self)
    #expect(
      text.hasPrefix("--B\r\nContent-Disposition: form-data; name=\"chat_id\"\r\n\r\n123\r\n"))
    #expect(text.contains("name=\"caption\"\r\n\r\nHi\r\n"))
    #expect(text.contains("name=\"photo\"; filename=\"a\\\"b.png\"\r\nContent-Type: image/png"))
    #expect(text.hasSuffix("\r\n--B--\r\n"))
    #expect(body.range(of: Data([1, 2, 3])) != nil)
  }

  @Test func repliesGiveUpTheirLocalImagesAndVideos() {
    let reply = """
      Here's the chart: ![Weekly chart](</Users/me/Otto Output/chart.png>)
      And the demo [Recording](/Users/me/demo.mp4), the [docs](https://example.com/a.png),
      a file [notes](/Users/me/notes.txt) and the chart again ![again](</Users/me/Otto Output/chart.png>).
      """
    let extracted = TelegramOutgoingMedia.extractLocalMedia(from: reply)
    #expect(extracted.paths == ["/Users/me/Otto Output/chart.png", "/Users/me/demo.mp4"])
    #expect(extracted.text.contains("Here's the chart: Weekly chart"))
    #expect(extracted.text.contains("the demo Recording,"))
    #expect(extracted.text.contains("[docs](https://example.com/a.png)"), "Web links stay")
    #expect(extracted.text.contains("[notes](/Users/me/notes.txt)"), "Non-media files stay")
  }
}

extension TelegramMediaDeliveryTests {
  @Test("notify and reply attachments reach Telegram as multipart uploads")
  func attachmentsUploadAsMultipart() async throws {
    let harness = try await TelegramQueueHarness.make(updates: #"{"ok":true,"result":[]}"#)
    defer { harness.tearDown() }
    let image = harness.root.appending(path: "chart.png")
    try Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]).write(to: image)
    let video = harness.root.appending(path: "demo.mp4")
    try Data(repeating: 9, count: 64).write(to: video)

    #expect(harness.connector.canNotify)
    try await harness.connector.notify("🔔 Chart ready", mediaPath: image.path)
    #expect(harness.api.sentMessages.contains("🔔 Chart ready"))
    let photo = try #require(harness.api.uploads.first)
    #expect(photo.method == "sendPhoto")
    #expect(photo.contentType.hasPrefix("multipart/form-data; boundary="))
    let body = String(decoding: photo.body, as: UTF8.self)
    #expect(body.contains("name=\"chat_id\"\r\n\r\n\(TelegramQueueHarness.chatID)\r\n"))
    #expect(body.contains("name=\"photo\"; filename=\"chart.png\""))
    #expect(!body.contains(harness.api.token), "The token stays in the URL, never the body")

    // An invalid attachment is refused before anything is sent.
    let before = harness.api.sentMessages.count
    await #expect(throws: TelegramOutgoingMedia.ValidationError.self) {
      try await harness.connector.notify("x", mediaPath: "/nope/missing.png")
    }
    #expect(harness.api.sentMessages.count == before)

    // A reply's media: the video goes, the missing file is reported in one line.
    let client = try TelegramBotTransport(token: harness.api.token)
    let sent = await harness.connector.sendAttachments(
      [video.path, "/nope/gone.png"], client: client, chat: TelegramQueueHarness.chatID)
    #expect(sent == 1)
    #expect(harness.api.uploads.last?.method == "sendVideo")
    #expect(harness.api.sentMessages.last?.hasPrefix("Couldn’t attach everything:") == true)
    await harness.shutdown()
  }
}
