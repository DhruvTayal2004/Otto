import Foundation
import OttoApplicationTools
import OttoModels
import Testing

@testable import OttoServices

// Release audit: routine trust, notify.user and Telegram edge cases that RoutineTrustTests,
// NotifyUserTests, TelegramApprovalRelayTests and the Proactive adversarial suites leave out.
// Everything here is pure or works in a temporary folder; nothing touches the network.

@Suite("Release edge-case audit: routine trust, notify and Telegram")
struct ReleaseEdgeCaseAuditTests {
  private static func routine(
    _ instruction: String, mode: String? = nil, allowlist: [String]? = nil,
    afterApproval: String? = nil, enabled: Bool = true
  ) -> Routine {
    Routine(
      name: "Audit", instruction: instruction,
      trigger: .schedule(cron: nil, intervalSeconds: 3_600),
      target: .spawnProvider(provider: "Claude Code"), enabled: enabled, permissionMode: mode,
      toolAllowlist: allowlist, afterApproval: afterApproval)
  }

  // MARK: Preflight

  @Test("The after-approval step counts toward what a read-only routine needs")
  func afterApprovalIsPreflighted() {
    let routine = Self.routine(
      "Summarise the inbox.", mode: "readOnly",
      afterApproval: "Then send an email to the team with the summary.")
    #expect(routine.preflight.requiredCapabilities == [.messaging])
    #expect(routine.preflight.isBlocking)
    #expect(routine.health.status == .needsAttention)
  }

  @Test("An unknown or missing permission mode is treated as read-only")
  func unknownModeIsReadOnly() {
    for raw in [nil, "", "admin", "ReadOnly", "WORKSPACEWRITE"] as [String?] {
      #expect(
        RoutinePermissionPreflight.normalizedMode(raw) == RoutinePermissionPreflight.readOnly,
        "\(String(describing: raw))")
      #expect(RoutinePermissionPreflight.rank(raw ?? "") == 0)
    }
    let report = RoutinePermissionPreflight.evaluate(
      instruction: "Run the command `make check`.", toolAllowlist: nil, permissionMode: "admin")
    #expect(report.effectiveMode == RoutinePermissionPreflight.readOnly)
    #expect(report.isBlocking)
  }

  @Test("A blank allow-list does not hide what the instruction asks for")
  func blankAllowListFallsBackToWording() {
    let report = RoutinePermissionPreflight.evaluate(
      instruction: "Run the command `npm test` in the terminal.", toolAllowlist: ["", "   "],
      permissionMode: "readOnly")
    #expect(report.requiredCapabilities == [.shell])
    #expect(report.isBlocking)
  }

  @Test("Tool names are matched however the provider spells them; reads need nothing")
  func toolNameNormalisation() {
    #expect(
      RoutinePermissionPreflight.capability(forTool: "mcp__otto__browser_open_tab") == .browser)
    #expect(RoutinePermissionPreflight.capability(forTool: " Bash ") == .shell)
    #expect(RoutinePermissionPreflight.capability(forTool: "mcp__otto__terminal_run") == .shell)
    #expect(RoutinePermissionPreflight.capability(forTool: "telegram_send") == .messaging)
    #expect(RoutinePermissionPreflight.capability(forTool: "NotebookEdit") == .fileWrite)
    for reading in ["browser.screenshot", "browser.inspect", "docs.read", "Read", "Grep", ""] {
      #expect(RoutinePermissionPreflight.capability(forTool: reading) == nil, "\(reading)")
    }
  }

  // MARK: Health

  @Test("Health precedence: paused, then stalled, then missing access, then a failed run")
  func healthPrecedence() {
    var routine = Self.routine("Run the command `make check`.", mode: "readOnly")
    routine.consecutiveFailures = RoutineHealth.stalledAfterFailures
    routine.lastError = String(repeating: "x", count: 500)
    // Repeated failures outrank the access warning, and the error shown is bounded.
    #expect(routine.health.status == .stalled)
    let reason = routine.health.reason ?? ""
    #expect(reason.hasPrefix("The last 3 runs failed. Last error: "))
    #expect(reason.count == "The last 3 runs failed. Last error: ".count + 200)

    // One failure: the access problem is the more useful thing to say.
    routine.consecutiveFailures = 1
    #expect(routine.health.status == .needsAttention)
    #expect(routine.health.reason?.contains("runs read only") == true)

    // An empty stall reason is not a stall.
    routine.consecutiveFailures = 0
    routine.lastError = nil
    routine.permissionMode = "workspaceWrite"
    routine.stalledReason = ""
    #expect(routine.health.status == .healthy)

    // A last error with no failure count still needs attention.
    routine.lastError = "Not started: missing access"
    #expect(
      routine.health
        == RoutineHealth(status: .needsAttention, reason: "Not started: missing access"))

    // Turned off wins over everything, and says why when its bot was archived.
    routine.consecutiveFailures = 9
    routine.stalledReason = "Waited 15 min for approval"
    routine.enabled = false
    #expect(routine.health.status == .paused && routine.health.reason == nil)
    routine.suspendedByProfileArchive = true
    #expect(routine.health.reason == "Its bot was archived.")
    #expect(routine.health.consecutiveFailures == 9)
  }

  // MARK: Approval source labels

  @Test("Approval source labels are one line and at most sixty characters plus an ellipsis")
  func sourceExcerptBounds() {
    #expect(ApplicationServices.sourceExcerpt("Nightly\nsync\r\n  ") == "Nightly sync")
    let long = String(repeating: "a", count: 61)
    #expect(ApplicationServices.sourceExcerpt(long) == String(repeating: "a", count: 60) + "…")
    let exact = String(repeating: "b", count: 60)
    #expect(ApplicationServices.sourceExcerpt(exact) == exact)
  }

  // MARK: Approval relay throttle

  /// Swift Testing's `#expect` cannot hold a mutating call, so decisions are taken first.
  private static func decide(
    _ throttle: inout ApprovalRelayThrottle, _ source: String, _ reason: String,
    open: [String] = [], at now: Date
  ) -> ApprovalRelayThrottle.Decision {
    throttle.decide(sourceKey: source, reason: reason, openReasons: open, now: now)
  }

  @Test("People's sessions and bots get twelve prompts per window, automations three")
  func throttleLimitsBySource() {
    var throttle = ApprovalRelayThrottle()
    let start = Date(timeIntervalSince1970: 50_000)
    #expect(throttle.limit(for: "routine:x") == 3)
    #expect(throttle.limit(for: "node:x") == 12)
    var decisions: [ApprovalRelayThrottle.Decision] = []
    for index in 0...12 {
      decisions.append(Self.decide(&throttle, "node:a", "r\(index)", at: start))
    }
    #expect(decisions == Array(repeating: .send, count: 12) + [.throttled(notify: true)])
  }

  @Test("A duplicate is not counted against the limit")
  func duplicatesDoNotConsumeQuota() {
    var throttle = ApprovalRelayThrottle()
    let now = Date(timeIntervalSince1970: 60_000)
    let source = "routine:r"
    var decisions = [Self.decide(&throttle, source, "a", at: now)]
    for _ in 0..<10 { decisions.append(Self.decide(&throttle, source, "a", open: ["a"], at: now)) }
    decisions.append(Self.decide(&throttle, source, "b", open: ["a"], at: now))
    decisions.append(Self.decide(&throttle, source, "c", at: now))
    decisions.append(Self.decide(&throttle, source, "d", at: now))
    #expect(
      decisions
        == [.send] + Array(repeating: .duplicate, count: 10)
        + [.send, .send, .throttled(notify: true)])
  }

  @Test("A runaway automation gets one notice per window, and reset starts afresh")
  func throttleNoticeRepeatsPerWindowAndResets() {
    var throttle = ApprovalRelayThrottle()
    let start = Date(timeIntervalSince1970: 70_000)
    let later = start.addingTimeInterval(throttle.window + 1)
    let source = "routine:r"
    var decisions: [ApprovalRelayThrottle.Decision] = []
    for index in 0..<3 { decisions.append(Self.decide(&throttle, source, "s\(index)", at: start)) }
    decisions.append(Self.decide(&throttle, source, "x", at: start))
    decisions.append(Self.decide(&throttle, source, "y", at: start))
    // A new window: three more go out, then one more notice.
    for index in 0..<3 { decisions.append(Self.decide(&throttle, source, "l\(index)", at: later)) }
    decisions.append(Self.decide(&throttle, source, "z", at: later))
    #expect(
      decisions
        == [
          .send, .send, .send, .throttled(notify: true), .throttled(notify: false),
          .send, .send, .send, .throttled(notify: true),
        ])
    // Switching Telegram approvals off and on clears everything.
    throttle.reset()
    #expect(Self.decide(&throttle, source, "after", at: later) == .send)
  }

  // MARK: notify.user rate limit

  @Test("Refused notifications do not extend a sender's window")
  func notifyRateLimiterSlidingWindow() {
    var limiter = NotifyRateLimiter()
    let start = Date(timeIntervalSince1970: 80_000)
    var results: [Bool] = []
    for _ in 0..<6 { results.append(limiter.allow("routine", now: start)) }
    results.append(limiter.allow("routine", now: start.addingTimeInterval(5 * 60)))
    results.append(limiter.allow("routine", now: start.addingTimeInterval(10 * 60 - 1)))
    // Exactly one window after the first six, they no longer count.
    results.append(limiter.allow("routine", now: start.addingTimeInterval(10 * 60)))
    #expect(results == Array(repeating: true, count: 6) + [false, false, true])
  }

  // MARK: Telegram media validation

  private static func refusal(_ path: String) -> TelegramOutgoingMedia.ValidationError? {
    do {
      _ = try TelegramOutgoingMedia.validate(path: path)
      return nil
    } catch {
      return error as? TelegramOutgoingMedia.ValidationError
    }
  }

  private static func temporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appending(path: "otto-release-audit-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  /// A sparse file of `bytes` bytes: instant to make, takes no disk space.
  private static func sparse(_ url: URL, bytes: Int) throws {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(bytes))
    try handle.close()
  }

  @Test("Files over Telegram's limits are refused with the limit that applies")
  func mediaSizeLimits() throws {
    let root = try Self.temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let fifty = 50 * 1_024 * 1_024
    let atLimit = root.appending(path: "exact.pdf")
    try Self.sparse(atLimit, bytes: fifty)
    #expect(try TelegramOutgoingMedia.validate(path: atLimit.path).byteCount == fifty)
    for name in ["big.pdf", "big.mov", "big.png"] {
      let url = root.appending(path: name)
      try Self.sparse(url, bytes: fifty + 1)
      // A photo too big for sendPhoto becomes a document, which is then over 50 MB too.
      #expect(Self.refusal(url.path) == .tooLarge(limitMB: 50), "\(name)")
    }
    let photoAtLimit = root.appending(path: "edge.jpg")
    try Self.sparse(photoAtLimit, bytes: TelegramOutgoingMedia.Kind.photo.maxBytes)
    #expect(try TelegramOutgoingMedia.validate(path: photoAtLimit.path).kind == .photo)
  }

  @Test("An unreadable file is refused, not uploaded empty")
  func mediaUnreadable() throws {
    // Root can read anything; the check only means something for an ordinary user.
    guard getuid() != 0 else { return }
    let root = try Self.temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "locked.png")
    try Data([1, 2, 3]).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    #expect(Self.refusal(url.path) == .unreadable)
  }

  @Test("Every known credential file name and key type is refused, in any case")
  func mediaCredentialNames() throws {
    let root = try Self.temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    for name in [
      "id_ecdsa", "id_dsa.pub", "ID_RSA.pub", ".npmrc", ".pypirc", ".pgpass", ".my.cnf",
      "credentials.json", "known_hosts", "authorized_keys", ".ENV.local", "cert.P12",
      "login.keychain-db", "tls.KEY",
    ] {
      let url = root.appending(path: name)
      try Data("secret".utf8).write(to: url)
      #expect(Self.refusal(url.path) == .sensitiveLocation, "\(name)")
    }
    // Folders that hold credentials, anywhere in the path.
    for folder in [".gnupg", ".kube", ".docker", ".config/gh"] {
      let url = root.appending(path: "\(folder)/notes.txt")
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("x".utf8).write(to: url)
      #expect(Self.refusal(url.path) == .sensitiveLocation, "\(folder)")
    }
    // Look-alikes are fine.
    let env = root.appending(path: "environment.md")
    try Data("x".utf8).write(to: env)
    #expect(Self.refusal(env.path) == nil)
  }

  @Test("A chain of links to a credential file is refused; surrounding spaces are trimmed")
  func mediaLinkChainAndWhitespace() throws {
    let root = try Self.temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let secret = root.appending(path: "home/.pgpass")
    try fm.createDirectory(
      at: secret.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("db:5432:*:u:p".utf8).write(to: secret)
    let hop = root.appending(path: "hop.txt")
    try fm.createSymbolicLink(atPath: hop.path, withDestinationPath: secret.path)
    let shown = root.appending(path: "chart.png")
    try fm.createSymbolicLink(atPath: shown.path, withDestinationPath: hop.path)
    #expect(Self.refusal(shown.path) == .sensitiveLocation)

    let photo = root.appending(path: "ok.png")
    try Data([1]).write(to: photo)
    let media = try TelegramOutgoingMedia.validate(path: "  \(photo.path)\n")
    #expect(media.kind == .photo)
    #expect(Self.refusal(" relative.png") == .notAbsolute)
  }

  // MARK: Answer cards on phone chats

  @Test("A card's line breaks never split the one-line phone version")
  func answerCardPlainTextIsOneLine() {
    let reply = """
      ```otto-card
      {"title":"Weekly\\nsales","metrics":[{"label":"Re\\nvenue","value":"$4K\\n(up)","status":"good"}],"summary":"Good\\nweek."}
      ```
      """
    let text = ChatChannelReplyFormatter.plainText(reply)
    #expect(text == "Weekly sales: Re venue ($4K (up)) — Good week.")
    #expect(!text.contains("\n"))
  }

  @Test("An oversized card body becomes a short note, never raw JSON")
  func oversizedAnswerCard() {
    let summary = String(repeating: "x", count: 20_001)
    let reply =
      "```otto-card\n{\"title\":\"T\",\"metrics\":[{\"label\":\"A\",\"value\":\"1\"}],\"summary\":\"\(summary)\"}\n```"
    #expect(OttoAnswerCard.parse(String(reply.dropFirst(13).dropLast(4))) == nil)
    let messages = ChatChannelReplyFormatter.telegramMessages(reply)
    #expect(messages == ["(summary card in Otto)"])
  }

  @Test("Colour words and arrows map to the same three judgements")
  func answerCardToneAliases() {
    func tone(_ status: String?) -> OttoAnswerCard.Tone {
      OttoAnswerCard.Metric(label: "A", value: "1", status: status).tone
    }
    for good in ["green", "UP", " good "] { #expect(tone(good) == .good, "\(good)") }
    for watch in ["yellow", "Amber", "warning"] { #expect(tone(watch) == .watch, "\(watch)") }
    for bad in ["red", "Down"] { #expect(tone(bad) == .bad, "\(bad)") }
    for neutral in ["", "flat", "#ff0000"] { #expect(tone(neutral) == .neutral, "\(neutral)") }
    // A neutral figure is read without a judgement word.
    let card = OttoAnswerCard(title: "T", metrics: [.init(label: "Visits", value: "9")])
    #expect(card.accessibilityText == "T. Visits 9")
  }
}
