import AppKit
import Foundation
import OttoApplicationTools
import OttoCore
import OttoModels
import OttoServices
import SwiftUI
import Testing

@testable import OttoApp

/// Opt-in visual check of the first-run welcome, Home's Getting started card and the Home
/// tour. Set OTTO_FIRST_RUN_SNAPSHOT_DIR to run it.
@Suite("First-run snapshots")
@MainActor
struct FirstRunSnapshotTests {
  @Test func renderFirstRun() throws {
    guard let output = ProcessInfo.processInfo.environment["OTTO_FIRST_RUN_SNAPSHOT_DIR"] else {
      return
    }
    let workspace = FileManager.default.temporaryDirectory.appending(path: "first-run-\(UUID())")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workspace) }
    let canvas = CanvasStore()
    canvas.dispatch(.setTheme("highfell"))
    let services = ApplicationServices(store: canvas, workspacePath: workspace.path)
    let theme = OttoThemeCatalog.theme(id: "highfell")
    let palette = OttoPalette(theme: theme)
    let providers = try JSONDecoder().decode(
      [AgentProviderInfo].self,
      from: Data(
        """
        [{"provider":"Codex","installed":true,"version":"0.114.0","compatibility":"unsupported"},
         {"provider":"Claude Code","installed":true,"version":"2.1.0","compatibility":"supported"},
         {"provider":"Pi","installed":true,"version":"1.4.0","compatibility":"unsupported"},
         {"provider":"Cursor","installed":false},{"provider":"Grok","installed":false},
         {"provider":"Kimi","installed":false},{"provider":"OpenCode","installed":false},
         {"provider":"Hermes","installed":false}]
        """.utf8))
    let size = CGSize(width: 1280, height: 820)

    for step in 0..<3 {
      let view = ZStack {
        ThemeBackgroundView(theme: theme, isActive: false, scrimScale: 0.25)
        FirstRunWelcomeView(
          services: services, startStep: step, knownProviders: providers, complete: { _ in })
      }
      .environment(\.ottoPalette, palette)
      try render(view, size: size, to: "\(output)/welcome-\(step).png", light: true)
    }

    let newAgentView = NewAgentCanvasView(services: services, onCancel: {}, onCreated: { _ in })
      .environment(\.ottoPalette, palette)
    try render(newAgentView, size: size, to: "\(output)/new-agent.png", light: false)

    let chromePreview = ZStack {
      Color(red: 0.085, green: 0.088, blue: 0.095)
      VStack(alignment: .leading, spacing: 24) {
        HStack(alignment: .top, spacing: 24) {
          ProviderUsagePopoverView(
            summary: ProviderUsageSummary(
              provider: .claudeCode,
              accountLabel: "max@trigify.io",
              windows: [
                ProviderUsageWindow(
                  id: "weekly", label: "Weekly", remainingFraction: 0.96,
                  resetsAt: Date().addingTimeInterval(5 * 86400 + 14 * 3600))
              ]
            )
          )
          .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

          FloatingUpdateToastView.previewCard(
            title: "Otto update available",
            detail: "v0.2.21 → v0.2.22"
          )
        }
        SidebarCommunityCardView()
          .frame(width: 240)
      }
      .padding(36)
    }
    .environment(\.ottoPalette, palette)
    try render(
      chromePreview, size: CGSize(width: 760, height: 420), to: "\(output)/chrome-widgets.png",
      light: false)

    // Phase 5A: Top-Center Notch Agent Prompt Overlay
    let notchPreview = ZStack(alignment: .top) {
      Color(red: 0.08, green: 0.085, blue: 0.095)
      NotchIslandPromptCardView(
        prompt: .starter(agentName: "Test", colorHex: "#7C5CFF", accessory: .none),
        draft: .constant("")
      )
      .padding(.top, 14)
    }
    .environment(\.ottoPalette, palette)
    try render(
      notchPreview, size: CGSize(width: 640, height: 420), to: "\(output)/notch-prompt.png",
      light: false)

    // Phase 5B: Right-Edge Concave Agent Dock + Floating Mini-Chat Drawer
    let sampleSeat = SideDockSeat(
      id: UUID(), name: "Test", colorHex: "#7C5CFF", accessory: .none,
      isWaiting: true, isWorking: false, unreadCount: 0)
    let dockState = SideAgentDockState()
    dockState.seats = [sampleSeat]
    dockState.openSeatID = sampleSeat.id
    dockState.messages = [
      SideDockChatMessage(id: UUID(), isUser: true, text: "Unblock a task")
    ]
    dockState.inlineQuestion = SideDockInlineQuestion(
      prompt: "What are you trying to get done, and what does finished look like?",
      placeholder: "Type a quick reply…"
    )
    let sideDockPreview = ZStack(alignment: .trailing) {
      Color(red: 0.08, green: 0.085, blue: 0.095)
      SideAgentDockRootView(
        state: dockState,
        onTapSeat: { _ in }, onToggleAddPopover: {}, onPinSeat: { _ in },
        onUnpinSeat: { _ in }, onOpenSettings: {}, onCloseChat: {},
        onSendMessage: { _ in }, onAnswerInline: { _ in }, onSkipInline: {}, onOpenInMain: {}
      )
    }
    .environment(\.ottoPalette, palette)
    try render(
      sideDockPreview, size: CGSize(width: 540, height: 610), to: "\(output)/side-dock-chat.png",
      light: false)

    // Home after hiring Scout: name in the greeting, the first task in the box, the checklist.
    let defaults = UserDefaults.standard
    let keys = [
      FirstRunPreferences.preferredName, FirstRunPreferences.gettingStartedActive,
      FirstRunPreferences.gettingStartedDismissed, FirstRunPreferences.starterBotID,
    ]
    let saved = keys.map { defaults.object(forKey: $0) }
    defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
    let scout = try services.createBot(
      BotCreationRequest(
        name: "Scout", role: "Research assistant",
        responsibility: OnboardingInterest.research.starter.responsibility,
        persistResponsibilityAsJobTitle: false, provider: .claudeCode))
    defaults.set("Max", forKey: FirstRunPreferences.preferredName)
    defaults.set(true, forKey: FirstRunPreferences.gettingStartedActive)
    defaults.set(false, forKey: FirstRunPreferences.gettingStartedDismissed)
    defaults.set(scout.id.uuidString, forKey: FirstRunPreferences.starterBotID)

    for (name, step) in [("home", nil), ("tour-0", 0), ("tour-1", 1), ("tour-2", 2), ("tour-4", 4)]
      as [(String, Int?)]
    {
      let view = ZStack {
        ThemeBackgroundView(theme: theme, isActive: false, scrimScale: 0.25)
        PersonalHomeView(
          store: canvas, services: services, activity: services.botActivity,
          brief: services.dailyBrief,
          draft: .constant(OnboardingInterest.research.starter.firstTask),
          provider: .constant(.claudeCode), conversationTarget: .constant(.bot(scout.id)),
          openMarkdown: { _ in }, openBot: { _ in },
          openAgent: { _ in }, openCloud: {}, openLibrary: { _ in }, hireBot: {},
          submit: { _, _, _ in })
      }
      .overlayPreferenceValue(HomeTourAnchorsKey.self) { anchors in
        if let step {
          HomeTourOverlay(anchors: anchors, stepIndex: .constant(step), finish: {})
        }
      }
      .environment(\.ottoPalette, palette)
      try render(view, size: size, to: "\(output)/\(name).png", light: true)
    }
  }

  /// Issue #223: a provider with a reading next to one without. Set OTTO_FIRST_RUN_SNAPSHOT_DIR.
  @Test func renderUsageRings() throws {
    guard let output = ProcessInfo.processInfo.environment["OTTO_FIRST_RUN_SNAPSHOT_DIR"] else {
      return
    }
    let reset = Date().addingTimeInterval(4 * 86400 + 3 * 3600)
    let measured = ProviderUsageSummary(
      provider: .claudeCode, accountLabel: nil,
      windows: [
        ProviderUsageWindow(
          id: "claude-weekly", label: "Weekly", remainingFraction: 0.62, resetsAt: reset),
        ProviderUsageWindow(
          id: "claude-5h", label: "5-hour", remainingFraction: 0.3,
          resetsAt: Date().addingTimeInterval(2 * 3600)),
      ])
    let unreported = ProviderUsageSummary(
      provider: .pi, accountLabel: nil,
      windows: [.unreported(id: "pi-weekly", label: "Weekly")])
    let preview = ZStack {
      Color(red: 0.085, green: 0.088, blue: 0.095)
      HStack(alignment: .top, spacing: 28) {
        VStack(spacing: 8) {
          ProviderUsageRingButton(summary: measured, isPresented: .constant(false))
          ProviderUsageRingButton(summary: unreported, isPresented: .constant(false))
        }
        VStack(alignment: .leading, spacing: 16) {
          ProviderUsagePopoverView(summary: measured)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
          ProviderUsagePopoverView(summary: unreported)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
      }
      .padding(28)
    }
    try render(
      preview, size: CGSize(width: 480, height: 300), to: "\(output)/usage-rings.png",
      light: false)
  }

  private func render<V: View>(_ view: V, size: CGSize, to path: String, light: Bool) throws {
    let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(1.0))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    let data = try #require(rep.representation(using: .png, properties: [:]))
    try data.write(to: URL(fileURLWithPath: path))
  }
}
