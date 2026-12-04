import OttoModels
import SwiftUI

/// An `otto-card` answer: a title, up to three key figures and an optional summary line.
/// Every colour comes from the theme palette, so cards follow light, dark and custom themes.
struct AnswerCardView: View {
  let card: OttoAnswerCard
  let scale: Double
  @Environment(\.ottoPalette) private var palette

  /// The theme token for a judged figure; neutral figures use ordinary ink.
  static func tint(_ tone: OttoAnswerCard.Tone, palette: OttoPalette) -> Color? {
    switch tone {
    case .good: palette.signal
    case .watch: palette.amber
    case .bad: palette.red
    case .neutral: nil
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10 * scale) {
      Text(card.title)
        .font(.ottoDisplay(max(10, 12.5 * scale)).weight(.semibold))
        .foregroundStyle(palette.paper)
      HStack(alignment: .top, spacing: 8 * scale) {
        ForEach(
          Array(card.metrics.prefix(OttoAnswerCard.maximumMetrics).enumerated()), id: \.offset
        ) { _, metric in
          figure(metric)
        }
      }
      if let summary = card.summary {
        Text(summary)
          .font(.ottoDisplay(max(9, 11 * scale)))
          .foregroundStyle(palette.muted)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(12 * scale)
    .frame(maxWidth: min(560, 520 * scale), alignment: .leading)
    .background(
      palette.raised.opacity(0.5),
      in: RoundedRectangle(cornerRadius: 10 * scale, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10 * scale, style: .continuous)
        .stroke(palette.paper.opacity(0.08), lineWidth: 1)
    )
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(card.accessibilityText)
  }

  private func figure(_ metric: OttoAnswerCard.Metric) -> some View {
    let tint = Self.tint(metric.tone, palette: palette)
    return VStack(alignment: .leading, spacing: 3 * scale) {
      HStack(spacing: 4 * scale) {
        if let tint {
          Circle().fill(tint).frame(width: 6 * scale, height: 6 * scale)
        }
        Text(metric.label)
          .font(.ottoDisplay(max(8, 9.5 * scale)))
          .foregroundStyle(palette.muted)
          .lineLimit(1)
      }
      Text(metric.value)
        .font(.ottoDisplay(max(13, 20 * scale)).weight(.semibold))
        .foregroundStyle(tint ?? palette.paper)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
    .padding(.horizontal, 10 * scale)
    .padding(.vertical, 8 * scale)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      (tint ?? palette.paper).opacity(0.10),
      in: RoundedRectangle(cornerRadius: 8 * scale, style: .continuous))
  }
}
