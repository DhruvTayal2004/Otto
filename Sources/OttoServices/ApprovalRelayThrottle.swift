import Foundation

/// Keeps approval prompts sent to a chat channel from turning into spam (issue #117). A broken
/// automation that fires every few minutes and parks on the same approval each time would
/// otherwise send a new Approve/Deny prompt for every run.
///
/// Two rules, per source (an automation, a bot or a session):
/// - The same request text is not offered again while an earlier offer of it is still open.
/// - At most `limit(for:)` prompts go out per `window`. The first prompt held back is replaced
///   by one plain notice saying further approvals from that source wait in Otto on the Mac.
struct ApprovalRelayThrottle {
  enum Decision: Equatable {
    case send
    /// An identical request from this source is already waiting in the chat.
    case duplicate
    /// Over the limit. `notify` is true only for the first one held back in this window.
    case throttled(notify: Bool)
  }

  /// Automations run unattended and repeat, so they get a tighter limit than people's sessions.
  var automationLimit = 3
  var otherLimit = 12
  var window: TimeInterval = 30 * 60

  private var sent: [String: [Date]] = [:]
  private var notified: [String: Date] = [:]

  func limit(for sourceKey: String) -> Int {
    sourceKey.hasPrefix("routine:") ? automationLimit : otherLimit
  }

  /// Decides whether to send a prompt. `openReasons` are the request texts this source already
  /// has waiting in the chat. A `.send` decision is counted against the limit.
  mutating func decide(
    sourceKey: String, reason: String, openReasons: [String], now: Date = .now
  ) -> Decision {
    if openReasons.contains(reason) { return .duplicate }
    let recent = (sent[sourceKey] ?? []).filter { now.timeIntervalSince($0) < window }
    sent[sourceKey] = recent
    guard recent.count < limit(for: sourceKey) else {
      if let last = notified[sourceKey], now.timeIntervalSince(last) < window {
        return .throttled(notify: false)
      }
      notified[sourceKey] = now
      return .throttled(notify: true)
    }
    sent[sourceKey, default: []].append(now)
    return .send
  }

  mutating func reset() {
    sent = [:]
    notified = [:]
  }
}
