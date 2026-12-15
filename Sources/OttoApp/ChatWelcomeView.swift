import AppKit
import CoreText
import OttoModels
import SwiftUI

/// Pieces of the blank chat welcome: a small live Otto whose eyes follow the pointer, the
/// suggestion links and the bots that can be brought in. Deliberately quiet; Otto's sparks are
/// the only colour. The composer itself stays owned by `AgentConversationBody`.

enum OttoSerifFont {
  static let registered: Bool = {
    var ok = true
    for name in ["InstrumentSerif-Regular", "InstrumentSerif-Italic"] {
      guard
        let url = Bundle.module.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts")
      else {
        ok = false
        continue
      }
      var error: Unmanaged<CFError>?
      if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
        // Already-registered is fine: tests and previews may load the bundle more than once.
        ok =
          ok
          && (CTFontManagerCopyAvailableFontFamilyNames() as? [String])?.contains(
            "Instrument Serif") == true
      }
    }
    return ok
  }()
}

extension Font {
  /// Editorial serif used only for the blank chat greeting. Falls back to the display face.
  static func ottoSerif(_ size: CGFloat, italic: Bool = false) -> Font {
    guard OttoSerifFont.registered else { return ottoDisplay(size) }
    let font = Font.custom("Instrument Serif", size: size, relativeTo: .largeTitle)
    return italic ? font.italic() : font
  }
}

/// One suggestion under the centered composer: quiet text that brightens on hover, separated
/// from its neighbour by a small dot. Seeds the composer rather than sending.
struct WelcomeLink: View {
  @Environment(\.ottoPalette) private var palette
  let label: String
  let leadingDot: Bool
  let scale: Double
  let pick: () -> Void
  @State private var hovering = false

  var body: some View {
    HStack(spacing: 0) {
      if leadingDot {
        Circle()
          .fill(palette.muted.opacity(0.45))
          .frame(width: 2.5 * scale, height: 2.5 * scale)
          .padding(.horizontal, 9 * scale)
          .accessibilityHidden(true)
      }
      Button(action: pick) {
        Text(label)
          .font(.ottoDisplay(max(9, 10.5 * scale)))
          .foregroundStyle(hovering ? palette.paper : palette.paper.opacity(0.62))
          .lineLimit(1)
          .padding(.vertical, 4 * scale)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .onHover { hovering = $0 }
      .animation(.easeOut(duration: 0.14), value: hovering)
      .accessibilityLabel("Use prompt: \(label)")
    }
  }
}

struct WelcomeSuggestion: Identifiable {
  let symbol: String
  let label: String
  /// Text placed in the composer; the person finishes it and presses Return.
  let seed: String
  var id: String { label }

  static let workspace: [WelcomeSuggestion] = [
    .init(
      symbol: "sun.max", label: "Brief me on today",
      seed: "Brief me on today: my calendar, inbox and anything waiting on me."),
    .init(symbol: "doc.text", label: "Draft a doc", seed: "Draft a doc about "),
    .init(
      symbol: "globe", label: "Research a website", seed: "Research this website and summarise it: "
    ),
    .init(symbol: "bolt", label: "Automate something", seed: "Set up an automation that "),
  ]

  static let code: [WelcomeSuggestion] = [
    .init(
      symbol: "binoculars", label: "Explore this code", seed: "Explore and explain this codebase."),
    .init(symbol: "hammer", label: "Build a feature", seed: "Build "),
    .init(
      symbol: "text.magnifyingglass", label: "Review my changes",
      seed: "Review my uncommitted changes and suggest improvements."),
    .init(symbol: "ladybug", label: "Fix a failure", seed: "Find and fix "),
  ]

  nonisolated(unsafe) private static let gitDirectoryCache = NSCache<NSString, NSNumber>()

  /// Code prompts only make sense when the chat works inside a git checkout.
  static func forDirectory(_ path: String?) -> [WelcomeSuggestion] {
    guard let path, !path.isEmpty else { return workspace }
    let key = path as NSString
    if let cached = gitDirectoryCache.object(forKey: key) {
      return cached.boolValue ? code : workspace
    }
    let git = URL(fileURLWithPath: path).appendingPathComponent(".git").path
    let exists = FileManager.default.fileExists(atPath: git)
    if exists {
      gitDirectoryCache.setObject(NSNumber(value: true), forKey: key)
    }
    return exists ? code : workspace
  }
}

enum WelcomeGreeting {
  static func text(now: Date = Date()) -> String {
    let hour = Calendar.current.component(.hour, from: now)
    let part = hour < 12 ? "Morning" : hour < 18 ? "Afternoon" : "Evening"
    let first =
      FirstRunPreferences.preferredFirstName
      ?? NSFullUserName().split(separator: " ").first.map(String.init)
    return first.map { "\(part), \($0)." } ?? "\(part)."
  }
}

/// Wraps chips onto as many lines as they need, centring each line.
struct WelcomeChipFlow: Layout {
  var spacing: CGFloat = 8

  private func rows(width: CGFloat, subviews: Subviews) -> [[(Int, CGSize)]] {
    var rows: [[(Int, CGSize)]] = [[]]
    var x: CGFloat = 0
    for (index, view) in subviews.enumerated() {
      let size = view.sizeThatFits(.unspecified)
      if x > 0, x + size.width > width {
        rows.append([])
        x = 0
      }
      rows[rows.count - 1].append((index, size))
      x += size.width + spacing
    }
    return rows
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = min(proposal.width ?? 600, 10_000)
    let lines = rows(width: width, subviews: subviews)
    let height =
      lines.reduce(CGFloat(0)) { total, line in
        total + (line.map(\.1.height).max() ?? 0)
      } + spacing * CGFloat(max(0, lines.count - 1))
    let lineWidths: [CGFloat] = lines.map { line in
      let content: CGFloat = line.reduce(CGFloat(0)) { $0 + $1.1.width }
      let gaps: CGFloat = spacing * CGFloat(max(0, line.count - 1))
      return content + gaps
    }
    let widest: CGFloat = lineWidths.max() ?? 0
    return CGSize(width: min(widest, width), height: height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    var y = bounds.minY
    for line in rows(width: bounds.width, subviews: subviews) {
      let lineWidth =
        line.reduce(CGFloat(0)) { $0 + $1.1.width } + spacing * CGFloat(max(0, line.count - 1))
      var x = bounds.midX - lineWidth / 2
      let height = line.map(\.1.height).max() ?? 0
      for (index, size) in line {
        subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
        x += size.width + spacing
      }
      y += height + spacing
    }
  }
}

/// One @mentionable bot in the welcome's "or bring in" row.
struct WelcomeCrewFace: View {
  @Environment(\.ottoPalette) private var palette
  let profile: AgentProfile
  var appearance: BotAppearance?
  let scale: Double
  let pick: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: pick) {
      BotAvatarView(
        presentation: BotAvatarPresentation(
          id: profile.id, name: profile.name, appearance: appearance),
        size: 18 * scale,
        showsStateBadge: false
      )
      .opacity(hovering ? 1 : 0.7)
      .offset(y: hovering ? -2 : 0)
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    // The name appears straight away on hover, above the face, so there is no need to click (or
    // wait for a system tooltip) to see who is who.
    .overlay(alignment: .top) {
      if hovering {
        Text(profile.name)
          .font(.ottoDisplay(max(8, 9.5 * scale)).weight(.medium))
          .foregroundStyle(palette.paper)
          .lineLimit(1)
          .fixedSize()
          .padding(.horizontal, 7 * scale)
          .padding(.vertical, 3 * scale)
          .background(palette.raised, in: Capsule())
          .overlay(Capsule().stroke(palette.paper.opacity(0.1), lineWidth: 1))
          .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
          .offset(y: -24 * scale)
          .transition(.opacity.combined(with: .offset(y: 3)))
          .allowsHitTesting(false)
      }
    }
    .zIndex(hovering ? 1 : 0)
    .animation(.easeOut(duration: 0.16), value: hovering)
    .accessibilityLabel("Mention \(profile.name)")
  }
}

/// Shared pointer coordinates for the welcome face. Only `WelcomeOttoFaceView` reads `location`,
/// so moving the pointer across the welcome pane never re-evaluates `AgentConversationBody`.
@MainActor
@Observable
final class WelcomeFacePointer {
  var location: CGPoint?
}

struct WelcomeOttoFaceView: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let pointer: WelcomeFacePointer
  let center: CGPoint
  let size: Double
  let nodeID: UUID
  @State private var blinking = false

  private var look: CGSize {
    guard let point = pointer.location else { return .zero }
    let dx = point.x - center.x
    let dy = point.y - center.y
    let distance = max(1, (dx * dx + dy * dy).squareRoot())
    let reach = min(1, distance / 240)
    return CGSize(width: dx / distance * reach, height: dy / distance * reach)
  }

  var body: some View {
    OttoFace(size: size, look: look, blinking: blinking)
      .task(id: nodeID) {
        guard !reduceMotion else { return }
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(Double.random(in: 3.5...6)))
          guard !Task.isCancelled else { return }
          blinking = true
          try? await Task.sleep(for: .milliseconds(140))
          blinking = false
        }
      }
  }
}
