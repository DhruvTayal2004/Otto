import AppKit
import Combine
import OttoMedia
import OttoServices
import SwiftUI

/// Shows, above every app, that Otto is hearing the Mac's audio right now, for as long as an
/// `audio.listen` capture runs. The person sees what is being heard, who asked and how long is
/// left, and can stop it. It floats without taking focus, because the app being heard is usually
/// the one in front.
@MainActor
final class AudioListeningIndicatorController {
  static let shared = AudioListeningIndicatorController()

  private var panel: FloatingOverlayPanel?
  private var cancellable: AnyCancellable?
  private weak var services: ApplicationServices?
  private let size = NSSize(width: 340, height: 64)

  func start(services: ApplicationServices) {
    self.services = services
    cancellable = services.$audioListening
      .receive(on: RunLoop.main)
      .sink { [weak self] activity in self?.show(activity) }
  }

  private func show(_ activity: AudioListeningActivity?) {
    guard let activity else {
      panel?.orderOut(nil)
      panel = nil
      return
    }
    let panel =
      panel
      ?? FloatingOverlayPanel(
        contentRect: frame(), level: .statusBar, staysVisibleOnHide: true)
    panel.contentView = NSHostingView(
      rootView: AudioListeningIndicatorView(activity: activity) { [weak self] in
        self?.services?.stopListeningToAudio()
      })
    panel.setFrame(frame(), display: true)
    panel.orderFrontRegardless()
    self.panel = panel
  }

  /// Top-right of the main screen, clear of the menu bar and of the notch island in the middle.
  private func frame() -> NSRect {
    let visible =
      (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
      ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    return NSRect(
      x: visible.maxX - size.width - 16, y: visible.maxY - size.height - 12,
      width: size.width, height: size.height)
  }
}

struct AudioListeningIndicatorView: View {
  let activity: AudioListeningActivity
  let onStop: () -> Void
  @Environment(\.ottoPalette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HStack(spacing: 10) {
      TimelineView(.periodic(from: activity.startedAt, by: 0.5)) { context in
        let pulse = Int(context.date.timeIntervalSince(activity.startedAt) * 2) % 2 == 0
        Circle()
          .fill(palette.red)
          .frame(width: 10, height: 10)
          .opacity(reduceMotion || pulse ? 1 : 0.35)
      }
      .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text("Otto is listening")
          .font(.ottoDisplay(13).weight(.semibold))
          .foregroundStyle(palette.paper)
        TimelineView(.periodic(from: activity.startedAt, by: 1)) { context in
          Text(Self.detail(for: activity, at: context.date))
            .font(.ottoDisplay(11.5))
            .foregroundStyle(palette.muted)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      Spacer(minLength: 6)
      Button("Stop", action: onStop)
        .buttonStyle(.plain)
        .font(.ottoDisplay(12).weight(.semibold))
        .foregroundStyle(palette.paper)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(palette.ink.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("Stop listening")
        .accessibilityHint("Ends the audio capture. Nothing heard so far is kept.")
    }
    .padding(.horizontal, 14)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(palette.raised.opacity(0.94), in: RoundedRectangle(cornerRadius: 12))
    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.paper.opacity(0.12)))
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Self.detail(for: activity, at: .now))
  }

  /// "Music · asked by an agent · 4s left. Not saved."
  static func detail(for activity: AudioListeningActivity, at date: Date) -> String {
    let remaining = max(
      0, Int((activity.seconds - date.timeIntervalSince(activity.startedAt)).rounded(.up)))
    let target =
      activity.targetDescription.prefix(1).uppercased()
      + activity.targetDescription.dropFirst()
    let asker = activity.requestedBy.map { " · asked by \($0.lowercased())" } ?? ""
    return "\(target)\(asker) · \(remaining)s left. Not saved."
  }
}
