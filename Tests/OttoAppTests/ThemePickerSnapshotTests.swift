import AppKit
import OttoModels
import SwiftUI
import Testing

@testable import OttoApp

@Suite("Theme picker hover preview snapshots")
@MainActor
struct ThemePickerSnapshotTests {
  private struct SnapshotFrame: View {
    let currentTheme: OttoThemeDefinition
    let hoveredTheme: OttoThemeDefinition?
    @FocusState private var focusedThemeID: String?

    var body: some View {
      let displayed = hoveredTheme ?? currentTheme
      let palette = OttoPalette(theme: displayed)
      VStack(spacing: 0) {
        HStack(spacing: 12) {
          Image(systemName: "sidebar.left")
            .foregroundStyle(palette.chromeForeground.opacity(0.8))
          Text("Otto Workspace")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(palette.chromeForeground)
          Spacer()
          HStack(spacing: 6) {
            Image(systemName: "paintpalette.fill")
            Text(hoveredTheme.map { "Previewing \($0.displayName)" } ?? currentTheme.displayName)
              .font(.system(size: 11.5, weight: .medium))
          }
          .foregroundStyle(palette.chromeForeground)
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .background(palette.signal.opacity(0.22), in: Capsule())
          Image(systemName: "gearshape")
            .foregroundStyle(palette.chromeForeground.opacity(0.8))
        }
        .padding(.horizontal, 18)
        .frame(height: 44)
        .background(palette.chromeBand)

        ZStack(alignment: .topTrailing) {
          HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
              Text("Sessions")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.muted)
              ForEach(["Workspace", "Research", "Build notes"], id: \.self) { label in
                HStack(spacing: 8) {
                  Circle()
                    .fill(label == "Workspace" ? palette.signal : palette.muted.opacity(0.4))
                    .frame(width: 7, height: 7)
                  Text(label)
                    .font(.system(size: 12.5, weight: label == "Workspace" ? .medium : .regular))
                    .foregroundStyle(palette.paper)
                  Spacer()
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
                .background(
                  label == "Workspace" ? palette.paper.opacity(0.08) : Color.clear,
                  in: RoundedRectangle(cornerRadius: 6))
              }
              Spacer()
            }
            .padding(14)
            .frame(width: 190)
            .frame(maxHeight: .infinity)
            .background(palette.ink.opacity(0.92))

            VStack(alignment: .leading, spacing: 12) {
              Text("Hover a theme name to preview it across Otto before clicking.")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.muted)
              Spacer()
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          }

          ThemePickerContent(
            currentThemeID: currentTheme.id,
            previewedTheme: hoveredTheme,
            hoveredThemeID: hoveredTheme?.id,
            focusedThemeID: $focusedThemeID,
            onHover: { _, _ in },
            onSelect: { _ in }
          )
          .clipShape(RoundedRectangle(cornerRadius: 12))
          .overlay(
            RoundedRectangle(cornerRadius: 12)
              .stroke(palette.paper.opacity(0.14), lineWidth: 1))
          .shadow(color: .black.opacity(0.28), radius: 22, y: 10)
          .padding(.top, 10)
          .padding(.trailing, 16)
        }
        .background(palette.ink)
      }
      .frame(width: 760, height: 430)
      .environment(\.ottoPalette, palette)
    }
  }

  @Test func renderThemePickerHoverStates() async throws {
    guard let directory = ProcessInfo.processInfo.environment["OTTO_THEME_PICKER_SNAPSHOTS"] else {
      return
    }
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    _ = NSApplication.shared

    let cases: [(String, OttoThemeDefinition, OttoThemeDefinition?)] = [
      ("theme-hover-01-default", OttoThemeCatalog.fieldNotes, nil),
      ("theme-hover-02-afterglow", OttoThemeCatalog.fieldNotes, OttoThemeCatalog.afterglow),
      ("theme-hover-03-aurora", OttoThemeCatalog.fieldNotes, OttoThemeCatalog.aurora),
      ("theme-hover-04-highfell", OttoThemeCatalog.fieldNotes, OttoThemeCatalog.highfell),
    ]

    for (name, current, hovered) in cases {
      let view = SnapshotFrame(currentTheme: current, hoveredTheme: hovered)
      let host = NSHostingView(rootView: view)
      let size = NSSize(width: 760, height: 430)
      host.frame = NSRect(origin: .zero, size: size)
      let window = NSWindow(
        contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
        styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = host
      window.orderFront(nil)
      defer { window.close() }
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(250))
      host.layoutSubtreeIfNeeded()
      let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: bitmap)
      let data = try #require(bitmap.representation(using: .png, properties: [:]))
      try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }
  }
}
