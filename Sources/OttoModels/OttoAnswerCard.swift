import Foundation

/// A short answer card: a title, one to three key figures and an optional one-line summary.
///
/// Models write it as a fenced `otto-card` JSON block. Parsing is strict: anything that is not a
/// complete, well-formed card returns nil so the block stays an ordinary code block on the Mac
/// and is never mistaken for one. The desktop renders it as a card; phone chats get `plainText`.
public struct OttoAnswerCard: Codable, Equatable, Sendable {
  public static let fence = "otto-card"
  public static let fences: Set<String> = [fence, "muse-card"]
  public static let maximumMetrics = 3

  public var title: String
  public var metrics: [Metric]
  public var summary: String?

  public struct Metric: Codable, Equatable, Sendable {
    public var label: String
    public var value: String
    /// `good`, `watch` or `bad`; anything else (or nothing) is neutral.
    public var status: String?

    public init(label: String, value: String, status: String? = nil) {
      self.label = label
      self.value = value
      self.status = status
    }

    public var tone: Tone { Tone(status) }
  }

  /// How a figure is judged. Views map it to palette tokens; the model never names a colour.
  public enum Tone: Equatable, Sendable {
    case good, watch, bad, neutral

    init(_ status: String?) {
      switch status?.trimmingCharacters(in: .whitespaces).lowercased() {
      case "good", "green", "up": self = .good
      case "watch", "yellow", "amber", "warning": self = .watch
      case "bad", "red", "down": self = .bad
      default: self = .neutral
      }
    }

    /// The word a screen reader or phone chat uses instead of a colour.
    public var word: String? {
      switch self {
      case .good: "good"
      case .watch: "watch"
      case .bad: "needs attention"
      case .neutral: nil
      }
    }
  }

  public init(title: String, metrics: [Metric], summary: String? = nil) {
    self.title = title
    self.metrics = metrics
    self.summary = summary
  }

  /// The card in `source`, or nil when it is not valid JSON or not a complete card.
  public static func parse(_ source: String) -> OttoAnswerCard? {
    guard source.utf8.count <= 20_000,
      let card = try? JSONDecoder().decode(OttoAnswerCard.self, from: Data(source.utf8))
    else { return nil }
    let title = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty, (1...maximumMetrics).contains(card.metrics.count) else { return nil }
    var metrics: [Metric] = []
    for metric in card.metrics {
      let label = metric.label.trimmingCharacters(in: .whitespacesAndNewlines)
      let value = metric.value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !label.isEmpty, !value.isEmpty else { return nil }
      metrics.append(Metric(label: label, value: value, status: metric.status))
    }
    let summary = card.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
    return OttoAnswerCard(
      title: title, metrics: metrics, summary: summary?.isEmpty == false ? summary : nil)
  }

  /// One plain line for phone chats: `Title: Label (Value), Label (Value) — Summary`.
  public var plainText: String {
    let figures = metrics.map { "\(oneLine($0.label)) (\(oneLine($0.value)))" }
      .joined(separator: ", ")
    var line = "\(oneLine(title)): \(figures)"
    if let summary { line += " — " + oneLine(summary) }
    return line
  }

  /// What VoiceOver reads: the title, each figure with its judgement, then the summary.
  public var accessibilityText: String {
    let figures = metrics.map { metric in
      [metric.label, metric.value, metric.tone.word].compactMap { $0 }.joined(separator: " ")
    }
    return ([title] + figures + [summary].compactMap { $0 }).joined(separator: ". ")
  }

  private func oneLine(_ text: String) -> String {
    text.split(whereSeparator: \.isNewline).joined(separator: " ")
  }
}
