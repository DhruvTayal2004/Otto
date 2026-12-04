import Foundation
import OttoTools

/// How soon the person should see a notification.
public enum NotifyUrgency: String, Codable, CaseIterable, Sendable, Equatable {
  case urgent, normal, low
}

/// Where a notification goes. `auto` lets Otto choose from what is connected.
public enum NotifyChannel: String, Codable, CaseIterable, Sendable, Equatable {
  case auto, telegram, home, macos
}

public struct NotifyUserInput: Codable, Sendable, Equatable {
  public var title: String
  public var body: String
  public var urgency: NotifyUrgency?
  public var channel: NotifyChannel?
  public var mediaPath: String?

  public init(
    title: String, body: String, urgency: NotifyUrgency? = nil, channel: NotifyChannel? = nil,
    mediaPath: String? = nil
  ) {
    self.title = title
    self.body = body
    self.urgency = urgency
    self.channel = channel
    self.mediaPath = mediaPath
  }
}

public struct NotifyUserOutput: Codable, Sendable, Equatable {
  public struct Skipped: Codable, Sendable, Equatable {
    public var channel: NotifyChannel
    public var reason: String
    public init(channel: NotifyChannel, reason: String) {
      self.channel = channel
      self.reason = reason
    }
  }

  /// Channels the notification reached, in the order tried.
  public var delivered: [NotifyChannel]
  /// Channels that were asked for or tried and did not deliver, with why.
  public var skipped: [Skipped]
  /// Whether the attachment went with it (only Telegram carries attachments).
  public var mediaDelivered: Bool
  public var summary: String

  public init(
    delivered: [NotifyChannel], skipped: [Skipped], mediaDelivered: Bool = false,
    summary: String
  ) {
    self.delivered = delivered
    self.skipped = skipped
    self.mediaDelivered = mediaDelivered
    self.summary = summary
  }
}

/// What can carry a notification right now.
public struct NotifyAvailability: Sendable, Equatable {
  public var telegram: Bool
  public var telegramReason: String?
  public var macOS: Bool
  public var macOSReason: String?

  public init(
    telegram: Bool, telegramReason: String? = nil, macOS: Bool, macOSReason: String? = nil
  ) {
    self.telegram = telegram
    self.telegramReason = telegramReason
    self.macOS = macOS
    self.macOSReason = macOSReason
  }
}

/// Decides which channels a notification goes to. Home always works, so every plan ends with
/// at least one channel.
///
/// - `auto` + urgent: Telegram and a Mac notification; Home too when Telegram can't take it.
/// - `auto` + normal: a Mac notification, or Home when Mac notifications are off.
/// - `auto` + low: Home only.
/// - An explicit channel is used when available; otherwise it is reported as skipped and the
///   notification falls back to a Mac notification and Home.
public enum NotifyRouting {
  public static func plan(
    urgency: NotifyUrgency, channel: NotifyChannel, availability: NotifyAvailability
  ) -> (targets: [NotifyChannel], skipped: [NotifyUserOutput.Skipped]) {
    var targets: [NotifyChannel] = []
    var skipped: [NotifyUserOutput.Skipped] = []
    func skipTelegram() {
      skipped.append(
        .init(channel: .telegram, reason: availability.telegramReason ?? "Telegram unavailable"))
    }
    func skipMac() {
      skipped.append(
        .init(
          channel: .macos,
          reason: availability.macOSReason ?? "Mac notifications are unavailable"))
    }
    switch channel {
    case .telegram:
      if availability.telegram {
        targets = [.telegram]
      } else {
        skipTelegram()
        if availability.macOS { targets.append(.macos) }
        targets.append(.home)
      }
    case .macos:
      if availability.macOS {
        targets = [.macos]
      } else {
        skipMac()
        targets = [.home]
      }
    case .home:
      targets = [.home]
    case .auto:
      switch urgency {
      case .urgent:
        if availability.telegram { targets.append(.telegram) } else { skipTelegram() }
        if availability.macOS { targets.append(.macos) }
        if !availability.telegram { targets.append(.home) }
      case .normal:
        targets = availability.macOS ? [.macos] : [.home]
      case .low:
        targets = [.home]
      }
    }
    return (targets, skipped)
  }
}

/// Keeps one agent from flooding the person: at most `limit` notifications per `window` for
/// each sender, with urgent ones sharing the same budget.
public struct NotifyRateLimiter: Sendable {
  public var limit: Int
  public var window: TimeInterval
  private var sent: [String: [Date]] = [:]

  public init(limit: Int = 6, window: TimeInterval = 10 * 60) {
    self.limit = limit
    self.window = window
  }

  /// Counts and allows the notification, or returns false when the sender is over its limit.
  public mutating func allow(_ sender: String, now: Date = .now) -> Bool {
    var recent = (sent[sender] ?? []).filter { now.timeIntervalSince($0) < window }
    guard recent.count < limit else {
      sent[sender] = recent
      return false
    }
    recent.append(now)
    sent[sender] = recent
    return true
  }
}

/// `notify.user`: tells the person something proactively, through whichever connected channel
/// fits (issue #134). Separate from tool approvals, which Otto raises on its own.
public struct NotifyUserTool: OttoTool {
  public static let maxTitleLength = 120
  public static let maxBodyLength = 2_000

  public static let definition = ToolDefinition(
    name: "notify.user",
    description:
      "Proactively notifies the person: a long task finished, something urgent needs them, or a file they should see. Not for approvals (Otto asks for those itself) and not for routine progress. channel auto picks for you: urgent goes to Telegram when it is paired plus a Mac notification, normal to a Mac notification, low to the Home brief. mediaPath attaches a local image, video or file when it goes to Telegram. Returns which channels delivered.",
    inputSchema: .objectSchema(
      properties: [
        "title": .stringSchema(description: "Short headline, up to 120 characters"),
        "body": .stringSchema(description: "The message, concise, up to 2,000 characters"),
        "urgency": .stringSchema(description: "urgent, normal (default) or low"),
        "channel": .stringSchema(description: "auto (default), telegram, home or macos"),
        "mediaPath": .stringSchema(
          description:
            "Optional absolute path to a local image, video or file to attach on Telegram"),
      ],
      required: ["title", "body"]),
    outputSchema: .objectSchema(),
    requiredScopes: [.agentRead],
    riskLevel: .reversible)

  private let handler:
    @MainActor @Sendable (NotifyUserInput, ToolContext) async throws -> NotifyUserOutput

  public init(
    handler:
      @escaping @MainActor @Sendable (NotifyUserInput, ToolContext) async throws ->
      NotifyUserOutput
  ) { self.handler = handler }

  public func call(_ input: NotifyUserInput, context: ToolContext) async throws -> NotifyUserOutput
  {
    let title = input.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let body = input.body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty, !body.isEmpty else {
      throw ToolRegistryError.invalidInput("A notification needs a title and a body")
    }
    guard title.count <= Self.maxTitleLength else {
      throw ToolRegistryError.invalidInput("Keep the title to \(Self.maxTitleLength) characters")
    }
    guard body.count <= Self.maxBodyLength else {
      throw ToolRegistryError.invalidInput("Keep the body to \(Self.maxBodyLength) characters")
    }
    var cleaned = input
    cleaned.title = title
    cleaned.body = body
    cleaned.mediaPath = input.mediaPath?.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.mediaPath?.isEmpty == true { cleaned.mediaPath = nil }
    return try await handler(cleaned, context)
  }
}
