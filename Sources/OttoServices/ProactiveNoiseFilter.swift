import Foundation
import OttoModels

// Proactive Engine v2.1: the hard noise gate. Automated mail, bots, newsletters, muted
// channels and "ok"/"thanks"/emoji-only chatter are dropped before they can become a Home
// suggestion or touch the Project Brain.

/// Why something was dropped. Shown in counts only; never the dropped text.
public enum ProactiveNoiseReason: String, Codable, Sendable, Equatable, CaseIterable {
  case automatedSender
  case ignoredSender
  case bot
  case newsletter
  case ignoredChannel
  case ignoredKeyword
  case trivial
}

public struct ProactiveNoiseFilter: Sendable {
  public var policy: ProactiveNoisePolicy

  public init(policy: ProactiveNoisePolicy = .default) { self.policy = policy }

  /// Senders that never write to a person.
  static let automatedSenderFragments = [
    "noreply@", "no-reply@", "no_reply@", "donotreply@", "do-not-reply@", "mailer-daemon",
    "notifications@", "notification@", "postmaster@", "bounce@", "bounces@", "automated@",
  ]

  /// Text that marks a mailing list or newsletter.
  static let newsletterMarkers = [
    "unsubscribe", "view in browser", "view this email in your browser", "list-unsubscribe",
    "manage your email preferences", "manage your subscription", "email preferences",
    "you are receiving this email because", "you're receiving this email because",
  ]

  /// Whole messages that carry nothing to act on.
  static let trivialMessages: Set<String> = [
    "ok", "okay", "k", "kk", "thanks", "thank you", "thank you so much", "thanks a lot", "thx",
    "ty", "tysm", "cheers", "lol", "lmao", "haha", "nice", "cool", "great", "awesome", "yes",
    "yep", "yeah", "no", "nope", "sure", "np", "no problem", "got it", "sounds good", "will do",
    "done", "same", "agreed", "+1", "gm", "gn", "hi", "hello", "hey", "bye", "ack", "noted",
  ]

  /// Nil when the item may go on; otherwise why it is noise.
  public func verdict(_ item: ProactiveConnectorItem) -> ProactiveNoiseReason? {
    verdict(
      author: item.author, channel: item.channel, isBot: item.isBot, markers: item.markers,
      title: item.title, detail: item.detail)
  }

  /// The same rules for a signal, using the cleaned metadata its checker recorded.
  public func verdict(_ signal: ProactiveSignal) -> ProactiveNoiseReason? {
    // Otto's own local observations (Git, Home cards, wake) are never chatter.
    guard signal.isExternal else { return nil }
    return verdict(
      author: signal.metadata["author"], channel: signal.metadata["channel"],
      isBot: signal.metadata["isBot"] == "true", markers: [], title: signal.title,
      detail: signal.summary, checkTrivial: false)
  }

  func verdict(
    author: String?, channel: String?, isBot: Bool, markers: [String], title: String,
    detail: String, checkTrivial: Bool = true
  ) -> ProactiveNoiseReason? {
    let sender = (author ?? "").lowercased()
    if !sender.isEmpty {
      if Self.automatedSenderFragments.contains(where: sender.contains) { return .automatedSender }
      if policy.ignoredSenders.contains(where: { fragment in
        let fragment = fragment.trimmingCharacters(in: .whitespaces).lowercased()
        return !fragment.isEmpty && sender.contains(fragment)
      }) {
        return .ignoredSender
      }
    }
    if policy.dropBotMessages, isBot || sender.contains("[bot]") { return .bot }
    if let channel = channel.map(ProactiveMCPItemExtractor.normalizedChannel), !channel.isEmpty,
      policy.ignoredChannels.contains(where: {
        ProactiveMCPItemExtractor.normalizedChannel($0) == channel
      })
    {
      return .ignoredChannel
    }
    let text = (title + "\n" + detail).lowercased()
    if policy.dropNewsletters,
      markers.contains("list-unsubscribe") || Self.newsletterMarkers.contains(where: text.contains)
    {
      return .newsletter
    }
    if policy.ignoredKeywords.contains(where: { keyword in
      let keyword = keyword.trimmingCharacters(in: .whitespaces).lowercased()
      return !keyword.isEmpty && text.contains(keyword)
    }) {
      return .ignoredKeyword
    }
    if checkTrivial, Self.isTrivial(detail.isEmpty ? title : detail),
      Self.isTrivial(title) || title == detail || detail.isEmpty
    {
      return .trivial
    }
    return nil
  }

  /// Empty, emoji-only, punctuation-only, or a stock pleasantry.
  public static func isTrivial(_ raw: String) -> Bool {
    let words = raw.lowercased()
      .components(
        separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+")).inverted
      )
      .filter { !$0.isEmpty }
    guard !words.isEmpty else { return true }
    return trivialMessages.contains(words.joined(separator: " "))
  }
}
