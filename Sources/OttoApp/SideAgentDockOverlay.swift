import AppKit
import Combine
import OttoCore
import OttoModels
import OttoRuntime
import OttoServices
import SwiftUI
import UniformTypeIdentifiers

enum SideDockEdge: String {
  case right
  case left
}

enum SideAgentDockPreferences {
  static let enabledKey = "otto.sideDock.enabled"
  static let pinnedIDsKey = "otto.sideDock.pinnedProfileIDs"
  static let verticalOffsetKey = "otto.sideDock.verticalOffset"
  static let edgeKey = "otto.sideDock.edge"

  static var isEnabled: Bool {
    if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
    return UserDefaults.standard.bool(forKey: enabledKey)
  }

  static var edge: SideDockEdge {
    SideDockEdge(rawValue: UserDefaults.standard.string(forKey: edgeKey) ?? "") ?? .right
  }

  static var verticalOffset: CGFloat {
    CGFloat(UserDefaults.standard.double(forKey: verticalOffsetKey))
  }
}

struct SideDockSeat: Identifiable, Equatable {
  let id: UUID
  let name: String
  let colorHex: String
  let accessory: BotFamily.Accessory
  let isWaiting: Bool
  let isWorking: Bool
  let unreadCount: Int
}

struct SideDockChatMessage: Identifiable, Equatable {
  let id: UUID
  let isUser: Bool
  let text: String
}

struct SideDockInlineQuestion: Equatable {
  let prompt: String
  let placeholder: String
}

struct SideDockFinishedResult: Identifiable, Equatable {
  let id: UUID
  let seatID: UUID
  let agentName: String
  let colorHex: String
  let accessory: BotFamily.Accessory
  let title: String
  let summary: String
  let createdAt: Date
  var isProactive: Bool = false
}

@MainActor
final class SideAgentDockState: ObservableObject {
  @Published var seats: [SideDockSeat] = []
  @Published var unpinnedSeats: [SideDockSeat] = []
  @Published var edge: SideDockEdge = SideAgentDockPreferences.edge
  @Published var verticalOffset: CGFloat = SideAgentDockPreferences.verticalOffset
  @Published var openSeatID: UUID?
  @Published var isPinned = false
  @Published var showingAddPopover = false
  @Published var finishedResults: [SideDockFinishedResult] = []
  @Published var messages: [SideDockChatMessage] = []
  @Published var inlineQuestion: SideDockInlineQuestion?
  @Published var inlineAnswerDraft = ""
  @Published var composerDraft = ""
  @Published var workspacePath: String? = nil

  var openSeat: SideDockSeat? {
    guard let openSeatID else { return nil }
    return seats.first(where: { $0.id == openSeatID })
  }
}

// MARK: - Right-Edge Concave Ear Shape (OpenBot agent-dock-motion.ts geometry)

/// Draws the screen-edge-hugging black concave ear with smooth top and bottom fillets.
struct ConcaveEdgeEarShape: Shape {
  var earWidth: CGFloat = 58
  var filletHeight: CGFloat = 38
  var edge: SideDockEdge = .right

  func path(in rect: CGRect) -> Path {
    let w = min(earWidth, rect.width)
    let fillet = min(filletHeight, rect.height * 0.28)
    var path = Path()
    if edge == .right {
      let xEdge = rect.maxX
      let xBody = rect.maxX - w
      path.move(to: CGPoint(x: xEdge, y: rect.minY))
      path.addCurve(
        to: CGPoint(x: xBody, y: rect.minY + fillet),
        control1: CGPoint(x: xEdge, y: rect.minY + fillet * 0.52),
        control2: CGPoint(x: xBody, y: rect.minY + fillet * 0.42)
      )
      path.addLine(to: CGPoint(x: xBody, y: rect.maxY - fillet))
      path.addCurve(
        to: CGPoint(x: xEdge, y: rect.maxY),
        control1: CGPoint(x: xBody, y: rect.maxY - fillet * 0.42),
        control2: CGPoint(x: xEdge, y: rect.maxY - fillet * 0.52)
      )
    } else {
      let xEdge = rect.minX
      let xBody = rect.minX + w
      path.move(to: CGPoint(x: xEdge, y: rect.minY))
      path.addCurve(
        to: CGPoint(x: xBody, y: rect.minY + fillet),
        control1: CGPoint(x: xEdge, y: rect.minY + fillet * 0.52),
        control2: CGPoint(x: xBody, y: rect.minY + fillet * 0.42)
      )
      path.addLine(to: CGPoint(x: xBody, y: rect.maxY - fillet))
      path.addCurve(
        to: CGPoint(x: xEdge, y: rect.maxY),
        control1: CGPoint(x: xBody, y: rect.maxY - fillet * 0.42),
        control2: CGPoint(x: xEdge, y: rect.maxY - fillet * 0.52)
      )
    }
    path.closeSubpath()
    return path
  }
}

// MARK: - Side-Edge Agent Dock Controller

@MainActor
final class SideAgentDockController: NSObject {
  static let shared = SideAgentDockController()

  let state = SideAgentDockState()
  private weak var services: ApplicationServices?
  private var store: CanvasStore?
  private var panel: FloatingOverlayPanel?
  private var host: NSHostingView<SideAgentDockRootView>?
  private var stateCancellable: AnyCancellable?
  private var profilesCancellable: AnyCancellable?
  private var fleetCancellable: AnyCancellable?
  private var storeCancellable: AnyCancellable?
  private var activeObserver: NSObjectProtocol?
  private var resignObserver: NSObjectProtocol?
  private var screenObserver: NSObjectProtocol?
  private var proactiveAmbientObserver: NSObjectProtocol?
  private var liveSyncTask: Task<Void, Never>?

  private var workingProfileIDs: Set<UUID> = []
  private var unreadCounts: [UUID: Int] = [:]
  private var resultFadeTasks: [UUID: Task<Void, Never>] = [:]
  private var resultRemainingSeconds: [UUID: TimeInterval] = [:]
  private var resultFadeStartedAt: [UUID: Date] = [:]
  private var dragStartMouseY: CGFloat?
  private var dragStartVerticalOffset: CGFloat = 0

  private let closedWidth: CGFloat = 68
  private let shelfWidth: CGFloat = 316
  private let drawerWidth: CGFloat = 500
  private let popoverWidth: CGFloat = 350
  private let drawerHeight: CGFloat = 608
  private let resultFadeDuration: TimeInterval = 8.0

  func start(services: ApplicationServices, store: CanvasStore) {
    self.services = services
    self.store = store
    state.workspacePath = services.defaultWorkspacePath
    guard SideAgentDockPreferences.isEnabled else {
      teardown()
      return
    }
    profilesCancellable = services.agentProfiles.objectWillChange
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.scheduleLiveSync()
      }
    fleetCancellable = services.fleetStore.objectWillChange
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.scheduleLiveSync()
      }
    storeCancellable = store.$snapshot
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.scheduleLiveSync()
      }
    if activeObserver == nil {
      activeObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.didBecomeActiveNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in self?.syncLiveState() }
      }
    }
    if proactiveAmbientObserver == nil {
      proactiveAmbientObserver = NotificationCenter.default.addObserver(
        forName: .ottoProactiveAmbient,
        object: nil, queue: .main
      ) { [weak self] notification in
        let payload =
          notification.userInfo?[ProactiveSurfacePayload.userInfoKey] as? ProactiveSurfacePayload
        guard let payload else { return }
        Task { @MainActor in self?.handleProactiveAmbient(payload) }
      }
    }
    syncLiveState()
    ensurePanel()
    reposition()
  }

  /// Coalesces rapid fleet/profile/store bursts (such as space-switch transcript hydration)
  /// into a single `botRoster()` + panel geometry pass.
  private func scheduleLiveSync() {
    guard liveSyncTask == nil else { return }
    liveSyncTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(60))
      guard let self, !Task.isCancelled else { return }
      self.liveSyncTask = nil
      self.syncLiveState()
    }
  }

  private func syncLiveState() {
    refreshSeats()
    refreshOpenChatMessages()
    reposition()
  }

  func refreshSeats() {
    guard let services else { return }
    let roster = services.botRoster()
    let pinnedRaw = Set(
      (UserDefaults.standard.stringArray(forKey: SideAgentDockPreferences.pinnedIDsKey) ?? [])
        .compactMap(UUID.init(uuidString:))
    )

    // Determine which bot the user is actively viewing:
    // - `viewingInDock` is the seat currently open in the Side Dock mini-chat.
    // - `viewingInApp` ONLY counts when Otto's *main window* is key (`canBecomeMain == true`),
    //   so clicking Bot A on the floating Side Dock NSPanel never clears Bot B's unread badge!
    let viewingInDock = state.openSeatID
    let viewingInApp: UUID? = {
      guard NSApp.isActive, NSApp.keyWindow?.canBecomeMain == true, let store else { return nil }
      let snap = store.snapshot
      guard snap.workspaceSurface == .chat,
        snap.chatNavigation.destination == .conversation,
        snap.chatNavigation.selectedTeamID == nil
      else { return nil }
      return snap.chatNavigation.selectedProfileID
    }()

    if let viewingInDock { unreadCounts[viewingInDock] = 0 }
    if let viewingInApp { unreadCounts[viewingInApp] = 0 }

    let allSeats: [SideDockSeat] = roster.map { entry in
      let profile = entry.profile
      let appearance = entry.appearance ?? services.botAppearance.appearance(for: profile.id)
      let colorHex = appearance?.colorHex ?? "#7C5CFF"
      let accessory = BotFamily.accessory(
        reference: appearance?.avatarRef, name: profile.name, role: profile.role)

      let snapshot = entry.nodeID.flatMap { services.fleetStore.snapshot(for: $0) }
      let isWorking =
        snapshot?.state == .working
        || snapshot?.state == .starting
        || entry.avatarState == .working
      let isWaiting =
        entry.needsYou
        || snapshot?.state == .waitingUser
        || snapshot?.state == .waitingPermission

      let wasWorking = workingProfileIDs.contains(profile.id)
      if isWorking {
        workingProfileIDs.insert(profile.id)
      } else {
        workingProfileIDs.remove(profile.id)
        if wasWorking && profile.id != viewingInDock && profile.id != viewingInApp {
          unreadCounts[profile.id, default: 0] += 1
          let summary = Self.finishedSummary(snapshot: snapshot, fallbackPreview: entry.preview)
          pushFinishedResult(
            seatID: profile.id,
            agentName: profile.name,
            colorHex: colorHex,
            accessory: accessory,
            title: "\(profile.name) finished",
            summary: summary,
            isProactive: false
          )
        }
      }

      return SideDockSeat(
        id: profile.id,
        name: profile.name,
        colorHex: colorHex,
        accessory: accessory,
        isWaiting: isWaiting,
        isWorking: isWorking,
        unreadCount: unreadCounts[profile.id] ?? 0
      )
    }

    if pinnedRaw.isEmpty {
      state.seats = Array(allSeats.prefix(4))
      state.unpinnedSeats = Array(allSeats.dropFirst(4))
    } else {
      state.seats = allSeats.filter { pinnedRaw.contains($0.id) }
      state.unpinnedSeats = allSeats.filter { !pinnedRaw.contains($0.id) }
    }
  }

  private func refreshOpenChatMessages() {
    guard let services, let openID = state.openSeatID else { return }
    guard let entry = services.botRoster().first(where: { $0.profile.id == openID }) else { return }
    let rawSnapshot = entry.nodeID.flatMap { services.fleetStore.snapshot(for: $0) }
    let snapshot: AgentRuntimeSnapshot?
    if let nodeID = entry.nodeID {
      snapshot = services.privateConversationSnapshot(rawSnapshot, nodeID: nodeID)
    } else {
      snapshot = rawSnapshot
    }

    var hydrated: [SideDockChatMessage] = []
    if let transcript = snapshot?.transcript, !transcript.isEmpty {
      let visible =
        transcript
        .filter { item in
          item.kind == .text && (item.role == .user || item.role == .assistant)
            && !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !(item.role == .user && Self.isInternalRelayPrompt(item.text))
        }
        .suffix(60)
      for item in visible {
        hydrated.append(
          SideDockChatMessage(
            id: item.id,
            isUser: item.role == .user,
            text: item.text.trimmingCharacters(in: .whitespacesAndNewlines)
          )
        )
      }
    }

    // Append active streaming text if it isn't already the final transcript row.
    if let live = snapshot?.liveText?.trimmingCharacters(in: .whitespacesAndNewlines),
      !live.isEmpty,
      hydrated.last?.text != live
    {
      hydrated.append(SideDockChatMessage(id: UUID(), isUser: false, text: live))
    }

    // Fallback if transcript hasn't populated yet.
    if hydrated.isEmpty {
      if let prompt = snapshot?.lastPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
        !prompt.isEmpty,
        !Self.isInternalRelayPrompt(prompt)
      {
        hydrated.append(SideDockChatMessage(id: UUID(), isUser: true, text: prompt))
      }
      let reply =
        snapshot?.result?.trimmingCharacters(in: .whitespacesAndNewlines)
        ?? (entry.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ? nil : entry.preview)
      if let reply, !reply.isEmpty {
        hydrated.append(SideDockChatMessage(id: UUID(), isUser: false, text: reply))
      }
    }

    if hydrated != state.messages {
      state.messages = hydrated
    }
  }

  /// Filters out internal teammate-relay instructions so only real human prompts appear as user bubbles.
  private static func isInternalRelayPrompt(_ text: String) -> Bool {
    text.contains("Writing plain text here will not reach")
      || text.contains("bot.message")
      || text.hasPrefix("[Teammate ")
      || text.hasPrefix("Teammate ")
  }

  func toggleSeat(_ seatID: UUID) {
    state.showingAddPopover = false
    dismissResults(forSeatID: seatID)
    if state.openSeatID == seatID {
      closeChat()
    } else {
      state.openSeatID = seatID
      unreadCounts[seatID] = 0
      state.composerDraft = ""
      state.messages = []
      syncLiveState()
      panel?.wantsKeyboardFocus = true
      panel?.makeKeyAndOrderFront(nil)
      NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
    }
  }

  func closeChat() {
    state.openSeatID = nil
    state.isPinned = false
    panel?.wantsKeyboardFocus = false
    reposition()
  }

  func hideDock() {
    UserDefaults.standard.set(false, forKey: SideAgentDockPreferences.enabledKey)
    closeChat()
    state.showingAddPopover = false
    teardown()
  }

  func toggleDockVisibility() {
    if SideAgentDockPreferences.isEnabled && panel != nil {
      hideDock()
    } else {
      UserDefaults.standard.set(true, forKey: SideAgentDockPreferences.enabledKey)
      if let services, let store {
        start(services: services, store: store)
      }
    }
  }

  func setEnabled(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: SideAgentDockPreferences.enabledKey)
    if enabled {
      if let services, let store {
        start(services: services, store: store)
      }
    } else {
      closeChat()
      state.showingAddPopover = false
      teardown()
    }
  }

  func setEdge(_ edge: SideDockEdge) {
    state.edge = edge
    UserDefaults.standard.set(edge.rawValue, forKey: SideAgentDockPreferences.edgeKey)
    reposition()
  }

  func setPinned(_ profileID: UUID, pinned: Bool) {
    if pinned {
      pinSeat(profileID)
    } else {
      unpinSeat(profileID)
    }
  }

  func toggleEdge() {
    setEdge(state.edge == .right ? .left : .right)
  }

  func teardown() {
    if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    if let proactiveAmbientObserver {
      NotificationCenter.default.removeObserver(proactiveAmbientObserver)
    }
    activeObserver = nil
    resignObserver = nil
    screenObserver = nil
    proactiveAmbientObserver = nil
    for task in resultFadeTasks.values { task.cancel() }
    resultFadeTasks.removeAll()
    resultRemainingSeconds.removeAll()
    resultFadeStartedAt.removeAll()
    state.finishedResults = []
    stateCancellable = nil
    profilesCancellable = nil
    fleetCancellable = nil
    storeCancellable = nil
    panel?.orderOut(nil)
    panel = nil
    host = nil
  }

  private func ensurePanel() {
    guard panel == nil else { return }
    let frame = targetFrame()
    let panel = FloatingOverlayPanel(
      contentRect: frame, level: .floating, staysVisibleOnHide: true)
    let root = SideAgentDockRootView(
      state: state,
      onTapSeat: { [weak self] id in self?.toggleSeat(id) },
      onToggleAddPopover: { [weak self] in
        guard let self else { return }
        self.state.openSeatID = nil
        self.state.showingAddPopover.toggle()
        self.panel?.wantsKeyboardFocus = self.state.showingAddPopover
        self.reposition()
        if self.state.showingAddPopover { self.panel?.makeKeyAndOrderFront(nil) }
      },
      onPinSeat: { [weak self] id in self?.pinSeat(id) },
      onUnpinSeat: { [weak self] id in self?.unpinSeat(id) },
      onOpenSettings: { [weak self] in
        self?.state.showingAddPopover = false
        self?.reposition()
        UserDefaults.standard.set(
          OttoSettingsPage.agentDock.rawValue, forKey: OttoSettingsPage.storageKey)
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .ottoOpenSettings, object: nil)
      },
      onToggleEdge: { [weak self] in self?.toggleEdge() },
      onHideDock: { [weak self] in self?.hideDock() },
      onCloseChat: { [weak self] in self?.closeChat() },
      onSendMessage: { [weak self] text in self?.sendMessage(text) },
      onAnswerInline: { [weak self] text in
        self?.state.inlineQuestion = nil
        self?.state.inlineAnswerDraft = ""
        self?.sendMessage(text)
      },
      onSkipInline: { [weak self] in
        self?.state.inlineQuestion = nil
        self?.state.inlineAnswerDraft = ""
      },
      onOpenInMain: { [weak self] in
        self?.closeChat()
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
      },
      onTapResult: { [weak self] result in
        guard let self else { return }
        self.dismissResult(id: result.id)
        if self.state.openSeatID != result.seatID {
          self.toggleSeat(result.seatID)
        }
      },
      onDismissResult: { [weak self] id in
        self?.dismissResult(id: id)
      },
      onHoverResult: { [weak self] id, hovering in
        self?.setResultHover(id: id, isHovering: hovering)
      },
      onDragStart: { [weak self] in
        self?.beginVerticalDrag()
      },
      onDragChanged: { [weak self] in
        self?.updateVerticalDrag()
      },
      onDragEnded: { [weak self] in
        self?.endVerticalDrag()
      }
    )
    let host = NSHostingView(rootView: root)
    host.frame = NSRect(origin: .zero, size: frame.size)
    host.autoresizingMask = [.width, .height]
    panel.contentView = host
    self.panel = panel
    self.host = host

    resignObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification,
      object: panel, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        if self.state.showingAddPopover {
          self.state.showingAddPopover = false
          self.reposition()
        }
        if self.state.openSeatID != nil, !self.state.isPinned {
          self.closeChat()
        }
      }
    }

    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.reposition() }
    }

    stateCancellable = state.objectWillChange
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        DispatchQueue.main.async { self?.reposition() }
      }

    if !state.seats.isEmpty {
      panel.orderFrontRegardless()
    }
  }

  private func targetFrame() -> NSRect {
    let screen = NSScreen.main ?? NSScreen.screens.first
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
    let isChatOpen = state.openSeatID != nil
    let isPopoverOpen = state.showingAddPopover
    let hasResults = !isChatOpen && !isPopoverOpen && !state.finishedResults.isEmpty
    let width =
      isChatOpen
      ? drawerWidth
      : (isPopoverOpen ? popoverWidth : (hasResults ? shelfWidth : closedWidth))
    let seatCount = max(1, state.seats.count)
    let earHeight = CGFloat(seatCount * 50 + 142)
    let height = isChatOpen ? min(drawerHeight, visible.height - 40) : max(earHeight, 236)
    let x = state.edge == .right ? (visible.maxX - width) : visible.minX
    let baseY = visible.midY - height / 2
    let minY = visible.minY + 20
    let maxY = max(minY, visible.maxY - height - 20)
    let y = min(max(minY, baseY + state.verticalOffset), maxY)
    return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
  }

  private func reposition() {
    guard let panel else { return }
    if state.seats.isEmpty && state.openSeatID == nil {
      panel.orderOut(nil)
      return
    }
    let frame = targetFrame()
    panel.setFrame(frame, display: true, animate: false)
    panel.orderFrontRegardless()
  }

  private func pinSeat(_ id: UUID) {
    var ids = state.seats.map(\.id)
    if !ids.contains(id) { ids.append(id) }
    UserDefaults.standard.set(ids.map(\.uuidString), forKey: SideAgentDockPreferences.pinnedIDsKey)
    refreshSeats()
  }

  private func unpinSeat(_ id: UUID) {
    let ids = state.seats.map(\.id).filter { $0 != id }
    UserDefaults.standard.set(ids.map(\.uuidString), forKey: SideAgentDockPreferences.pinnedIDsKey)
    if state.openSeatID == id { closeChat() }
    refreshSeats()
  }

  private func sendMessage(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let seatID = state.openSeatID else { return }
    state.composerDraft = ""
    state.messages.append(SideDockChatMessage(id: UUID(), isUser: true, text: trimmed))
    guard let services, let profile = services.agentProfiles.profile(id: seatID) else { return }
    Task {
      if let nodeID = try? await services.openBotChannel(profile, at: WorldPoint(x: 0, y: 0)) {
        try? await services.sendPrompt(agentID: nodeID, prompt: trimmed)
      }
    }
  }

  // MARK: - Finished Results Shelf & Proactive Ambient

  private static func finishedSummary(
    snapshot: AgentRuntimeSnapshot?, fallbackPreview: String
  ) -> String {
    if let result = snapshot?.result?.trimmingCharacters(in: .whitespacesAndNewlines),
      !result.isEmpty
    {
      return firstLine(result)
    }
    if let lastAssistant = snapshot?.transcript.last(where: {
      $0.kind == .text && $0.role == .assistant
        && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }) {
      return firstLine(lastAssistant.text)
    }
    let preview = fallbackPreview.trimmingCharacters(in: .whitespacesAndNewlines)
    if !preview.isEmpty {
      return firstLine(preview)
    }
    return "Ready to review."
  }

  private static func firstLine(_ text: String) -> String {
    let cleaned =
      text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: true)
      .first
      .map(String.init) ?? text
    return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func handleProactiveAmbient(_ payload: ProactiveSurfacePayload) {
    guard SideAgentDockPreferences.isEnabled else { return }
    let targetSeat: SideDockSeat? =
      payload.profileID.flatMap { pid in state.seats.first(where: { $0.id == pid }) }
      ?? state.seats.first

    guard let seat = targetSeat else { return }
    if state.openSeatID != seat.id {
      unreadCounts[seat.id, default: 0] += 1
      pushFinishedResult(
        seatID: seat.id,
        agentName: payload.agentName ?? seat.name,
        colorHex: seat.colorHex,
        accessory: seat.accessory,
        title: payload.title,
        summary: Self.firstLine(payload.summary),
        isProactive: true
      )
      refreshSeats()
      reposition()
    }
  }

  private func pushFinishedResult(
    seatID: UUID,
    agentName: String,
    colorHex: String,
    accessory: BotFamily.Accessory,
    title: String,
    summary: String,
    isProactive: Bool
  ) {
    // Replace any existing pill for this seat so the shelf stays clean.
    dismissResults(forSeatID: seatID)
    let item = SideDockFinishedResult(
      id: UUID(),
      seatID: seatID,
      agentName: agentName,
      colorHex: colorHex,
      accessory: accessory,
      title: title,
      summary: summary,
      createdAt: Date(),
      isProactive: isProactive
    )
    var updated = state.finishedResults
    updated.insert(item, at: 0)
    if updated.count > 3 {
      let dropped = updated.dropFirst(3)
      for old in dropped {
        cancelFadeTimer(id: old.id)
      }
      updated = Array(updated.prefix(3))
    }
    state.finishedResults = updated
    scheduleResultFade(id: item.id, duration: resultFadeDuration)
    reposition()
  }

  private func scheduleResultFade(id: UUID, duration: TimeInterval) {
    cancelFadeTimer(id: id)
    resultRemainingSeconds[id] = duration
    resultFadeStartedAt[id] = Date()
    resultFadeTasks[id] = Task { [weak self] in
      let nanos = UInt64(max(0.1, duration) * 1_000_000_000)
      try? await Task.sleep(nanoseconds: nanos)
      guard !Task.isCancelled else { return }
      await MainActor.run {
        self?.dismissResult(id: id)
      }
    }
  }

  private func setResultHover(id: UUID, isHovering: Bool) {
    if isHovering {
      if let started = resultFadeStartedAt[id], let planned = resultRemainingSeconds[id] {
        let elapsed = Date().timeIntervalSince(started)
        resultRemainingSeconds[id] = max(2.5, planned - elapsed)
      }
      resultFadeTasks[id]?.cancel()
      resultFadeTasks[id] = nil
      resultFadeStartedAt[id] = nil
    } else if state.finishedResults.contains(where: { $0.id == id }) {
      let remaining = resultRemainingSeconds[id] ?? 3.0
      scheduleResultFade(id: id, duration: remaining)
    }
  }

  private func dismissResult(id: UUID) {
    cancelFadeTimer(id: id)
    guard state.finishedResults.contains(where: { $0.id == id }) else { return }
    state.finishedResults.removeAll(where: { $0.id == id })
    reposition()
  }

  private func dismissResults(forSeatID seatID: UUID) {
    let matching = state.finishedResults.filter { $0.seatID == seatID }
    guard !matching.isEmpty else { return }
    for item in matching { cancelFadeTimer(id: item.id) }
    state.finishedResults.removeAll(where: { $0.seatID == seatID })
  }

  private func cancelFadeTimer(id: UUID) {
    resultFadeTasks[id]?.cancel()
    resultFadeTasks[id] = nil
    resultRemainingSeconds[id] = nil
    resultFadeStartedAt[id] = nil
  }

  // MARK: - Vertical Drag Handle

  private func beginVerticalDrag() {
    if dragStartMouseY == nil {
      dragStartMouseY = NSEvent.mouseLocation.y
      dragStartVerticalOffset = state.verticalOffset
    }
  }

  private func updateVerticalDrag() {
    if dragStartMouseY == nil {
      beginVerticalDrag()
    }
    guard let startMouseY = dragStartMouseY else { return }
    let deltaY = NSEvent.mouseLocation.y - startMouseY
    state.verticalOffset = clampVerticalOffset(dragStartVerticalOffset + deltaY)
    reposition()
  }

  private func endVerticalDrag() {
    dragStartMouseY = nil
    UserDefaults.standard.set(
      Double(state.verticalOffset),
      forKey: SideAgentDockPreferences.verticalOffsetKey
    )
  }

  private func clampVerticalOffset(_ proposed: CGFloat) -> CGFloat {
    let screen = NSScreen.main ?? NSScreen.screens.first
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
    let seatCount = max(1, state.seats.count)
    let height = max(CGFloat(seatCount * 50 + 142), 236)
    let maxOffset = max(0, (visible.height - height) / 2 - 20)
    return min(max(-maxOffset, proposed), maxOffset)
  }
}

// MARK: - Side-Edge Dock + Mini-Chat Views

struct SideAgentDockRootView: View {
  @ObservedObject var state: SideAgentDockState
  let onTapSeat: (UUID) -> Void
  let onToggleAddPopover: () -> Void
  let onPinSeat: (UUID) -> Void
  let onUnpinSeat: (UUID) -> Void
  let onOpenSettings: () -> Void
  var onToggleEdge: () -> Void = {}
  var onHideDock: () -> Void = {}
  let onCloseChat: () -> Void
  let onSendMessage: (String) -> Void
  let onAnswerInline: (String) -> Void
  let onSkipInline: () -> Void
  let onOpenInMain: () -> Void
  var onTapResult: (SideDockFinishedResult) -> Void = { _ in }
  var onDismissResult: (UUID) -> Void = { _ in }
  var onHoverResult: (UUID, Bool) -> Void = { _, _ in }
  var onDragStart: () -> Void = {}
  var onDragChanged: () -> Void = {}
  var onDragEnded: () -> Void = {}

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      if state.edge == .right {
        Spacer(minLength: 0)
        attachedPanel
        earView
      } else {
        earView
        attachedPanel
        Spacer(minLength: 0)
      }
    }
    .frame(
      maxWidth: .infinity, maxHeight: .infinity,
      alignment: state.edge == .right ? .trailing : .leading
    )
    .preferredColorScheme(.dark)
  }

  @ViewBuilder
  private var attachedPanel: some View {
    if let seat = state.openSeat {
      SideDockMiniChatView(
        seat: seat,
        isPinned: $state.isPinned,
        messages: state.messages,
        inlineQuestion: state.inlineQuestion,
        inlineAnswerDraft: $state.inlineAnswerDraft,
        composerDraft: $state.composerDraft,
        workspacePath: state.workspacePath,
        onOpenInMain: onOpenInMain,
        onRemoveFromDock: { onUnpinSeat(seat.id) },
        onClose: onCloseChat,
        onAnswerInline: onAnswerInline,
        onSkipInline: onSkipInline,
        onSend: onSendMessage
      )
      .transition(.move(edge: state.edge == .right ? .trailing : .leading).combined(with: .opacity))
    } else if state.showingAddPopover {
      SideDockAddPopoverView(
        unpinnedSeats: state.unpinnedSeats,
        onAdd: onPinSeat,
        onOpenSettings: onOpenSettings,
        onHideDock: onHideDock
      )
      .transition(
        .opacity.combined(
          with: .scale(scale: 0.96, anchor: state.edge == .right ? .trailing : .leading)))
    } else if !state.finishedResults.isEmpty {
      SideDockFinishedResultsShelfView(
        results: state.finishedResults,
        edge: state.edge,
        onTap: onTapResult,
        onDismiss: onDismissResult,
        onHover: onHoverResult
      )
      .transition(.move(edge: state.edge == .right ? .trailing : .leading).combined(with: .opacity))
    }
  }

  private var earView: some View {
    SideDockEarView(
      seats: state.seats,
      activeSeatID: state.openSeatID,
      edge: state.edge,
      onTapSeat: onTapSeat,
      onTapAdd: onToggleAddPopover,
      onOpenInMain: { _ in onOpenInMain() },
      onRemoveSeat: onUnpinSeat,
      onOpenSettings: onOpenSettings,
      onToggleEdge: onToggleEdge,
      onHideDock: onHideDock,
      onDragStart: onDragStart,
      onDragChanged: onDragChanged,
      onDragEnded: onDragEnded
    )
  }
}

/// The screen-edge black concave ear holding pinned agent seats + status badges + `+`.
struct SideDockEarView: View {
  let seats: [SideDockSeat]
  let activeSeatID: UUID?
  var edge: SideDockEdge = .right
  let onTapSeat: (UUID) -> Void
  let onTapAdd: () -> Void
  var onOpenInMain: (UUID) -> Void = { _ in }
  var onRemoveSeat: (UUID) -> Void = { _ in }
  var onOpenSettings: () -> Void = {}
  var onToggleEdge: () -> Void = {}
  var onHideDock: () -> Void = {}
  var onDragStart: () -> Void = {}
  var onDragChanged: () -> Void = {}
  var onDragEnded: () -> Void = {}

  @State private var isHoveringHandle = false
  @State private var isDraggingHandle = false

  var body: some View {
    VStack(spacing: 12) {
      ForEach(seats) { seat in
        Button {
          onTapSeat(seat.id)
        } label: {
          ZStack {
            OttoFace(
              size: 34,
              bodyColor: Color(hex: seat.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
              showsSparks: false,
              accessory: seat.accessory
            )
            .overlay(alignment: .topTrailing) {
              if seat.isWorking || seat.isWaiting {
                Circle()
                  .fill(Color(red: 0.25, green: 0.65, blue: 1.0))
                  .frame(width: 7, height: 7)
                  .offset(x: 2, y: -2)
              }
            }
            .overlay(alignment: .bottomTrailing) {
              if seat.isWorking {
                SideDockThinkingDotsView()
                  .offset(x: 8, y: 5)
              } else if seat.isWaiting {
                Image(systemName: "questionmark.bubble.fill")
                  .font(.system(size: 11, weight: .bold))
                  .foregroundStyle(.white)
                  .frame(width: 19, height: 19)
                  .background(Color(red: 0.96, green: 0.56, blue: 0.08), in: Circle())
                  .overlay(Circle().strokeBorder(Color.black, lineWidth: 1.5))
                  .offset(x: 6, y: 4)
              } else if seat.unreadCount > 0 {
                Text("\(seat.unreadCount)")
                  .font(.ottoDisplay(11).weight(.bold))
                  .foregroundStyle(.white)
                  .padding(.horizontal, 5)
                  .frame(minWidth: 19, minHeight: 19)
                  .background(
                    (Color(hex: seat.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0))
                      .opacity(0.92),
                    in: Capsule()
                  )
                  .overlay(Capsule().strokeBorder(Color.black, lineWidth: 1.5))
                  .offset(x: 6, y: 4)
              }
            }
          }
          .frame(width: 44, height: 44)
          .background(
            activeSeatID == seat.id ? Color.white.opacity(0.1) : Color.clear,
            in: Circle()
          )
          .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(seat.name)
        .contextMenu {
          Button("Open in Otto") { onOpenInMain(seat.id) }
          Button("Remove from dock") { onRemoveSeat(seat.id) }
          Divider()
          Button(edge == .right ? "Move dock to left edge" : "Move dock to right edge") {
            onToggleEdge()
          }
          Button("Hide dock") { onHideDock() }
        }
      }

      Button(action: onTapAdd) {
        Image(systemName: "plus")
          .font(.system(size: 14, weight: .medium))
          .foregroundStyle(Color.white.opacity(0.62))
          .frame(width: 34, height: 34)
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .help("Add to dock or open Dock settings")

      // Subtle curved vertical drag handle at the bottom of the concave ear
      VStack(spacing: 2.5) {
        Capsule()
          .fill(Color.white.opacity(isDraggingHandle ? 0.65 : (isHoveringHandle ? 0.45 : 0.22)))
          .frame(width: 18, height: 2.5)
        Capsule()
          .fill(Color.white.opacity(isDraggingHandle ? 0.45 : (isHoveringHandle ? 0.30 : 0.14)))
          .frame(width: 12, height: 2)
      }
      .frame(width: 34, height: 18)
      .contentShape(Rectangle())
      .onHover { hovering in
        isHoveringHandle = hovering
        if hovering {
          NSCursor.resizeUpDown.push()
        } else {
          NSCursor.pop()
        }
      }
      .gesture(
        DragGesture(minimumDistance: 2)
          .onChanged { _ in
            if !isDraggingHandle {
              isDraggingHandle = true
              onDragStart()
            }
            onDragChanged()
          }
          .onEnded { _ in
            isDraggingHandle = false
            onDragEnded()
          }
      )
      .help("Drag vertically to reposition dock")
    }
    .padding(.top, 42)
    .padding(.bottom, 34)
    .padding(.leading, edge == .right ? 8 : 6)
    .padding(.trailing, edge == .right ? 6 : 8)
    .background {
      ConcaveEdgeEarShape(earWidth: 58, filletHeight: 36, edge: edge)
        .fill(Color.black)
    }
    .contentShape(ConcaveEdgeEarShape(earWidth: 58, filletHeight: 36, edge: edge))
    .contextMenu {
      Button("Sidebar dock settings") { onOpenSettings() }
      Button(edge == .right ? "Move dock to left edge" : "Move dock to right edge") {
        onToggleEdge()
      }
      Divider()
      Button("Hide dock") { onHideDock() }
    }
  }
}

/// Compact clickable dark result pills shown beside the dock ear when a bot finishes a turn
/// or an ambient proactive draft arrives while its mini-chat is closed.
private struct SideDockFinishedResultsShelfView: View {
  let results: [SideDockFinishedResult]
  let edge: SideDockEdge
  let onTap: (SideDockFinishedResult) -> Void
  let onDismiss: (UUID) -> Void
  let onHover: (UUID, Bool) -> Void

  var body: some View {
    VStack(alignment: edge == .right ? .trailing : .leading, spacing: 8) {
      ForEach(results) { item in
        SideDockFinishedResultPillView(
          item: item,
          onTap: { onTap(item) },
          onDismiss: { onDismiss(item.id) },
          onHover: { hovering in onHover(item.id, hovering) }
        )
      }
    }
    .frame(width: 232)
  }
}

private struct SideDockFinishedResultPillView: View {
  let item: SideDockFinishedResult
  let onTap: () -> Void
  let onDismiss: () -> Void
  let onHover: (Bool) -> Void

  @State private var isHovering = false

  var body: some View {
    Button(action: onTap) {
      HStack(alignment: .center, spacing: 9) {
        OttoFace(
          size: 22,
          bodyColor: Color(hex: item.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
          showsSparks: false,
          accessory: item.accessory
        )

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 5) {
            Text(item.title)
              .font(.ottoDisplay(12).weight(.semibold))
              .foregroundStyle(.white)
              .lineLimit(1)
            if item.isProactive {
              Circle()
                .fill(Color(red: 0.36, green: 0.85, blue: 0.78))
                .frame(width: 5, height: 5)
            }
          }
          Text(item.summary)
            .font(.ottoDisplay(11.5))
            .foregroundStyle(Color.white.opacity(0.66))
            .lineLimit(1)
        }

        Spacer(minLength: 4)

        if isHovering {
          Button(action: onDismiss) {
            Image(systemName: "xmark")
              .font(.system(size: 9.5, weight: .bold))
              .foregroundStyle(Color.white.opacity(0.55))
              .frame(width: 18, height: 18)
              .background(Color.white.opacity(0.08), in: Circle())
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 11)
      .padding(.vertical, 9)
      .frame(width: 232, alignment: .leading)
      .background(
        Color(red: 0.06, green: 0.065, blue: 0.075).opacity(0.96),
        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .strokeBorder(
            isHovering ? Color.white.opacity(0.22) : Color.white.opacity(0.11),
            lineWidth: 1
          )
      )
      .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
      .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    .buttonStyle(.plain)
    .onHover { hovering in
      isHovering = hovering
      onHover(hovering)
    }
  }
}

/// Dark floating popover shown when clicking `+` on the side ear.
struct SideDockAddPopoverView: View {
  let unpinnedSeats: [SideDockSeat]
  let onAdd: (UUID) -> Void
  let onOpenSettings: () -> Void
  var onHideDock: () -> Void = {}

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if unpinnedSeats.isEmpty {
        Text("Every active bot is already pinned here.")
          .font(.ottoDisplay(13))
          .foregroundStyle(Color.white.opacity(0.48))
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 14)
          .padding(.vertical, 14)
      } else {
        VStack(spacing: 2) {
          ForEach(unpinnedSeats) { seat in
            Button {
              onAdd(seat.id)
            } label: {
              HStack(spacing: 10) {
                OttoFace(
                  size: 20,
                  bodyColor: Color(hex: seat.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
                  showsSparks: false,
                  accessory: seat.accessory
                )
                Text(seat.name)
                  .font(.ottoDisplay(13).weight(.medium))
                  .foregroundStyle(.white)
                Spacer()
                Image(systemName: "plus")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(Color.white.opacity(0.5))
              }
              .padding(.horizontal, 12)
              .padding(.vertical, 8)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.vertical, 6)
      }

      Divider().overlay(Color.white.opacity(0.08))

      Button(action: onOpenSettings) {
        HStack(spacing: 9) {
          Image(systemName: "gearshape")
            .font(.system(size: 13))
            .foregroundStyle(Color.white.opacity(0.7))
          Text("Sidebar dock settings")
            .font(.ottoDisplay(13).weight(.medium))
            .foregroundStyle(.white)
          Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      Button(action: onHideDock) {
        HStack(spacing: 9) {
          Image(systemName: "eye.slash")
            .font(.system(size: 13))
            .foregroundStyle(Color.white.opacity(0.7))
          Text("Hide dock")
            .font(.ottoDisplay(13).weight(.medium))
            .foregroundStyle(.white)
          Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
    }
    .frame(width: 244)
    .background(
      Color(red: 0.085, green: 0.088, blue: 0.095),
      in: RoundedRectangle(cornerRadius: 14, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
  }
}

/// Attached `380×560` dark floating mini-chat drawer matching OpenBot's `AgentDockChat`.
struct SideDockMiniChatView: View {
  let seat: SideDockSeat
  @Binding var isPinned: Bool
  let messages: [SideDockChatMessage]
  let inlineQuestion: SideDockInlineQuestion?
  @Binding var inlineAnswerDraft: String
  @Binding var composerDraft: String
  var workspacePath: String? = nil
  var onOpenInMain: () -> Void = {}
  var onRemoveFromDock: () -> Void = {}
  var onClose: () -> Void = {}
  var onAnswerInline: (String) -> Void = { _ in }
  var onSkipInline: () -> Void = {}
  var onSend: (String) -> Void = { _ in }

  @State private var pendingImages: [ChatImageAttachment] = []
  @State private var attachmentError: String?
  @State private var isDropTargeted = false

  private var canSend: Bool {
    !composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingImages.isEmpty
  }

  private var imageStore: ChatImageAttachmentStore {
    let root = workspacePath ?? FileManager.default.currentDirectoryPath
    return ChatImageAttachmentStore(
      directory: (root as NSString).appendingPathComponent(".otto/chat-attachments")
    )
  }

  private func pickImages() {
    NSApp.activate(ignoringOtherApps: true)
    let panel = NSOpenPanel()
    panel.level = .modalPanel
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [.image]
    panel.prompt = "Attach"
    guard panel.runModal() == .OK else { return }
    attachmentError = nil
    for url in panel.urls { attachImageURL(url) }
  }

  private func attachImageURL(_ url: URL) {
    do {
      pendingImages.append(try imageStore.saveFile(url))
    } catch {
      attachmentError = error.localizedDescription
    }
  }

  private func attachImage(_ image: NSImage) {
    do {
      pendingImages.append(try imageStore.saveImage(image))
    } catch {
      attachmentError = error.localizedDescription
    }
  }

  private func attachImagesFromPasteboard() -> Bool {
    attachmentError = nil
    do {
      pendingImages.append(contentsOf: try imageStore.paste(from: .general))
      return true
    } catch {
      attachmentError = error.localizedDescription
      return false
    }
  }

  private func sendWithAttachments() {
    let trimmed = composerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty || !pendingImages.isEmpty else { return }
    let payload: String
    if pendingImages.isEmpty {
      payload = composerDraft
    } else {
      let base =
        trimmed.isEmpty
        ? "Please look at the attached image\(pendingImages.count == 1 ? "" : "s")."
        : composerDraft
      payload = AgentConversationBody.promptText(base, referencing: pendingImages.map(\.path))
    }
    pendingImages.removeAll()
    attachmentError = nil
    onSend(payload)
  }

  var body: some View {
    VStack(spacing: 0) {
      // Header
      HStack(spacing: 10) {
        OttoFace(
          size: 28,
          bodyColor: Color(hex: seat.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
          showsSparks: false,
          accessory: seat.accessory
        )
        VStack(alignment: .leading, spacing: 1) {
          Text(seat.name)
            .font(.ottoDisplay(13.5).weight(.semibold))
            .foregroundStyle(.white)
          HStack(spacing: 4) {
            Text("Main chat")
              .font(.ottoDisplay(11.5))
              .foregroundStyle(Color.white.opacity(0.52))
            Image(systemName: "chevron.down")
              .font(.system(size: 8.5, weight: .semibold))
              .foregroundStyle(Color.white.opacity(0.45))
          }
        }
        Spacer(minLength: 8)

        Button {
          isPinned.toggle()
        } label: {
          Image(systemName: isPinned ? "pin.fill" : "pin")
            .font(.system(size: 12))
            .foregroundStyle(isPinned ? .white : Color.white.opacity(0.55))
            .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .help(isPinned ? "Close on leave" : "Keep open")

        Menu {
          Button("Open in Otto", action: onOpenInMain)
          Divider()
          Button("Remove from dock", action: onRemoveFromDock)
        } label: {
          Image(systemName: "ellipsis")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.55))
            .frame(width: 26, height: 26)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()

        Button(action: onClose) {
          Image(systemName: "xmark")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.55))
            .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 16)
      .padding(.top, 14)
      .padding(.bottom, 10)

      // Message stream + inline question card (auto-scrolls to newest message)
      ScrollViewReader { proxy in
        ScrollView {
          let dockPalette = OttoPalette(theme: OttoThemeCatalog.theme(id: "velvet"))
          VStack(alignment: .leading, spacing: 14) {
            ForEach(messages) { message in
              if message.isUser {
                HStack {
                  Spacer(minLength: 42)
                  Text(message.text)
                    .font(.ottoDisplay(13))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(
                      Color.white.opacity(0.11),
                      in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                }
                .id(message.id)
              } else {
                MarkdownMessageView(text: message.text, scale: 0.94, palette: dockPalette)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .textSelection(.enabled)
                  .id(message.id)
              }
            }

            if let question = inlineQuestion {
              inlineQuestionCard(question)
                .id("inline-question")
            }
            Color.clear.frame(height: 1).id("dock-chat-bottom")
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 10)
        }
        .scrollIndicators(.hidden)
        .onAppear {
          proxy.scrollTo("dock-chat-bottom", anchor: .bottom)
        }
        .onChange(of: messages.count) { _, _ in
          withAnimation(.easeOut(duration: 0.15)) {
            proxy.scrollTo("dock-chat-bottom", anchor: .bottom)
          }
        }
      }

      Spacer(minLength: 0)

      if !pendingImages.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(pendingImages) { image in
              HStack(spacing: 5) {
                if let nsImage = NSImage(contentsOfFile: image.path) {
                  Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                } else {
                  Image(systemName: "photo")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.white.opacity(0.7))
                }
                Text(image.name)
                  .font(.ottoDisplay(10.5))
                  .foregroundStyle(.white.opacity(0.85))
                  .lineLimit(1)
                  .frame(maxWidth: 90, alignment: .leading)
                Button {
                  pendingImages.removeAll { $0.id == image.id }
                } label: {
                  Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.6))
                }
                .buttonStyle(.plain)
              }
              .padding(.horizontal, 7)
              .padding(.vertical, 4)
              .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
          }
          .padding(.horizontal, 14)
        }
        .padding(.bottom, 6)
      }

      if let attachmentError {
        Text(attachmentError)
          .font(.ottoDisplay(10.5))
          .foregroundStyle(Color.red.opacity(0.85))
          .padding(.horizontal, 16)
          .padding(.bottom, 4)
      }

      // Composer pill
      HStack(spacing: 8) {
        Button(action: pickImages) {
          Image(systemName: "paperclip")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.65))
            .frame(width: 22, height: 26)
        }
        .buttonStyle(.plain)
        .help("Attach images")

        OttoComposerTextView(
          text: $composerDraft,
          placeholder: "Message \(seat.name)",
          font: .systemFont(ofSize: 13),
          textColor: .white,
          placeholderColor: NSColor.white.withAlphaComponent(0.4),
          tintColor: .white,
          minHeight: 22,
          maxHeight: 96,
          isEnabled: true,
          focusToken: 0,
          accessibilityLabel: "Message \(seat.name)",
          onSubmit: {
            sendWithAttachments()
          },
          onPasteImage: {
            attachImagesFromPasteboard()
          },
          onDropImageURLs: { urls in
            attachmentError = nil
            for url in urls { attachImageURL(url) }
            return !urls.isEmpty
          },
          onDropImage: { image in
            attachmentError = nil
            attachImage(image)
            return true
          }
        )

        Button {
        } label: {
          Image(systemName: "mic.fill")
            .font(.system(size: 11.5))
            .foregroundStyle(Color.white.opacity(0.65))
            .frame(width: 26, height: 26)
            .background(Color.white.opacity(0.09), in: Circle())
        }
        .buttonStyle(.plain)

        Button {
          sendWithAttachments()
        } label: {
          Image(systemName: "arrow.up")
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(Color.black.opacity(0.85))
            .frame(width: 26, height: 26)
            .background(
              canSend ? Color.white.opacity(0.95) : Color.white.opacity(0.32),
              in: Circle()
            )
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
      }
      .padding(.leading, 12)
      .padding(.trailing, 7)
      .frame(height: 40)
      .background(Color.white.opacity(0.045), in: Capsule())
      .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
      .padding(.horizontal, 14)
      .padding(.bottom, 14)
    }
    .frame(width: 380, height: 556)
    .background(Color.black, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(
          isDropTargeted ? Color.white.opacity(0.45) : Color.white.opacity(0.1),
          lineWidth: isDropTargeted ? 1.5 : 1
        )
    )
    .onDrop(of: ChatImageAttachmentStore.dropContentTypes, isTargeted: $isDropTargeted) {
      providers in
      ChatImageAttachmentStore.acceptDrop(
        providers: providers,
        onURL: { url in
          attachmentError = nil
          attachImageURL(url)
        },
        onImage: { image in
          attachmentError = nil
          attachImage(image)
        }
      )
    }
    .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    .preferredColorScheme(.dark)
  }

  private func inlineQuestionCard(_ question: SideDockInlineQuestion) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top, spacing: 8) {
        Text(question.prompt)
          .font(.ottoDisplay(13.5).weight(.semibold))
          .foregroundStyle(.white)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 6)
        Button(action: onSkipInline) {
          Image(systemName: "xmark")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.45))
        }
        .buttonStyle(.plain)
      }

      TextField(
        "",
        text: $inlineAnswerDraft,
        prompt: Text(question.placeholder).foregroundStyle(Color.white.opacity(0.4))
      )
      .textFieldStyle(.plain)
      .font(.ottoDisplay(13))
      .foregroundStyle(.white)
      .padding(.horizontal, 12)
      .frame(height: 36)
      .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
      .overlay(
        RoundedRectangle(cornerRadius: 9)
          .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
      )

      HStack(spacing: 8) {
        Spacer()
        Button("Skip", action: onSkipInline)
          .buttonStyle(.plain)
          .font(.ottoDisplay(12.5).weight(.medium))
          .foregroundStyle(Color.white.opacity(0.8))
          .padding(.horizontal, 14)
          .frame(height: 30)
          .background(Color.white.opacity(0.08), in: Capsule())

        Button("Done") {
          onAnswerInline(inlineAnswerDraft)
        }
        .buttonStyle(.plain)
        .font(.ottoDisplay(12.5).weight(.semibold))
        .foregroundStyle(Color.black)
        .padding(.horizontal, 16)
        .frame(height: 30)
        .background(Color.white.opacity(0.75), in: Capsule())
      }
    }
    .padding(16)
    .background(
      Color.white.opacity(0.06),
      in: RoundedRectangle(cornerRadius: 16, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
    )
  }
}

/// Animated 3-dot thinking pill (violet, mint, rose) shown at bottom-right of a working bot seat.
private struct SideDockThinkingDotsView: View {
  @State private var pulsing = false
  private let colors: [Color] = [
    Color(red: 0.72, green: 0.54, blue: 0.99),
    Color(red: 0.44, green: 0.89, blue: 0.68),
    Color(red: 0.96, green: 0.38, blue: 0.58),
  ]

  var body: some View {
    HStack(spacing: 3) {
      ForEach(0..<3, id: \.self) { index in
        Circle()
          .fill(colors[index])
          .frame(width: 5.5, height: 5.5)
          .scaleEffect(pulsing ? 1.06 : 0.78)
          .opacity(pulsing ? 1.0 : 0.50)
          .animation(
            .easeInOut(duration: 0.55)
              .repeatForever(autoreverses: true)
              .delay(Double(index) * 0.16),
            value: pulsing
          )
      }
    }
    .padding(.horizontal, 5)
    .padding(.vertical, 3.5)
    .background(Color(red: 0.11, green: 0.115, blue: 0.125), in: Capsule())
    .overlay(Capsule().strokeBorder(Color.black, lineWidth: 1.5))
    .onAppear { pulsing = true }
  }
}

/// Dedicated Settings pane for the floating Side Agent Dock and Top Notch Island.
struct AgentDockSettingsView: View {
  @ObservedObject var services: ApplicationServices
  @ObservedObject private var dockState = SideAgentDockController.shared.state
  @AppStorage(SideAgentDockPreferences.enabledKey) private var dockEnabled = true
  @AppStorage(NotchIslandPreferences.enabledKey) private var notchEnabled = true

  var body: some View {
    Form {
      Section {
        Toggle("Show Side Agent Dock", isOn: $dockEnabled)
          .onChange(of: dockEnabled) { _, enabled in
            SideAgentDockController.shared.setEnabled(enabled)
          }
        Text(
          "Keeps your pinned bots on a slim screen-edge dock over every app with live thinking dots, unread badges, and a quick mini-chat drawer."
        )
        .font(.callout)
        .foregroundStyle(.secondary)

        Picker(
          "Screen edge",
          selection: Binding(
            get: { dockState.edge },
            set: { SideAgentDockController.shared.setEdge($0) }
          )
        ) {
          Text("Left").tag(SideDockEdge.left)
          Text("Right").tag(SideDockEdge.right)
        }
        .pickerStyle(.segmented)
        .disabled(!dockEnabled)
      } header: {
        Text("Side Agent Dock")
      }

      Section {
        Toggle("Show Top Notch prompts", isOn: $notchEnabled)
          .onChange(of: notchEnabled) { _, enabled in
            if !enabled { NotchIslandController.shared.teardown() }
          }
        Text("Surfaces quick agent questions and approvals right under your MacBook notch.")
          .font(.callout)
          .foregroundStyle(.secondary)
      } header: {
        Text("Top Notch Island")
      }

      Section("Pinned bots") {
        let profiles = services.agentProfiles.activeProfiles
        if profiles.isEmpty {
          Text("Hire a bot first to pin it to the dock.")
            .font(.callout)
            .foregroundStyle(.secondary)
        } else {
          let pinnedIDs = Set(dockState.seats.map(\.id))
          ForEach(profiles) { profile in
            let appearance = services.botAppearance.appearance(for: profile.id)
            let color = Color(hex: appearance?.colorHex ?? "#7C5CFF") ?? .accentColor
            let accessory = BotFamily.accessory(
              reference: appearance?.avatarRef, name: profile.name, role: profile.role)
            Toggle(
              isOn: Binding(
                get: { pinnedIDs.contains(profile.id) },
                set: { pinned in
                  SideAgentDockController.shared.setPinned(profile.id, pinned: pinned)
                }
              )
            ) {
              HStack(spacing: 10) {
                OttoFace(size: 22, bodyColor: color, showsSparks: false, accessory: accessory)
                VStack(alignment: .leading, spacing: 1) {
                  Text(profile.name)
                  if let title = profile.jobTitle, !title.isEmpty {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                  }
                }
              }
            }
          }
        }
      }
      .disabled(!dockEnabled)
    }
    .formStyle(.grouped)
  }
}
