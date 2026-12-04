import Foundation
import OttoApplicationTools
import OttoModels
import OttoTools

/// A macOS notification `notify.user` asks the app to post.
public struct UserNotificationRequest: Sendable, Equatable {
  public var title: String
  public var body: String
  public var urgency: NotifyUrgency
  /// Who sent it, e.g. `Automation “Nightly sync”`.
  public var source: String
  /// The agent that sent it, so clicking the notification can open its conversation.
  public var nodeID: UUID?

  public init(
    title: String, body: String, urgency: NotifyUrgency, source: String, nodeID: UUID? = nil
  ) {
    self.title = title
    self.body = body
    self.urgency = urgency
    self.source = source
    self.nodeID = nodeID
  }
}

extension ApplicationServices {
  func registerNotifyTools() async throws {
    try await registry.register(
      NotifyUserTool { [weak self] input, context in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return await self.notifyUser(input, context: context)
      })
  }

  /// What can carry a notification right now.
  func notifyAvailability() -> NotifyAvailability {
    NotifyAvailability(
      telegram: telegram.canNotify, telegramReason: telegram.notifyUnavailableReason,
      macOS: userNotificationHandler != nil,
      macOSReason: userNotificationHandler == nil
        ? "Mac notifications aren’t available here" : nil)
  }

  /// Routes one `notify.user` call. A channel that fails falls through to Home, so the person
  /// always gets it somewhere unless the sender is over its rate limit.
  func notifyUser(_ input: NotifyUserInput, context: ToolContext) async -> NotifyUserOutput {
    let urgency = input.urgency ?? .normal
    let channel = input.channel ?? .auto
    let sender = context.sourceNodeID.map(approvalSourceKey(for:)) ?? context.actorID
    let source = context.sourceNodeID.map(approvalSourceLabel(for:)) ?? "Otto"
    guard notifyLimiter.allow(sender) else {
      return NotifyUserOutput(
        delivered: [],
        skipped: [.init(channel: channel, reason: "Rate limited")],
        summary:
          "Not sent: this sender has sent \(notifyLimiter.limit) notifications in the last "
          + "\(Int(notifyLimiter.window / 60)) minutes. Group updates into one message.")
    }
    var (targets, skipped) = NotifyRouting.plan(
      urgency: urgency, channel: channel, availability: notifyAvailability())
    if let path = input.mediaPath, !targets.contains(.telegram) {
      skipped.append(
        .init(
          channel: .telegram,
          reason: "The attachment \((path as NSString).lastPathComponent) only goes by Telegram"))
    }
    var delivered: [NotifyChannel] = []
    var mediaDelivered = false
    for target in targets {
      do {
        switch target {
        case .telegram:
          let marker = urgency == .urgent ? "‼️ " : "🔔 "
          try await telegram.notify(
            "\(marker)\(input.title)\n\n\(input.body)\n\n— \(source)", mediaPath: input.mediaPath)
          mediaDelivered = input.mediaPath != nil
        case .macos:
          let shown =
            await userNotificationHandler?(
              UserNotificationRequest(
                title: input.title, body: input.body, urgency: urgency, source: source,
                nodeID: context.sourceNodeID)) ?? false
          guard shown else {
            skipped.append(.init(channel: .macos, reason: "Mac notifications are turned off"))
            continue
          }
        case .home:
          try dailyBrief.add([
            BriefItem(
              kind: .update, title: input.title, reason: input.body, source: source,
              needsYou: urgency == .urgent, origin: .agent(source),
              action: context.sourceNodeID.map(BriefAction.openAgent))
          ])
        case .auto:
          continue
        }
        delivered.append(target)
      } catch {
        let reason =
          (error as? LocalizedError)?.errorDescription ?? "It couldn’t be delivered there."
        skipped.append(.init(channel: target, reason: reason))
      }
    }
    if delivered.isEmpty, !targets.contains(.home) {
      if (try? dailyBrief.add([
        BriefItem(
          kind: .update, title: input.title, reason: input.body, source: source,
          needsYou: urgency == .urgent, origin: .agent(source),
          action: context.sourceNodeID.map(BriefAction.openAgent))
      ])) != nil {
        delivered.append(.home)
      }
    }
    let names = delivered.map(Self.channelName)
    let summary =
      names.isEmpty
      ? "Not delivered: " + skipped.map(\.reason).joined(separator: "; ")
      : "Delivered to " + names.joined(separator: " and ") + "."
    return NotifyUserOutput(
      delivered: delivered, skipped: skipped, mediaDelivered: mediaDelivered, summary: summary)
  }

  static func channelName(_ channel: NotifyChannel) -> String {
    switch channel {
    case .telegram: "Telegram"
    case .macos: "a Mac notification"
    case .home: "the Home brief"
    case .auto: "Otto"
    }
  }

  /// One secret-free line per channel or connection live in the workspace, for the agent
  /// bootstrap's "Connected ecosystem" section (issue #130). Names, counts and status only:
  /// no tokens, keychain references, chat IDs or email addresses.
  public func connectedEcosystemLines() async -> [String] {
    var lines: [String] = [telegram.ecosystemSummary]
    if messaging.binding != nil {
      lines.append("iMessage — connected (\(messaging.status))")
    } else {
      lines.append("iMessage — not configured")
    }
    let gmail = appConnections.accounts
    if gmail.isEmpty {
      lines.append("Gmail — not connected")
    } else {
      let stale = gmail.filter(\.needsReconnect).count
      lines.append(
        "Gmail — \(gmail.count) account\(gmail.count == 1 ? "" : "s") connected"
          + (stale > 0 ? " (\(stale) need\(stale == 1 ? "s" : "") reconnecting)" : ""))
    }
    let smtpConfigured = await smtp.isConfigured
    lines.append(smtpConfigured ? "Email (SMTP) — configured" : "Email (SMTP) — not configured")
    let servers = botConnections.integrations.filter { $0.kind == .mcpServer }.map(\.name)
    if !servers.isEmpty {
      lines.append("MCP servers — " + servers.sorted().joined(separator: ", "))
    }
    let tokens = botConnections.integrations.filter { $0.kind == .token }.map(\.name)
    if !tokens.isEmpty {
      lines.append("Connected services — " + tokens.sorted().joined(separator: ", "))
    }
    lines.append(
      userNotificationHandler == nil
        ? "Mac notifications — unavailable in this run" : "Mac notifications — available")
    lines.append("Home brief — available")
    return lines
  }
}
