import AppKit
import Combine
import OttoApplicationTools
import OttoServices
import OttoVoice
import SwiftUI

// Shows, above every app, that Otto has the person's Mac or microphone right now: while a
// desktop tool clicks, types or reads the screen (from voice, an agent or an automation, in any
// space), and while voice is hearing them. A glow runs round the screen edge while Otto is
// operating the Mac. One Stop button ends all of it. This indicator cannot be switched off,
// unlike the notch island and Otto on Screen.

/// One line of the indicator: one reason Otto is on screen.
struct ScreenPresenceRow: Identifiable, Equatable {
  enum Kind: Equatable {
    case controlling
    case looking
    case listening
  }

  let kind: Kind
  let title: String
  let detail: String
  var id: String {
    switch kind {
    case .controlling, .looking: "desktop"
    case .listening: "microphone"
    }
  }
}

/// What the microphone is doing, for the listening row.
struct ScreenPresenceMicrophone: Equatable {
  var mode: VoiceInteractionMode
  var state: VoiceState
}

enum ScreenPresenceRows {
  /// The desktop row (the newest action) above the microphone row.
  static func rows(
    activities: [ScreenPresenceActivity], microphone: ScreenPresenceMicrophone?,
    requesterName: (ScreenPresenceActivity) -> String
  ) -> [ScreenPresenceRow] {
    var rows: [ScreenPresenceRow] = []
    if let newest = activities.max(by: { $0.startedAt < $1.startedAt }) {
      let controlling = activities.contains { $0.kind == .controlling && $0.finishedAt == nil }
      let kind: ScreenPresenceRow.Kind =
        controlling || newest.kind == .controlling ? .controlling : .looking
      let title =
        kind == .controlling ? "Otto is using your Mac" : "Otto is looking at your screen"
      var detail = "\(newest.summary) · \(requesterName(newest))"
      if newest.realInput { detail += " · real input" }
      rows.append(ScreenPresenceRow(kind: kind, title: title, detail: detail))
    }
    if let microphone {
      rows.append(
        ScreenPresenceRow(
          kind: .listening, title: "Otto is listening",
          detail: microphoneDetail(microphone)))
    }
    return rows
  }

  static func microphoneDetail(_ microphone: ScreenPresenceMicrophone) -> String {
    switch microphone.mode {
    case .command: return "Microphone on · voice command"
    case .dictate: return "Microphone on · dictation"
    case .talk:
      switch microphone.state {
      case .thinking, .endOfTurn: return "Microphone on · thinking"
      case .callingTool: return "Microphone on · working"
      case .speaking: return "Microphone on · speaking"
      default: return "Microphone on · voice conversation"
      }
    }
  }

  /// "Voice", the agent's name, or who else asked.
  static func fallbackRequester(_ activity: ScreenPresenceActivity) -> String {
    switch activity.source {
    case .voice: "asked by voice"
    case .agent: "asked by an agent"
    case .automation: "asked by an automation"
    case .userInterface, .cli, .system: "asked by Otto"
    }
  }
}

@MainActor
final class ScreenPresenceIndicatorController {
  static let shared = ScreenPresenceIndicatorController()

  private weak var spaces: OttoSpaceController?
  private var presenceTask: Task<Void, Never>?
  private var activeSpaceCancellable: AnyCancellable?
  private var voiceCancellable: AnyCancellable?
  private var activities: [ScreenPresenceActivity] = []
  private var microphone: ScreenPresenceMicrophone?
  private var panel: FloatingOverlayPanel?
  private var glowWindows: [NSWindow] = []
  private var wasShowing = false
  private let width: CGFloat = 360

  func start(spaces: OttoSpaceController, presence: ScreenPresence = .shared) {
    self.spaces = spaces
    guard presenceTask == nil else { return }
    presenceTask = Task { @MainActor [weak self] in
      for await shown in await presence.updates() {
        self?.activities = shown
        self?.refresh()
      }
    }
    activeSpaceCancellable = spaces.$active
      .receive(on: RunLoop.main)
      .sink { [weak self] runtime in self?.observe(voice: runtime.voice) }
  }

  private func observe(voice: VoiceController) {
    voiceCancellable = voice.$microphoneLive
      .combineLatest(voice.$snapshot, voice.$activeMode)
      .receive(on: RunLoop.main)
      .sink { [weak self] live, snapshot, mode in
        self?.microphone =
          live ? mode.map { ScreenPresenceMicrophone(mode: $0, state: snapshot.state) } : nil
        self?.refresh()
      }
  }

  /// Stop ends everything the indicator shows: running desktop actions are cancelled, their
  /// agents interrupted, and voice stops listening.
  func stopAll() {
    let spaces = spaces
    Task { @MainActor in
      let stopped = await ScreenPresence.shared.stop()
      for node in stopped.sourceNodeIDs {
        guard
          let owner = spaces?.opened.first(where: { runtime in
            runtime.store.snapshot.canvases.contains { $0.nodes.contains { $0.id == node } }
          })
        else { continue }
        try? await owner.services.interrupt(agentID: node)
      }
      if let voice = spaces?.active.voice, voice.microphoneLive || stopped.stoppedVoice {
        if voice.microphoneLive {
          await voice.stopListening()
        } else {
          await voice.interrupt()
        }
      }
    }
  }

  private func requesterName(_ activity: ScreenPresenceActivity) -> String {
    if activity.source == .agent || activity.source == .automation,
      let node = activity.sourceNodeID,
      let name = spaces?.opened.lazy.compactMap({ runtime in
        runtime.store.snapshot.canvases.lazy.flatMap(\.nodes).first { $0.id == node }?
          .displayName
      }).first, !name.isEmpty
    {
      return "asked by \(name)"
    }
    return ScreenPresenceRows.fallbackRequester(activity)
  }

  private func refresh() {
    let rows = ScreenPresenceRows.rows(
      activities: activities, microphone: microphone, requesterName: requesterName)
    showPanel(rows)
    showGlow(rows.contains { $0.kind == .controlling })
    let showing = !rows.isEmpty
    if showing, !wasShowing, let first = rows.first {
      NSAccessibility.post(
        element: NSApp as Any, notification: .announcementRequested,
        userInfo: [
          .announcement: first.title, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
    wasShowing = showing
  }

  private func showPanel(_ rows: [ScreenPresenceRow]) {
    guard !rows.isEmpty else {
      panel?.orderOut(nil)
      panel = nil
      return
    }
    let frame = panelFrame(rowCount: rows.count)
    let panel =
      panel ?? FloatingOverlayPanel(contentRect: frame, level: .statusBar, staysVisibleOnHide: true)
    // Kept out of screenshots and screen recordings, so desktop.screenshot sees the person's
    // screen and not Otto's own indicator.
    panel.sharingType = .none
    panel.contentView = NSHostingView(
      rootView: ScreenPresenceIndicatorView(rows: rows) { [weak self] in self?.stopAll() })
    panel.setFrame(frame, display: true)
    panel.orderFrontRegardless()
    self.panel = panel
  }

  /// Top-right of the main screen, clear of the menu bar and of the notch island in the middle.
  private func panelFrame(rowCount: Int) -> NSRect {
    let visible =
      (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
      ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let height = ScreenPresenceIndicatorView.height(rowCount: rowCount)
    return NSRect(
      x: visible.maxX - width - 16, y: visible.maxY - height - 12, width: width, height: height)
  }

  private func showGlow(_ visible: Bool) {
    guard visible else {
      for window in glowWindows { window.orderOut(nil) }
      glowWindows = []
      return
    }
    guard glowWindows.isEmpty else { return }
    glowWindows = NSScreen.screens.map { screen in
      let window = NSWindow(
        contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.level = .statusBar
      window.isOpaque = false
      window.backgroundColor = .clear
      window.hasShadow = false
      window.ignoresMouseEvents = true
      window.isReleasedWhenClosed = false
      window.sharingType = .none
      window.collectionBehavior = [
        .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
      ]
      window.contentView = NSHostingView(rootView: ScreenPresenceGlowView())
      window.setFrame(screen.frame, display: true)
      window.orderFrontRegardless()
      return window
    }
  }
}

struct ScreenPresenceIndicatorView: View {
  let rows: [ScreenPresenceRow]
  let onStop: () -> Void
  @Environment(\.ottoPalette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static func height(rowCount: Int) -> CGFloat { CGFloat(max(rowCount, 1)) * 40 + 24 }

  var body: some View {
    HStack(alignment: .center, spacing: 10) {
      VStack(alignment: .leading, spacing: 8) {
        ForEach(rows) { row in
          HStack(spacing: 10) {
            dot(for: row.kind)
            VStack(alignment: .leading, spacing: 2) {
              Text(row.title)
                .font(.ottoDisplay(13).weight(.semibold))
                .foregroundStyle(palette.paper)
              Text(row.detail)
                .font(.ottoDisplay(11.5))
                .foregroundStyle(palette.muted)
                .lineLimit(1)
                .truncationMode(.tail)
            }
          }
          .accessibilityElement(children: .combine)
        }
      }
      Spacer(minLength: 6)
      Button("Stop", action: onStop)
        .buttonStyle(.plain)
        .font(.ottoDisplay(12).weight(.semibold))
        .foregroundStyle(palette.paper)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(palette.ink.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .accessibilityLabel("Stop Otto")
        .accessibilityHint(
          "Cancels what Otto is doing on your Mac, interrupts the agent and turns the microphone "
            + "off.")
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(palette.raised.opacity(0.94), in: RoundedRectangle(cornerRadius: 12))
    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.paper.opacity(0.12)))
    .accessibilityElement(children: .contain)
  }

  private func dot(for kind: ScreenPresenceRow.Kind) -> some View {
    TimelineView(.periodic(from: .now, by: 0.5)) { context in
      let pulse = Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
      Circle()
        .fill(kind == .listening ? palette.red : palette.amber)
        .frame(width: 10, height: 10)
        .opacity(reduceMotion || pulse ? 1 : 0.55)
    }
    .frame(width: 10, height: 10)
    .accessibilityHidden(true)
  }
}

/// The edge glow while Otto operates the Mac. It never takes clicks.
struct ScreenPresenceGlowView: View {
  @Environment(\.ottoPalette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / 15, paused: reduceMotion)) { context in
      let wave = sin(context.date.timeIntervalSinceReferenceDate * 2)
      let phase = reduceMotion ? 1 : 0.7 + 0.3 * wave
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(palette.amber.opacity(0.85 * phase), lineWidth: 3)
        .shadow(color: palette.amber.opacity(0.6 * phase), radius: 12)
        .padding(1)
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}
