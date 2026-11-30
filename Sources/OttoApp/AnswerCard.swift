import SwiftUI

/// A small summary card: a title and up to three big numbers, each coloured green, yellow or red.
/// Models write it as a fenced otto-card JSON block; invalid JSON stays an ordinary code block.
struct ChatAnswerCard: Codable, Equatable {
  var title: String
  var metrics: [Metric]

  struct Metric: Codable, Equatable {
    var label: String
    var value: String
    /// "good" (green), "watch" (yellow), "bad" (red). Anything else is neutral.
    var status: String?
  }
}

struct AnswerCardView: View {
  let card: ChatAnswerCard
  let scale: CGFloat
  let palette: OttoPalette

  private func tint(_ status: String?) -> Color? {
    switch status?.lowercased() {
    case "good", "green": Color.green
    case "watch", "yellow": Color.yellow
    case "bad", "red": Color.red
    default: nil
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10 * scale) {
      Text(card.title)
        .font(.ottoDisplay(max(9, 12 * scale)).weight(.semibold))
        .foregroundStyle(palette.paper)
      HStack(spacing: 8 * scale) {
        ForEach(Array(card.metrics.prefix(3).enumerated()), id: \.offset) { _, metric in
          let color = tint(metric.status)
          VStack(alignment: .leading, spacing: 2 * scale) {
            Text(metric.label)
              .font(.ottoDisplay(max(7, 9 * scale)))
              .foregroundStyle(color ?? palette.muted)
              .lineLimit(1)
            Text(metric.value)
              .font(.ottoDisplay(max(12, 20 * scale)).weight(.semibold))
              .foregroundStyle(color ?? palette.paper)
              .lineLimit(1)
              .minimumScaleFactor(0.6)
          }
          .padding(.horizontal, 10 * scale)
          .padding(.vertical, 8 * scale)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: 8 * scale, style: .continuous)
              .fill((color ?? palette.paper).opacity(0.12))
          )
        }
      }
    }
    .padding(12 * scale)
    .frame(maxWidth: min(560, 520 * scale), alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 10 * scale, style: .continuous)
        .stroke(palette.paper.opacity(0.10), lineWidth: 1)
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      "\(card.title): "
        + card.metrics.map { "\($0.label) \($0.value) \($0.status ?? "")" }.joined(separator: ", "))
  }
}
