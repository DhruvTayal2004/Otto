import Foundation

/// User-chosen look for assistant replies. Stored in UserDefaults so every chat shares it,
/// read at launch time by the provider adapters and by the chat views for text size.
public enum ReplyStyleSettings {
  public enum Style: String, CaseIterable, Sendable {
    case classic, simple, rich

    public var title: String {
      switch self {
      case .classic: return "Classic"
      case .simple: return "Simple & visual"
      case .rich: return "Rich"
      }
    }

    /// One short line on what the style is best for.
    public var goodFor: String {
      switch self {
      case .classic: return "Good for: quick chats, coding and detailed work."
      case .simple: return "Good for: busy days and skimming the answer fast."
      case .rich: return "Good for: plans, comparisons and learning something new."
      }
    }

    public var summary: String {
      switch self {
      case .classic: return "Otto's original reply style."
      case .simple: return "Short answer first, then a table or diagram."
      case .rich: return "Headings, icon rows and dividers, like a polished app."
      }
    }
  }

  public static let styleKey = "otto.replyStyle"
  public static let emojiKey = "otto.replyEmoji"
  public static let textScaleKey = "otto.replyTextScale"
  public static let textScaleRange: ClosedRange<Double> = 0.85...1.6

  public static func style(_ defaults: UserDefaults = .standard) -> Style {
    defaults.string(forKey: styleKey).flatMap(Style.init(rawValue:)) ?? .classic
  }

  public static func emojiEnabled(_ defaults: UserDefaults = .standard) -> Bool {
    defaults.object(forKey: emojiKey) as? Bool ?? true
  }

  /// Extra instructions appended to Otto's workspace guidance. Empty for Classic.
  public static func guidanceSuffix(_ defaults: UserDefaults = .standard) -> String {
    let style = style(defaults)
    let emoji = emojiEnabled(defaults)
    var parts: [String] = []
    if style != .classic {
      parts.append(
        """
        Reading load: this user wants short, easy replies, so treat a visual \
        as required, not optional, whenever a reply would run longer than three short sentences. Open \
        with a takeaway of at most two plain-language sentences, then a Markdown table, a mermaid diagram \
        or a real image, then a one-line caption. Replace any list of four or more bullets with a table. \
        Use everyday words; avoid jargon, code and file paths unless asked, and explain a necessary \
        technical term in a few words. Put long explanation, logs and evidence below <!-- otto:details --> \
        so the main view stays short. One-line confirmations stay one line. Never invent data to fill a visual.
        """)
    }
    if style == .rich {
      let heading = emoji ? "\"## 1. 🎥 Video apps\"" : "\"## 1. Video apps\""
      let rowIcon = emoji ? "a bold name with one matching emoji" : "a bold name"
      parts.append(
        """
        Polished look: make replies feel like a clean app screen, not a wall of text. Give each section a \
        short Markdown heading with a number or letter, such as \(heading). \
        Show lists of tools, apps, steps or options as rows: \(rowIcon), a dash, \
        then one short plain line saying what it does, with a --- divider between groups. Bold only the few \
        words that matter. Keep paragraphs to two sentences. End with one short next-step line the user can \
        answer in a word, such as "Want me to set this up? Say yes."
        """)
    }
    if !emoji {
      parts.append(
        "Do not use emoji or emoticons anywhere in the reply; use plain words and symbols.")
    } else if style != .classic {
      parts.append(
        "Emoji are welcome as small icons for headings and rows, never as a replacement for real logos."
      )
    }
    return parts.isEmpty ? "" : "\n\n" + parts.joined(separator: "\n\n")
  }
}
