import OttoModels
import SwiftUI

/// Hover and keyboard-focus state for the theme picker's live preview. Hovering a row wins
/// over keyboard focus; clearing both hides the preview again.
struct ThemePickerPreviewState: Equatable {
  var hoveredThemeID: String?
  var focusedThemeID: String?

  /// The theme whose preview should sit on the left of the list, nil once the pointer leans
  /// and nothing is focused.
  var previewedThemeID: String? { hoveredThemeID ?? focusedThemeID }

  mutating func hover(_ themeID: String, isInside: Bool) {
    if isInside {
      hoveredThemeID = themeID
    } else if hoveredThemeID == themeID {
      hoveredThemeID = nil
    }
  }

  mutating func focus(_ themeID: String?) {
    focusedThemeID = themeID
  }

  mutating func clear() {
    hoveredThemeID = nil
    focusedThemeID = nil
  }
}

enum ThemePickerLayout {
  static let previewWidth: CGFloat = 244
  static let previewHeight: CGFloat = 214
  static let listWidth: CGFloat = 172
  static let listHeight: CGFloat = 318
  static let rowHeight: CGFloat = 28
  static let totalWidth: CGFloat = 469
}

/// The paint-palette control used in the header and rail. Replaces the system `Menu` so
/// hovering or focusing a theme name previews it live across the app before the person clicks.
struct OttoThemePicker<Label: View>: View {
  let currentThemeID: String?
  var arrowEdge: Edge = .bottom
  let accessibilityLabel: String
  let help: String
  let preview: (String?) -> Void
  let select: (String) -> Void
  @ViewBuilder let label: () -> Label
  @Environment(\.ottoPalette) private var palette
  @State private var showing = false

  var body: some View {
    Button {
      showing.toggle()
    } label: {
      label()
    }
    .buttonStyle(.plain)
    .accessibilityLabel(accessibilityLabel)
    .help(help)
    .popover(isPresented: $showing, arrowEdge: arrowEdge) {
      ThemePickerPanel(currentThemeID: currentThemeID, onPreview: preview) { themeID in
        preview(nil)
        select(themeID)
        showing = false
      }
      .environment(\.ottoPalette, palette)
    }
  }
}

/// Theme list and preview state owner.
struct ThemePickerPanel: View {
  @Environment(\.ottoPalette) private var palette
  let currentThemeID: String?
  let onPreview: (String?) -> Void
  let onSelect: (String) -> Void
  @State private var previewState = ThemePickerPreviewState()
  @FocusState private var focusedThemeID: String?

  private var resolvedCurrentID: String? {
    currentThemeID.map { OttoThemeCatalog.theme(id: $0).id }
  }

  private var previewedTheme: OttoThemeDefinition? {
    guard let id = previewState.previewedThemeID else { return nil }
    return OttoThemeCatalog.all.first { $0.id == id }
  }

  var body: some View {
    ThemePickerContent(
      currentThemeID: resolvedCurrentID,
      previewedTheme: previewedTheme,
      hoveredThemeID: previewState.hoveredThemeID,
      focusedThemeID: $focusedThemeID,
      onHover: { themeID, isInside in
        previewState.hover(themeID, isInside: isInside)
      },
      onSelect: { themeID in
        previewState.clear()
        focusedThemeID = nil
        onSelect(themeID)
      }
    )
    .environment(\.ottoPalette, palette)
    .onChange(of: previewState) { _, newValue in
      onPreview(newValue.previewedThemeID)
    }
    .onChange(of: focusedThemeID) { _, newValue in
      previewState.focus(newValue)
    }
    .onDisappear {
      previewState.clear()
      focusedThemeID = nil
      onPreview(nil)
    }
  }
}

/// The panel's pure layout: preview column on the left, theme names on the right.
struct ThemePickerContent: View {
  @Environment(\.ottoPalette) private var palette
  let currentThemeID: String?
  let previewedTheme: OttoThemeDefinition?
  let hoveredThemeID: String?
  @FocusState.Binding var focusedThemeID: String?
  let onHover: (String, Bool) -> Void
  let onSelect: (String) -> Void

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      ThemePreviewPane(previewedTheme: previewedTheme, currentThemeID: currentThemeID)
        .frame(width: ThemePickerLayout.previewWidth)
      Rectangle()
        .fill(palette.paper.opacity(0.08))
        .frame(width: 1)
        .frame(maxHeight: .infinity)
      themeList
        .frame(width: ThemePickerLayout.listWidth)
    }
    .padding(14)
    .frame(width: ThemePickerLayout.totalWidth)
    .background(palette.ink)
    .foregroundStyle(palette.paper)
  }

  private var themeList: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("THEMES")
        .font(.ottoMicro)
        .tracking(1.2)
        .foregroundStyle(palette.muted)
        .frame(height: 12, alignment: .leading)
      ScrollView(.vertical, showsIndicators: true) {
        VStack(spacing: 1) {
          ForEach(OttoThemeCatalog.all, id: \.id) { theme in
            themeRow(theme)
          }
        }
        .padding(.vertical, 1)
      }
      .frame(height: ThemePickerLayout.listHeight)
    }
  }

  private func themeRow(_ theme: OttoThemeDefinition) -> some View {
    let isCurrent = theme.id == currentThemeID
    let isFocused = focusedThemeID == theme.id
    let isHovered = hoveredThemeID == theme.id
    return Button {
      onSelect(theme.id)
    } label: {
      HStack(spacing: 8) {
        Text(theme.displayName)
          .font(.ottoDisplay(12.5).weight(isCurrent ? .medium : .regular))
          .foregroundStyle(palette.paper.opacity(isCurrent ? 1 : 0.86))
          .lineLimit(1)
        Spacer(minLength: 4)
        if isCurrent {
          Image(systemName: "checkmark")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(palette.signal)
        }
      }
      .padding(.horizontal, 8)
      .frame(height: ThemePickerLayout.rowHeight)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(isHovered || isFocused ? palette.paper.opacity(0.08) : Color.clear)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .strokeBorder(isFocused ? palette.signal.opacity(0.7) : Color.clear, lineWidth: 1)
      )
      .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
    .buttonStyle(.plain)
    .focusable()
    .focused($focusedThemeID, equals: theme.id)
    .focusEffectDisabled()
    .onHover { isInside in
      onHover(theme.id, isInside)
    }
    .accessibilityLabel(theme.displayName)
    .accessibilityValue(isCurrent ? "Current theme" : "")
    .accessibilityAddTraits(isCurrent ? .isSelected : [])
  }
}

/// Left-hand preview column. Empty and quiet until a theme name is hovered or focused.
struct ThemePreviewPane: View {
  @Environment(\.ottoPalette) private var palette
  @Environment(\.ottoMotion) private var motion
  let previewedTheme: OttoThemeDefinition?
  let currentThemeID: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("PREVIEW")
        .font(.ottoMicro)
        .tracking(1.2)
        .foregroundStyle(palette.muted)
        .frame(height: 12, alignment: .leading)
      ZStack(alignment: .topLeading) {
        if let theme = previewedTheme {
          ThemePreviewPopup(theme: theme, isCurrent: theme.id == currentThemeID)
            .transition(.ottoPopup(from: .trailing, reduceMotion: motion.reduceMotion))
        } else {
          placeholder
            .transition(.opacity)
        }
      }
      .frame(
        width: ThemePickerLayout.previewWidth, height: ThemePickerLayout.previewHeight,
        alignment: .topLeading
      )
      .animation(
        motion.presence(.fast, isPresented: previewedTheme != nil),
        value: previewedTheme != nil)
    }
  }

  private var placeholder: some View {
    VStack(spacing: 6) {
      Image(systemName: "paintpalette")
        .font(.system(size: 15, weight: .regular))
        .foregroundStyle(palette.muted.opacity(0.75))
      Text("Hover or focus a theme\nto preview it across Otto")
        .font(.ottoDisplay(11))
        .foregroundStyle(palette.muted)
        .multilineTextAlignment(.center)
        .lineSpacing(2)
    }
    .frame(width: ThemePickerLayout.previewWidth, height: ThemePickerLayout.previewHeight)
    .background(
      palette.paper.opacity(0.025), in: RoundedRectangle(cornerRadius: 12, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(palette.paper.opacity(0.06), lineWidth: 1)
    )
    .accessibilityHidden(true)
  }
}

/// The small pop-up: a mini sample of the real app drawn in the previewed theme's tokens,
/// with its name and material underneath. Never AI-rendered; just SwiftUI on the palette.
struct ThemePreviewPopup: View {
  let theme: OttoThemeDefinition
  let isCurrent: Bool

  var body: some View {
    let palette = OttoPalette(theme: theme)
    VStack(alignment: .leading, spacing: 8) {
      MiniThemeApplication(palette: palette)
        .frame(width: 226, height: 156)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(palette.paper.opacity(0.10), lineWidth: 1)
        )
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        VStack(alignment: .leading, spacing: 1) {
          Text(theme.displayName)
            .font(.ottoDisplay(12).weight(.semibold))
            .foregroundStyle(palette.paper)
            .lineLimit(1)
          Text(theme.previewMaterialLabel)
            .font(.ottoDisplay(10))
            .foregroundStyle(palette.muted)
            .lineLimit(1)
        }
        Spacer(minLength: 4)
        if isCurrent {
          Text("CURRENT")
            .font(.ottoMono(7.5, weight: .medium))
            .tracking(1.0)
            .foregroundStyle(palette.signal)
            .lineLimit(1)
        }
      }
    }
    .padding(9)
    .frame(width: ThemePickerLayout.previewWidth, alignment: .leading)
    .background(palette.ink, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(palette.paper.opacity(0.12), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      isCurrent ? "Preview of \(theme.displayName), current theme" : "Preview of \(theme.displayName)"
    )
  }
}

extension OttoThemeDefinition {
  /// Plain-language material summary shown under the previewed theme name.
  var previewMaterialLabel: String {
    switch resolvedSurfaceMaterial {
    case .glassLight: "Light glass"
    case .glassDark: "Dark glass"
    case .matte: "Matte surface"
    case .windowGlass: isLightAppearance ? "Light window glass" : "Dark window glass"
    case .opaque: isLightAppearance ? "Light" : "Dark"
    }
  }
}

/// Miniature Otto window: themed backdrop, sidebar, conversation and composer, using the
/// theme's nine colour slots and the app's real display/mono fonts.
private struct MiniThemeApplication: View {
  let palette: OttoPalette

  var body: some View {
    ZStack {
      LinearGradient(
        colors: [palette.ink, palette.surface],
        startPoint: .topLeading, endPoint: .bottomTrailing
      )
      Circle()
        .fill(palette.signal.opacity(0.20))
        .frame(width: 110, height: 110)
        .blur(radius: 26)
        .offset(x: 80, y: -58)
      Circle()
        .fill(palette.cyan.opacity(0.16))
        .frame(width: 110, height: 110)
        .blur(radius: 26)
        .offset(x: -78, y: 64)
      HStack(spacing: 0) {
        MiniSidebar(palette: palette)
          .frame(width: 62)
        MiniConversation(palette: palette)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
      .padding(6)
    }
    .accessibilityHidden(true)
  }
}

private struct MiniSidebar: View {
  let palette: OttoPalette

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 3) {
        Circle().fill(palette.red.opacity(0.9)).frame(width: 4, height: 4)
        Circle().fill(palette.amber.opacity(0.9)).frame(width: 4, height: 4)
        Circle().fill(palette.signal.opacity(0.9)).frame(width: 4, height: 4)
      }
      .padding(.bottom, 8)
      sidebarRow("Home", active: false)
      sidebarRow("Chats", active: true)
      sidebarRow("Bots", active: false)
      sidebarRow("Files", active: false)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 7)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(palette.ink.opacity(0.86))
  }

  private func sidebarRow(_ title: String, active: Bool) -> some View {
    HStack(spacing: 3) {
      Circle()
        .fill(active ? palette.signal : palette.muted.opacity(0.6))
        .frame(width: 3, height: 3)
      Text(title)
        .font(.ottoDisplay(6.5).weight(active ? .semibold : .regular))
        .foregroundStyle(active ? palette.paper : palette.muted)
        .lineLimit(1)
    }
    .padding(.horizontal, 4)
    .frame(height: 16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      active ? palette.raised.opacity(0.92) : Color.clear,
      in: RoundedRectangle(cornerRadius: 4, style: .continuous)
    )
  }
}

private struct MiniConversation: View {
  let palette: OttoPalette

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 4) {
        Text("Work space")
          .font(.ottoDisplay(8).weight(.semibold))
          .foregroundStyle(palette.paper)
          .lineLimit(1)
        Spacer(minLength: 2)
        Circle()
          .fill(palette.red)
          .frame(width: 3.5, height: 3.5)
        Text("Open")
          .font(.ottoDisplay(6.5))
          .foregroundStyle(palette.cyan)
        Circle()
          .fill(palette.cyan)
          .frame(width: 3.5, height: 3.5)
      }
      .padding(.horizontal, 8)
      .frame(height: 21)
      .background(palette.surface.opacity(0.9))
      Rectangle()
        .fill(palette.paper.opacity(0.08))
        .frame(height: 1)

      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Spacer(minLength: 10)
          Text("Make this report shorter")
            .font(.ottoDisplay(7))
            .foregroundStyle(palette.paper)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        VStack(alignment: .leading, spacing: 3) {
          Text("Done — three short points.")
            .font(.ottoDisplay(7.5).weight(.medium))
            .foregroundStyle(palette.paper)
            .lineLimit(1)
          HStack(spacing: 4) {
            Text("SAVED")
              .font(.ottoMono(5.5, weight: .medium))
              .tracking(0.5)
              .foregroundStyle(palette.signal)
            Text("·")
              .font(.ottoMono(5.5))
              .foregroundStyle(palette.muted)
            Text("OPEN NOTES")
              .font(.ottoMono(5.5, weight: .medium))
              .tracking(0.5)
              .foregroundStyle(palette.cyan)
            Spacer(minLength: 0)
            HStack(spacing: 2.5) {
              Circle().fill(palette.amber).frame(width: 3, height: 3)
              Text("WORKING")
                .font(.ottoMono(5.5, weight: .medium))
                .tracking(0.5)
                .foregroundStyle(palette.amber)
            }
          }
        }
        HStack(spacing: 4) {
          Text("Message Otto…")
            .font(.ottoDisplay(7))
            .foregroundStyle(palette.muted)
            .lineLimit(1)
          Spacer(minLength: 0)
          ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
              .fill(palette.signal)
              .frame(width: 15, height: 12)
            Image(systemName: "arrow.up")
              .font(.system(size: 5.5, weight: .bold))
              .foregroundStyle(palette.onSignal)
          }
        }
        .padding(.horizontal, 5)
        .frame(height: 18)
        .background(
          palette.raised.opacity(0.72), in: RoundedRectangle(cornerRadius: 5, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 5, style: .continuous)
            .strokeBorder(palette.paper.opacity(0.08), lineWidth: 0.5)
        )
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(palette.surface.opacity(0.88))
    }
  }
}
