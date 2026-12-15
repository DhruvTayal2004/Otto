import AppKit
import Combine
import OttoCore
import OttoModels
import OttoRuntime
import OttoServices
import SwiftUI

enum NotchIslandPreferences {
  static let enabledKey = "otto.notchIsland.enabled"
  static let idleVisibleKey = "otto.notchIsland.idleVisible"

  static var isEnabled: Bool {
    if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
    return UserDefaults.standard.bool(forKey: enabledKey)
  }
}

/// Shared non-activating macOS floating panel used by both the Top Notch Island and Side Agent Dock.
/// Uses `[.borderless, .nonactivatingPanel]` so clicking or typing inside the overlay never steals
/// focus from the user's active app or pulls Otto's main window forward.
final class FloatingOverlayPanel: NSPanel {
  var wantsKeyboardFocus = false

  override var canBecomeKey: Bool { wantsKeyboardFocus }
  override var canBecomeMain: Bool { false }

  init(contentRect: NSRect, level: NSWindow.Level, staysVisibleOnHide: Bool = false) {
    super.init(
      contentRect: contentRect,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    self.level = level
    self.isOpaque = false
    self.backgroundColor = .clear
    self.hasShadow = false
    self.isMovable = false
    self.hidesOnDeactivate = false
    self.canHide = !staysVisibleOnHide
    self.isExcludedFromWindowsMenu = true
    self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    self.setAccessibilitySubrole(.floatingWindow)
  }
}

// MARK: - Top-Center Notch Models & Priority Modes

/// Priority-ranked Notch Island modes (lower rawValue = higher priority).
enum NotchIslandModeKind: Int, Comparable, Equatable, Sendable {
  case question = 0
  case approval = 1
  case takeover = 2
  case failed = 3
  case working = 4
  case message = 5
  case idle = 6

  static func < (lhs: Self, rhs: Self) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

struct NotchIslandPromptOption: Identifiable, Equatable {
  let id: Int
  let title: String
  let subtitle: String
}

struct NotchIslandPrompt: Identifiable, Equatable {
  let id: UUID
  let agentName: String
  let colorHex: String
  let accessory: BotFamily.Accessory
  let question: String
  let options: [NotchIslandPromptOption]
  let agentID: UUID?
  let profileID: UUID?

  static func starter(
    agentName: String,
    colorHex: String = "#7C5CFF",
    accessory: BotFamily.Accessory = .none,
    agentID: UUID? = nil,
    profileID: UUID? = nil
  ) -> NotchIslandPrompt {
    NotchIslandPrompt(
      id: UUID(),
      agentName: agentName,
      colorHex: colorHex,
      accessory: accessory,
      question:
        "Ready when you are. Pick a quick start below or tell me what’s on your plate.",
      options: [
        NotchIslandPromptOption(
          id: 1, title: "Unblock a task",
          subtitle: "Walk through a problem and map out the next move."),
        NotchIslandPromptOption(
          id: 2, title: "Research a topic",
          subtitle: "Gather facts, compare options, and cite sources."),
        NotchIslandPromptOption(
          id: 3, title: "Draft something fast",
          subtitle: "Turn rough notes into a clean doc, post, or reply."),
      ],
      agentID: agentID,
      profileID: profileID
    )
  }
}

struct NotchIslandApproval: Identifiable, Equatable {
  let id: UUID
  let agentName: String
  let colorHex: String
  let accessory: BotFamily.Accessory
  let title: String
  let detail: String
  let toolName: String
  let agentID: UUID?
  let profileID: UUID?
  let reviewID: UUID?
  let sourceKey: String?
}

struct NotchIslandTakeover: Identifiable, Equatable {
  let id: UUID
  let agentName: String
  let colorHex: String
  let accessory: BotFamily.Accessory
  let title: String
  let detail: String
  let agentID: UUID?
  let profileID: UUID?
}

struct NotchIslandFailure: Identifiable, Equatable {
  let id: UUID
  let agentName: String
  let colorHex: String
  let accessory: BotFamily.Accessory
  let title: String
  let detail: String
  let agentID: UUID?
  let profileID: UUID?
  let sourceKey: String?
}

struct NotchIslandWorkingAgent: Identifiable, Equatable {
  let id: UUID
  let name: String
  let colorHex: String
  let accessory: BotFamily.Accessory
  let statusText: String?
}

struct NotchIslandMessage: Identifiable, Equatable {
  let id: UUID
  let agentName: String
  let colorHex: String
  let accessory: BotFamily.Accessory
  let title: String
  let body: String
  let source: String?
  let agentID: UUID?
  let profileID: UUID?
  let suggestionID: UUID?
}

enum NotchIslandMode: Equatable {
  case question(NotchIslandPrompt)
  case approval(NotchIslandApproval)
  case takeover(NotchIslandTakeover)
  case failed(NotchIslandFailure)
  case working([NotchIslandWorkingAgent])
  case message(NotchIslandMessage)
  case idle

  var kind: NotchIslandModeKind {
    switch self {
    case .question: return .question
    case .approval: return .approval
    case .takeover: return .takeover
    case .failed: return .failed
    case .working: return .working
    case .message: return .message
    case .idle: return .idle
    }
  }

  var priority: Int { kind.rawValue }

  var isVisible: Bool {
    if case .idle = self { return false }
    return true
  }

  var sourceKey: String? {
    switch self {
    case .question(let p):
      return p.agentID.map { "question:\($0.uuidString)" }
    case .approval(let a):
      return a.sourceKey ?? a.agentID.map { "approval:\($0.uuidString)" }
    case .failed(let f):
      return f.sourceKey ?? f.agentID.map { "failed:\($0.uuidString)" }
    case .takeover, .working, .message, .idle:
      return nil
    }
  }
}

@MainActor
final class NotchIslandState: ObservableObject {
  @Published var activeMode: NotchIslandMode = .idle
  @Published var prompt: NotchIslandPrompt?
  @Published var isExpanded = false
  @Published var workingCount = 0
  @Published var draft = ""
  @Published var isInteractionLocked = false
  @Published var queuedMode: NotchIslandMode?

  private var queuedWantsExpansion = false

  var isLocked: Bool {
    isInteractionLocked || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// Submits a candidate mode respecting priority and the interaction lock.
  /// If the user is actively typing or interacting, incoming updates are queued instead of yanking UI.
  func submitMode(_ candidate: NotchIslandMode, expand: Bool = false, forceReplace: Bool = false) {
    if isLocked && !forceReplace {
      if candidate == .idle { return }
      if let existing = queuedMode {
        if candidate.priority <= existing.priority {
          queuedMode = candidate
          queuedWantsExpansion = expand
        }
      } else {
        queuedMode = candidate
        queuedWantsExpansion = expand
      }
      return
    }

    if candidate == .idle {
      activeMode = .idle
      prompt = nil
      isExpanded = false
      return
    }

    let shouldApply =
      forceReplace
      || candidate.priority < activeMode.priority
      || candidate.kind == activeMode.kind

    guard shouldApply else { return }

    let changedKind = candidate.kind != activeMode.kind
    activeMode = candidate
    if case .question(let p) = candidate {
      prompt = p
    } else {
      prompt = nil
    }
    if expand {
      isExpanded = true
    } else if changedKind && candidate.kind == .working {
      isExpanded = false
    }
  }

  func lockInteraction() {
    isInteractionLocked = true
  }

  func releaseInteractionLock() {
    isInteractionLocked = false
    guard !isLocked, let next = queuedMode else { return }
    let expand = queuedWantsExpansion
    queuedMode = nil
    queuedWantsExpansion = false
    if next.priority <= activeMode.priority || activeMode == .idle {
      submitMode(next, expand: expand, forceReplace: activeMode == .idle)
    }
  }

  func clearActiveMode() {
    activeMode = .idle
    prompt = nil
    draft = ""
    isExpanded = false
    isInteractionLocked = false
    if let next = queuedMode {
      let expand = queuedWantsExpansion
      queuedMode = nil
      queuedWantsExpansion = false
      submitMode(next, expand: expand, forceReplace: true)
    }
  }
}

// MARK: - Top-Center Notch Island Controller

@MainActor
final class NotchIslandController: NSObject {
  static let shared = NotchIslandController()

  let state = NotchIslandState()
  private weak var services: ApplicationServices?
  private var store: CanvasStore?
  private var panel: FloatingOverlayPanel?
  private var host: NSHostingView<NotchIslandContainerView>?
  private var stateCancellable: AnyCancellable?
  private var fleetCancellable: AnyCancellable?
  private var screenObserver: NSObjectProtocol?
  private var proactiveInterruptObserver: NSObjectProtocol?

  /// Tracks fleet source keys the user explicitly dismissed ("Later" / "Dismiss") so they don't re-pop.
  private var dismissedFleetKeys: Set<String> = []
  /// Tracks node IDs that were active in this session so we only surface newly failed runs.
  private var activeNodeIDs: Set<UUID> = []
  /// Tracks whether the currently displayed mode came from the fleet (vs a proactive interrupt).
  private var activeModeIsFromFleet = false
  private var fleetSyncTask: Task<Void, Never>?

  private let expandedWidth: CGFloat = 516
  private let questionHeight: CGFloat = 420
  private let approvalHeight: CGFloat = 290
  private let standardCardHeight: CGFloat = 250
  private let workingExpandedHeight: CGFloat = 240
  private let compactWidth: CGFloat = 260
  private let compactHeight: CGFloat = 38

  func start(services: ApplicationServices, store: CanvasStore) {
    self.services = services
    self.store = store
    guard NotchIslandPreferences.isEnabled else {
      teardown()
      return
    }

    fleetCancellable = services.fleetStore.objectWillChange
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.scheduleFleetSync()
      }

    if proactiveInterruptObserver == nil {
      proactiveInterruptObserver = NotificationCenter.default.addObserver(
        forName: .ottoProactiveInterrupt,
        object: nil,
        queue: .main
      ) { [weak self] notification in
        let payload =
          notification.userInfo?[ProactiveSurfacePayload.userInfoKey] as? ProactiveSurfacePayload
        guard let payload else { return }
        Task { @MainActor in
          self?.handleProactiveInterrupt(payload)
        }
      }
    }

    ensurePanel()
    syncFleetState()
    reposition()
  }

  /// Coalesces rapid fleet bursts (such as space-switch transcript hydration) into one pass.
  private func scheduleFleetSync() {
    guard fleetSyncTask == nil else { return }
    fleetSyncTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(60))
      guard let self, !Task.isCancelled else { return }
      self.fleetSyncTask = nil
      self.syncFleetState()
    }
  }

  func presentPrompt(_ prompt: NotchIslandPrompt) {
    activeModeIsFromFleet = false
    state.draft = ""
    state.submitMode(.question(prompt), expand: true, forceReplace: true)
    ensurePanel()
    reposition()
    panel?.orderFrontRegardless()
    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
  }

  func presentApproval(_ approval: NotchIslandApproval) {
    activeModeIsFromFleet = false
    state.submitMode(.approval(approval), expand: true)
    ensurePanel()
    reposition()
    panel?.orderFrontRegardless()
    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
  }

  func presentTakeover(_ takeover: NotchIslandTakeover) {
    activeModeIsFromFleet = false
    state.submitMode(.takeover(takeover), expand: true)
    ensurePanel()
    reposition()
    panel?.orderFrontRegardless()
    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
  }

  func presentFailure(_ failure: NotchIslandFailure) {
    activeModeIsFromFleet = false
    state.submitMode(.failed(failure), expand: true)
    ensurePanel()
    reposition()
    panel?.orderFrontRegardless()
  }

  func presentMessage(_ message: NotchIslandMessage) {
    activeModeIsFromFleet = false
    state.submitMode(.message(message), expand: true)
    ensurePanel()
    reposition()
    panel?.orderFrontRegardless()
  }

  func collapse() {
    if let key = state.activeMode.sourceKey {
      dismissedFleetKeys.insert(key)
    }
    state.isExpanded = false
    state.releaseInteractionLock()
    panel?.wantsKeyboardFocus = false
    reposition()
  }

  func dismissCurrent() {
    if let key = state.activeMode.sourceKey {
      dismissedFleetKeys.insert(key)
    }
    activeModeIsFromFleet = false
    state.clearActiveMode()
    panel?.wantsKeyboardFocus = false
    syncFleetState()
    reposition()
  }

  func teardown() {
    if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    if let proactiveInterruptObserver {
      NotificationCenter.default.removeObserver(proactiveInterruptObserver)
    }
    screenObserver = nil
    proactiveInterruptObserver = nil
    stateCancellable = nil
    fleetCancellable = nil
    panel?.orderOut(nil)
    panel = nil
    host = nil
  }

  // MARK: - Fleet & Proactive Synchronization

  private func syncFleetState() {
    guard let services else { return }
    let roster = services.botRoster()

    var workingAgents: [NotchIslandWorkingAgent] = []
    var topQuestion: NotchIslandPrompt?
    var topApproval: (approval: NotchIslandApproval, nodeID: UUID)?
    var topFailure: NotchIslandFailure?
    var activeFleetKeys: Set<String> = []

    for entry in roster {
      let profile = entry.profile
      let appearance = entry.appearance ?? services.botAppearance.appearance(for: profile.id)
      let colorHex = appearance?.colorHex ?? "#7C5CFF"
      let accessory = BotFamily.accessory(
        reference: appearance?.avatarRef, name: profile.name, role: profile.role)

      guard let nodeID = entry.nodeID,
        let snapshot = services.fleetStore.snapshot(for: nodeID)
      else {
        // Only treat a bot without a canonical snapshot as working if it has a live
        // isolated ticket execution node genuinely in `.working` or `.starting`.
        let liveTicketSnapshot = services.tickets.all
          .filter { $0.status == .doing && $0.assigneeProfileID == profile.id }
          .compactMap(\.activeExecutionNodeID)
          .compactMap { services.fleetStore.snapshot(for: $0) }
          .first { $0.state == .working || $0.state == .starting }
        if let liveTicketSnapshot {
          let status =
            liveTicketSnapshot.liveText?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
          workingAgents.append(
            NotchIslandWorkingAgent(
              id: profile.id, name: profile.name, colorHex: colorHex,
              accessory: accessory, statusText: status))
        }
        continue
      }

      let runTag = snapshot.runID?.uuidString ?? "no-run"

      switch snapshot.state {
      case .waitingUser:
        activeNodeIDs.insert(nodeID)
        let key = "question:\(nodeID.uuidString):\(runTag)"
        activeFleetKeys.insert(key)
        if !dismissedFleetKeys.contains(key), topQuestion == nil {
          let choice = snapshot.pendingChoice
          let questionText =
            choice?.question.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? snapshot.attentionReason?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "\(profile.name) is waiting for your reply."
          let options: [NotchIslandPromptOption] = (choice?.choices ?? []).enumerated().prefix(3)
            .map { index, title in
              NotchIslandPromptOption(id: index + 1, title: title, subtitle: "")
            }
          topQuestion = NotchIslandPrompt(
            id: nodeID,
            agentName: profile.name,
            colorHex: colorHex,
            accessory: accessory,
            question: questionText,
            options: options,
            agentID: nodeID,
            profileID: profile.id
          )
        }

      case .waitingPermission:
        activeNodeIDs.insert(nodeID)
        let key = "approval:\(nodeID.uuidString):\(runTag)"
        activeFleetKeys.insert(key)
        if !dismissedFleetKeys.contains(key), topApproval == nil {
          let detail =
            snapshot.attentionReason?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "\(profile.name) needs permission to continue."
          let approval = NotchIslandApproval(
            id: nodeID,
            agentName: profile.name,
            colorHex: colorHex,
            accessory: accessory,
            title: "Permission required",
            detail: detail,
            toolName: "",
            agentID: nodeID,
            profileID: profile.id,
            reviewID: nil,
            sourceKey: key
          )
          topApproval = (approval, nodeID)
        }

      case .failed:
        let key = "failed:\(nodeID.uuidString):\(runTag)"
        activeFleetKeys.insert(key)
        if activeNodeIDs.remove(nodeID) != nil || !dismissedFleetKeys.contains(key) {
          if !dismissedFleetKeys.contains(key), topFailure == nil,
            snapshot.completedAt.map({ Date().timeIntervalSince($0) < 120 }) ?? true
          {
            let detail =
              snapshot.attentionReason?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
              ?? snapshot.result?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
              ?? "The run ended with an error."
            topFailure = NotchIslandFailure(
              id: nodeID,
              agentName: profile.name,
              colorHex: colorHex,
              accessory: accessory,
              title: "Run failed",
              detail: detail,
              agentID: nodeID,
              profileID: profile.id,
              sourceKey: key
            )
          }
        }

      case .working, .starting:
        activeNodeIDs.insert(nodeID)
        let status =
          snapshot.liveText?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        workingAgents.append(
          NotchIslandWorkingAgent(
            id: profile.id,
            name: profile.name,
            colorHex: colorHex,
            accessory: accessory,
            statusText: status
          )
        )

      default:
        activeNodeIDs.remove(nodeID)
      }
    }

    // Prune dismissed keys that are no longer active so future runs can surface again.
    dismissedFleetKeys = dismissedFleetKeys.intersection(activeFleetKeys)
    state.workingCount = workingAgents.count

    // Pick highest-priority fleet candidate.
    let candidate: NotchIslandMode
    let shouldExpand: Bool
    if let q = topQuestion {
      candidate = .question(q)
      shouldExpand = state.activeMode.kind != .question || state.isExpanded
    } else if let a = topApproval {
      candidate = .approval(a.approval)
      shouldExpand = state.activeMode.kind != .approval || state.isExpanded
      enrichApprovalMetadata(nodeID: a.nodeID, base: a.approval)
    } else if let f = topFailure {
      candidate = .failed(f)
      shouldExpand = state.activeMode.kind != .failed || state.isExpanded
    } else {
      // Passive working status lives on the Side Agent Dock; keep the top notch hidden unless
      // an agent actually needs the user (question, approval, takeover, failure, or message).
      candidate = .idle
      shouldExpand = false
    }

    // Never leave a stale `.working` pill stuck once every agent has stopped, even if
    // the user previously expanded the working card or `activeModeIsFromFleet` drifted.
    if candidate == .idle && state.activeMode.kind == .working {
      activeModeIsFromFleet = false
      state.isExpanded = false
      state.isInteractionLocked = false
      state.submitMode(.idle, forceReplace: true)
      panel?.orderOut(nil)
      reposition()
      return
    }

    // If the currently displayed mode is from the fleet and its condition cleared, replace it.
    if activeModeIsFromFleet && candidate.priority > state.activeMode.priority {
      if !state.isLocked || state.activeMode.kind == .working {
        activeModeIsFromFleet = candidate != .idle
        state.submitMode(candidate, expand: shouldExpand, forceReplace: true)
        if candidate == .idle { panel?.orderOut(nil) }
        reposition()
      }
      return
    }

    if candidate != .idle {
      let previousMode = state.activeMode
      state.submitMode(candidate, expand: shouldExpand)
      if state.activeMode == candidate {
        activeModeIsFromFleet = true
        if state.activeMode != previousMode {
          ensurePanel()
          reposition()
        }
      }
    } else if activeModeIsFromFleet && !state.isLocked {
      activeModeIsFromFleet = false
      state.submitMode(.idle, forceReplace: true)
      panel?.orderOut(nil)
      reposition()
    }
  }

  private func enrichApprovalMetadata(nodeID: UUID, base: NotchIslandApproval) {
    guard let services else { return }
    Task { [weak self] in
      guard let pending = await services.supervisor.pendingPermission(agentID: nodeID) else {
        return
      }
      await MainActor.run {
        guard let self, case .approval(let current) = self.state.activeMode,
          current.agentID == nodeID
        else { return }
        let enriched = NotchIslandApproval(
          id: current.id,
          agentName: current.agentName,
          colorHex: current.colorHex,
          accessory: current.accessory,
          title: pending.toolName.isEmpty ? current.title : pending.toolName,
          detail: pending.reason.isEmpty ? current.detail : pending.reason,
          toolName: pending.toolName,
          agentID: current.agentID,
          profileID: current.profileID,
          reviewID: current.reviewID,
          sourceKey: current.sourceKey
        )
        if enriched != current {
          self.state.activeMode = .approval(enriched)
        }
      }
    }
  }

  private func handleProactiveInterrupt(_ payload: ProactiveSurfacePayload) {
    guard NotchIslandPreferences.isEnabled else { return }
    let resolved = resolveAgentVisuals(
      profileID: payload.profileID, fallbackName: payload.agentName)

    if let reviewID = payload.reviewID {
      let approval = NotchIslandApproval(
        id: payload.id,
        agentName: resolved.name,
        colorHex: resolved.colorHex,
        accessory: resolved.accessory,
        title: payload.title,
        detail: payload.summary,
        toolName: payload.source,
        agentID: nil,
        profileID: payload.profileID,
        reviewID: reviewID,
        sourceKey: "proactive:\(payload.id.uuidString)"
      )
      presentApproval(approval)
    } else {
      let message = NotchIslandMessage(
        id: payload.id,
        agentName: resolved.name,
        colorHex: resolved.colorHex,
        accessory: resolved.accessory,
        title: payload.title,
        body: payload.summary,
        source: payload.source,
        agentID: nil,
        profileID: payload.profileID,
        suggestionID: payload.suggestionID
      )
      presentMessage(message)
    }
  }

  private func resolveAgentVisuals(
    profileID: UUID?, fallbackName: String?
  ) -> (name: String, colorHex: String, accessory: BotFamily.Accessory) {
    if let services, let profileID,
      let profile = services.agentProfiles.profile(id: profileID)
    {
      let appearance = services.botAppearance.appearance(for: profile.id)
      let colorHex = appearance?.colorHex ?? "#7C5CFF"
      let accessory = BotFamily.accessory(
        reference: appearance?.avatarRef, name: profile.name, role: profile.role)
      return (profile.name, colorHex, accessory)
    }
    return (fallbackName ?? "Otto", "#7C5CFF", .none)
  }

  // MARK: - Panel Lifecycle & Layout

  private func ensurePanel() {
    guard panel == nil else { return }
    let frame = targetFrame()
    let panel = FloatingOverlayPanel(contentRect: frame, level: .statusBar)
    let root = NotchIslandContainerView(
      state: state,
      onRequestKeyboard: { [weak self, weak panel] in
        self?.state.lockInteraction()
        panel?.wantsKeyboardFocus = true
        panel?.makeKey()
      },
      onHoverCard: { [weak self] hovering in
        guard let self else { return }
        if hovering {
          self.state.lockInteraction()
        } else {
          self.state.releaseInteractionLock()
        }
      },
      onSelectOption: { [weak self] text in
        self?.submitAnswer(text)
      },
      onSubmitDraft: { [weak self] text in
        self?.submitAnswer(text)
      },
      onApprove: { [weak self] in
        self?.resolveApproval(approved: true)
      },
      onDecline: { [weak self] in
        self?.resolveApproval(approved: false)
      },
      onLater: { [weak self] in
        self?.collapse()
      },
      onDismiss: { [weak self] in
        self?.dismissCurrent()
      },
      onOpenInOtto: { [weak self] in
        self?.openInMainWindow()
      }
    )
    let host = NSHostingView(rootView: root)
    host.frame = NSRect(origin: .zero, size: frame.size)
    host.autoresizingMask = [.width, .height]
    panel.contentView = host
    self.panel = panel
    self.host = host

    stateCancellable = state.objectWillChange
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        DispatchQueue.main.async { self?.reposition() }
      }

    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.reposition() }
    }

    if state.activeMode.isVisible || state.prompt != nil {
      panel.orderFrontRegardless()
    }
  }

  private func targetFrame() -> NSRect {
    let screen = NSScreen.main ?? NSScreen.screens.first
    let bounds = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let notchTop = screen?.safeAreaInsets.top ?? 0

    let width: CGFloat
    let height: CGFloat
    if state.isExpanded {
      width = expandedWidth
      switch state.activeMode {
      case .question:
        height = questionHeight
      case .approval:
        height = approvalHeight
      case .working:
        height = workingExpandedHeight
      case .takeover, .failed, .message:
        height = standardCardHeight
      case .idle:
        height = max(compactHeight, notchTop + 6)
      }
    } else {
      width = compactWidth
      height = max(compactHeight, notchTop + 6)
    }

    let x = bounds.midX - width / 2
    let y = bounds.maxY - height - (state.isExpanded ? 6 : 0)
    return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
  }

  private func reposition() {
    guard let panel else { return }
    let show = state.activeMode.isVisible || state.prompt != nil
    if !show {
      panel.orderOut(nil)
      return
    }
    let frame = targetFrame()
    panel.setFrame(frame, display: true, animate: true)
    panel.orderFrontRegardless()
  }

  // MARK: - Actions

  private func submitAnswer(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let prompt = state.prompt else { return }
    activeModeIsFromFleet = false
    state.clearActiveMode()
    panel?.wantsKeyboardFocus = false
    reposition()

    guard let services else { return }
    Task {
      if let agentID = prompt.agentID {
        try? await services.sendPrompt(agentID: agentID, prompt: trimmed)
      } else if let profileID = prompt.profileID,
        let profile = services.agentProfiles.profile(id: profileID)
      {
        if let nodeID = try? await services.openBotChannel(profile, at: WorldPoint(x: 0, y: 0)) {
          try? await services.sendPrompt(agentID: nodeID, prompt: trimmed)
        }
      }
    }
  }

  private func resolveApproval(approved: Bool) {
    guard case .approval(let approval) = state.activeMode else { return }
    if let key = approval.sourceKey {
      dismissedFleetKeys.insert(key)
    }
    activeModeIsFromFleet = false
    state.clearActiveMode()
    panel?.wantsKeyboardFocus = false
    reposition()

    guard let services else { return }
    Task {
      if let agentID = approval.agentID {
        try? await services.supervisor.resolvePermission(agentID: agentID, approved: approved)
        services.acknowledgeAttention(nodeID: agentID)
      } else if let reviewID = approval.reviewID {
        if approved {
          try? await services.approveReview(id: reviewID)
        } else {
          try? services.rejectReview(id: reviewID)
        }
      }
    }
  }

  private func openInMainWindow() {
    state.isExpanded = false
    state.releaseInteractionLock()
    panel?.wantsKeyboardFocus = false
    reposition()
    NSApp.activate(ignoringOtherApps: true)
    NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
  }
}

// MARK: - Top-Center Notch Views

struct NotchIslandContainerView: View {
  @ObservedObject var state: NotchIslandState
  let onRequestKeyboard: () -> Void
  var onHoverCard: (Bool) -> Void = { _ in }
  let onSelectOption: (String) -> Void
  let onSubmitDraft: (String) -> Void
  var onApprove: () -> Void = {}
  var onDecline: () -> Void = {}
  let onLater: () -> Void
  var onDismiss: () -> Void = {}
  let onOpenInOtto: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      if state.isExpanded {
        expandedCardView
          .onHover { hovering in
            onHoverCard(hovering)
          }
      } else {
        compactPillView
      }
      Spacer(minLength: 0)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .preferredColorScheme(.dark)
  }

  @ViewBuilder
  private var expandedCardView: some View {
    switch state.activeMode {
    case .question(let prompt):
      NotchIslandPromptCardView(
        prompt: prompt,
        draft: $state.draft,
        onRequestKeyboard: onRequestKeyboard,
        onSelectOption: onSelectOption,
        onSubmitDraft: onSubmitDraft,
        onLater: onLater,
        onOpenInOtto: onOpenInOtto
      )
    case .approval(let approval):
      NotchIslandApprovalCardView(
        approval: approval,
        onApprove: onApprove,
        onDecline: onDecline,
        onOpenInOtto: onOpenInOtto
      )
    case .takeover(let takeover):
      NotchIslandTakeoverCardView(
        takeover: takeover,
        onDismiss: onDismiss,
        onOpenInOtto: onOpenInOtto
      )
    case .failed(let failure):
      NotchIslandFailedCardView(
        failure: failure,
        onDismiss: onDismiss,
        onOpenInOtto: onOpenInOtto
      )
    case .working(let agents):
      NotchIslandWorkingCardView(
        agents: agents,
        onCollapse: onLater,
        onOpenInOtto: onOpenInOtto
      )
    case .message(let message):
      NotchIslandMessageCardView(
        message: message,
        onDismiss: onDismiss,
        onOpenInOtto: onOpenInOtto
      )
    case .idle:
      if let prompt = state.prompt {
        NotchIslandPromptCardView(
          prompt: prompt,
          draft: $state.draft,
          onRequestKeyboard: onRequestKeyboard,
          onSelectOption: onSelectOption,
          onSubmitDraft: onSubmitDraft,
          onLater: onLater,
          onOpenInOtto: onOpenInOtto
        )
      }
    }
  }

  @ViewBuilder
  private var compactPillView: some View {
    switch state.activeMode {
    case .question(let prompt):
      compactStatusPill(
        colorHex: prompt.colorHex,
        accessory: prompt.accessory,
        label: "\(prompt.agentName) asks",
        accent: Color(red: 0.96, green: 0.56, blue: 0.08),
        pulsing: false
      )
      .onTapGesture { state.isExpanded = true }

    case .approval(let approval):
      compactStatusPill(
        colorHex: approval.colorHex,
        accessory: approval.accessory,
        label: "\(approval.agentName) · Approve?",
        accent: Color(red: 0.98, green: 0.64, blue: 0.14),
        pulsing: false
      )
      .onTapGesture { state.isExpanded = true }

    case .takeover(let takeover):
      compactStatusPill(
        colorHex: takeover.colorHex,
        accessory: takeover.accessory,
        label: "\(takeover.agentName) · Take over",
        accent: Color(red: 0.68, green: 0.48, blue: 1.0),
        pulsing: false
      )
      .onTapGesture { state.isExpanded = true }

    case .failed(let failure):
      compactStatusPill(
        colorHex: failure.colorHex,
        accessory: failure.accessory,
        label: "\(failure.agentName) failed",
        accent: Color(red: 0.95, green: 0.32, blue: 0.36),
        pulsing: false
      )
      .onTapGesture { state.isExpanded = true }

    case .working(let agents):
      if let primary = agents.first {
        NotchIslandWorkingPillView(primary: primary, totalCount: agents.count)
          .onTapGesture { state.isExpanded = true }
      }

    case .message(let message):
      compactStatusPill(
        colorHex: message.colorHex,
        accessory: message.accessory,
        label: message.title,
        accent: Color(red: 0.36, green: 0.85, blue: 0.78),
        pulsing: false
      )
      .onTapGesture { state.isExpanded = true }

    case .idle:
      if let prompt = state.prompt {
        compactStatusPill(
          colorHex: prompt.colorHex,
          accessory: prompt.accessory,
          label: "\(prompt.agentName) asks",
          accent: Color(red: 0.96, green: 0.56, blue: 0.08),
          pulsing: false
        )
        .onTapGesture { state.isExpanded = true }
      }
    }
  }

  private func compactStatusPill(
    colorHex: String,
    accessory: BotFamily.Accessory,
    label: String,
    accent: Color,
    pulsing: Bool
  ) -> some View {
    HStack(spacing: 8) {
      OttoFace(
        size: 18,
        bodyColor: Color(hex: colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
        showsSparks: false,
        accessory: accessory
      )
      Text(label)
        .font(.ottoDisplay(12).weight(.semibold))
        .foregroundStyle(.white)
        .lineLimit(1)
      Circle()
        .fill(accent)
        .frame(width: 7, height: 7)
        .opacity(pulsing ? 0.85 : 1.0)
    }
    .padding(.horizontal, 14)
    .frame(height: 32)
    .background(Color.black, in: Capsule())
    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
  }
}

/// Compact working pill with live bot OttoFace + animated pulsing dots.
private struct NotchIslandWorkingPillView: View {
  let primary: NotchIslandWorkingAgent
  let totalCount: Int

  var body: some View {
    HStack(spacing: 8) {
      OttoFace(
        size: 18,
        bodyColor: Color(hex: primary.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
        showsSparks: false,
        accessory: primary.accessory
      )
      Text(
        totalCount > 1 ? "\(primary.name) +\(totalCount - 1) working" : "\(primary.name) working"
      )
      .font(.ottoDisplay(12).weight(.semibold))
      .foregroundStyle(.white)
      .lineLimit(1)
      NotchPulsingDotsView()
    }
    .padding(.horizontal, 14)
    .frame(height: 32)
    .background(Color.black, in: Capsule())
    .overlay(Capsule().strokeBorder(Color.white.opacity(0.13), lineWidth: 1))
    .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
  }
}

private struct NotchPulsingDotsView: View {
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
          .frame(width: 5, height: 5)
          .scaleEffect(pulsing ? 1.05 : 0.75)
          .opacity(pulsing ? 1.0 : 0.45)
          .animation(
            .easeInOut(duration: 0.55)
              .repeatForever(autoreverses: true)
              .delay(Double(index) * 0.16),
            value: pulsing
          )
      }
    }
    .onAppear { pulsing = true }
  }
}

/// Expanded working overview card when user clicks the compact working pill.
private struct NotchIslandWorkingCardView: View {
  let agents: [NotchIslandWorkingAgent]
  let onCollapse: () -> Void
  let onOpenInOtto: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(agents.count == 1 ? "Active agent" : "\(agents.count) active agents")
          .font(.ottoDisplay(13).weight(.semibold))
          .foregroundStyle(.white)
        Spacer()
        NotchPulsingDotsView()
      }

      VStack(spacing: 8) {
        ForEach(agents.prefix(3)) { agent in
          HStack(spacing: 10) {
            OttoFace(
              size: 24,
              bodyColor: Color(hex: agent.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
              showsSparks: false,
              accessory: agent.accessory
            )
            VStack(alignment: .leading, spacing: 1) {
              Text(agent.name)
                .font(.ottoDisplay(13).weight(.semibold))
                .foregroundStyle(.white)
              if let status = agent.statusText {
                Text(status)
                  .font(.ottoDisplay(11.5))
                  .foregroundStyle(Color.white.opacity(0.58))
                  .lineLimit(1)
              }
            }
            Spacer(minLength: 4)
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 7)
          .background(
            Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
      }

      HStack(spacing: 14) {
        Spacer()
        Button("Collapse", action: onCollapse)
          .buttonStyle(.plain)
          .font(.ottoDisplay(12.5).weight(.medium))
          .foregroundStyle(Color.white.opacity(0.6))

        Button("Open in Otto", action: onOpenInOtto)
          .buttonStyle(.plain)
          .font(.ottoDisplay(12.5).weight(.semibold))
          .foregroundStyle(Color.black)
          .padding(.horizontal, 14)
          .frame(height: 30)
          .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 16)
    .frame(width: 452)
    .background(Color.black, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    .preferredColorScheme(.dark)
  }
}

/// Crisp dark Approval Card with Approve / Decline / Open in Otto.
struct NotchIslandApprovalCardView: View {
  let approval: NotchIslandApproval
  var onApprove: () -> Void = {}
  var onDecline: () -> Void = {}
  var onOpenInOtto: () -> Void = {}

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 12) {
        OttoFace(
          size: 32,
          bodyColor: Color(hex: approval.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
          showsSparks: false,
          accessory: approval.accessory
        )
        .padding(.top, 2)

        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Text(approval.agentName)
              .font(.ottoDisplay(13.5).weight(.semibold))
              .foregroundStyle(.white)
            Text("needs approval")
              .font(.ottoDisplay(13.5))
              .foregroundStyle(Color(red: 0.98, green: 0.68, blue: 0.24))
            Spacer(minLength: 4)
            if !approval.toolName.isEmpty {
              Text(approval.toolName)
                .font(.ottoDisplay(11).weight(.medium))
                .foregroundStyle(Color.white.opacity(0.75))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.08), in: Capsule())
            }
          }

          Text(approval.title)
            .font(.ottoDisplay(13.5).weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(2)

          Text(approval.detail)
            .font(.ottoDisplay(12.5))
            .foregroundStyle(Color.white.opacity(0.76))
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(2)
        }
      }

      HStack(spacing: 10) {
        Button("Open in Otto", action: onOpenInOtto)
          .buttonStyle(.plain)
          .font(.ottoDisplay(12.5).weight(.medium))
          .foregroundStyle(Color.white.opacity(0.62))

        Spacer()

        Button("Decline", action: onDecline)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.medium))
          .foregroundStyle(Color.white.opacity(0.85))
          .padding(.horizontal, 14)
          .frame(height: 32)
          .background(
            Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous)
          )
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
          )

        Button("Approve", action: onApprove)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.semibold))
          .foregroundStyle(Color.black)
          .padding(.horizontal, 16)
          .frame(height: 32)
          .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
      .padding(.top, 2)
    }
    .padding(.horizontal, 20)
    .padding(.top, 18)
    .padding(.bottom, 16)
    .frame(width: 452)
    .background(Color.black, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(Color(red: 0.98, green: 0.64, blue: 0.14).opacity(0.28), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    .preferredColorScheme(.dark)
  }
}

/// Crisp dark Takeover Card.
private struct NotchIslandTakeoverCardView: View {
  let takeover: NotchIslandTakeover
  let onDismiss: () -> Void
  let onOpenInOtto: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 12) {
        OttoFace(
          size: 32,
          bodyColor: Color(hex: takeover.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
          showsSparks: false,
          accessory: takeover.accessory
        )
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Text(takeover.agentName)
              .font(.ottoDisplay(13.5).weight(.semibold))
              .foregroundStyle(.white)
            Text("requested takeover")
              .font(.ottoDisplay(13.5))
              .foregroundStyle(Color(red: 0.72, green: 0.56, blue: 1.0))
          }
          Text(takeover.title)
            .font(.ottoDisplay(13).weight(.semibold))
            .foregroundStyle(.white)
          Text(takeover.detail)
            .font(.ottoDisplay(12.5))
            .foregroundStyle(Color.white.opacity(0.76))
            .lineLimit(3)
        }
      }

      HStack(spacing: 14) {
        Spacer()
        Button("Dismiss", action: onDismiss)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.medium))
          .foregroundStyle(Color.white.opacity(0.6))

        Button("Take Over in Otto", action: onOpenInOtto)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.semibold))
          .foregroundStyle(Color.black)
          .padding(.horizontal, 16)
          .frame(height: 32)
          .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 16)
    .frame(width: 452)
    .background(Color.black, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(Color(red: 0.68, green: 0.48, blue: 1.0).opacity(0.3), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    .preferredColorScheme(.dark)
  }
}

/// Crisp dark Failure Card.
private struct NotchIslandFailedCardView: View {
  let failure: NotchIslandFailure
  let onDismiss: () -> Void
  let onOpenInOtto: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 12) {
        OttoFace(
          size: 32,
          bodyColor: Color(hex: failure.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
          showsSparks: false,
          accessory: failure.accessory
        )
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Text(failure.agentName)
              .font(.ottoDisplay(13.5).weight(.semibold))
              .foregroundStyle(.white)
            Text(failure.title)
              .font(.ottoDisplay(13.5))
              .foregroundStyle(Color(red: 0.98, green: 0.42, blue: 0.45))
          }
          Text(failure.detail)
            .font(.ottoDisplay(12.5))
            .foregroundStyle(Color.white.opacity(0.78))
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      HStack(spacing: 14) {
        Spacer()
        Button("Dismiss", action: onDismiss)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.medium))
          .foregroundStyle(Color.white.opacity(0.6))

        Button("Open in Otto", action: onOpenInOtto)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.semibold))
          .foregroundStyle(Color.black)
          .padding(.horizontal, 16)
          .frame(height: 32)
          .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 16)
    .frame(width: 452)
    .background(Color.black, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(Color(red: 0.95, green: 0.32, blue: 0.36).opacity(0.32), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    .preferredColorScheme(.dark)
  }
}

/// Crisp dark Proactive / Agent Message Card.
private struct NotchIslandMessageCardView: View {
  let message: NotchIslandMessage
  let onDismiss: () -> Void
  let onOpenInOtto: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 12) {
        OttoFace(
          size: 32,
          bodyColor: Color(hex: message.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
          showsSparks: false,
          accessory: message.accessory
        )
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Text(message.agentName)
              .font(.ottoDisplay(13.5).weight(.semibold))
              .foregroundStyle(.white)
            if let source = message.source, !source.isEmpty {
              Text(source)
                .font(.ottoDisplay(11).weight(.medium))
                .foregroundStyle(Color(red: 0.48, green: 0.85, blue: 0.88))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color(red: 0.14, green: 0.34, blue: 0.38).opacity(0.45), in: Capsule())
            }
          }
          Text(message.title)
            .font(.ottoDisplay(13.5).weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(2)
          Text(message.body)
            .font(.ottoDisplay(12.5))
            .foregroundStyle(Color.white.opacity(0.78))
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(2)
        }
      }

      HStack(spacing: 14) {
        Spacer()
        Button("Dismiss", action: onDismiss)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.medium))
          .foregroundStyle(Color.white.opacity(0.6))

        Button("Open in Otto", action: onOpenInOtto)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.semibold))
          .foregroundStyle(Color.black)
          .padding(.horizontal, 16)
          .frame(height: 32)
          .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 16)
    .frame(width: 452)
    .background(Color.black, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    .preferredColorScheme(.dark)
  }
}

/// Pixel-faithful Top-Center Notch Agent Prompt card (numbered 1/2/3 teal-tinted rows,
/// inline free-text answer field, Later, and Answer in Otto).
struct NotchIslandPromptCardView: View {
  let prompt: NotchIslandPrompt
  @Binding var draft: String
  var onRequestKeyboard: () -> Void = {}
  var onSelectOption: (String) -> Void = { _ in }
  var onSubmitDraft: (String) -> Void = { _ in }
  var onLater: () -> Void = {}
  var onOpenInOtto: () -> Void = {}

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 12) {
        OttoFace(
          size: 32,
          bodyColor: Color(hex: prompt.colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
          showsSparks: false,
          accessory: prompt.accessory
        )
        .padding(.top, 2)

        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 5) {
            Text(prompt.agentName)
              .font(.ottoDisplay(13.5).weight(.semibold))
              .foregroundStyle(.white)
            Text("asks")
              .font(.ottoDisplay(13.5))
              .foregroundStyle(Color.white.opacity(0.65))
          }
          Text(prompt.question)
            .font(.ottoDisplay(13))
            .foregroundStyle(Color.white.opacity(0.86))
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(2)
        }
      }

      if !prompt.options.isEmpty {
        VStack(spacing: 7) {
          ForEach(prompt.options.prefix(3)) { option in
            Button {
              onSelectOption(option.title)
            } label: {
              HStack(spacing: 12) {
                Text("\(option.id)")
                  .font(.ottoDisplay(12).weight(.semibold))
                  .foregroundStyle(Color(red: 0.48, green: 0.85, blue: 0.88))
                  .frame(width: 24, height: 24)
                  .background(
                    Color(red: 0.14, green: 0.34, blue: 0.38).opacity(0.65),
                    in: RoundedRectangle(cornerRadius: 6)
                  )

                VStack(alignment: .leading, spacing: 2) {
                  Text(option.title)
                    .font(.ottoDisplay(13).weight(.semibold))
                    .foregroundStyle(.white)
                  if !option.subtitle.isEmpty {
                    Text(option.subtitle)
                      .font(.ottoDisplay(12))
                      .foregroundStyle(Color.white.opacity(0.54))
                      .lineLimit(1)
                  }
                }
                Spacer(minLength: 4)
              }
              .padding(.horizontal, 12)
              .padding(.vertical, 9)
              .background(
                Color(red: 0.055, green: 0.13, blue: 0.155),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                  .strokeBorder(
                    Color(red: 0.16, green: 0.34, blue: 0.39).opacity(0.45), lineWidth: 1)
              )
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
      }

      // Inline free-text answer bar
      HStack(spacing: 8) {
        TextField(
          "",
          text: $draft,
          prompt: Text("Type a quick reply…").foregroundStyle(Color.white.opacity(0.44))
        )
        .textFieldStyle(.plain)
        .font(.ottoDisplay(13))
        .foregroundStyle(.white)
        .onTapGesture { onRequestKeyboard() }
        .onSubmit {
          if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onSubmitDraft(draft)
          }
        }

        Button {
          onSubmitDraft(draft)
        } label: {
          Image(systemName: "arrow.up")
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(Color.black.opacity(0.85))
            .frame(width: 24, height: 24)
            .background(
              draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? Color.white.opacity(0.32) : Color.white.opacity(0.95),
              in: Circle()
            )
        }
        .buttonStyle(.plain)
        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
      .padding(.leading, 14)
      .padding(.trailing, 7)
      .frame(height: 36)
      .background(Color.white.opacity(0.05), in: Capsule())
      .overlay(Capsule().strokeBorder(Color.white.opacity(0.11), lineWidth: 1))

      // Footer actions
      HStack(spacing: 14) {
        Spacer()
        Button("Later", action: onLater)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.medium))
          .foregroundStyle(Color.white.opacity(0.6))

        Button("Open in Otto", action: onOpenInOtto)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.semibold))
          .foregroundStyle(Color.black)
          .padding(.horizontal, 16)
          .frame(height: 32)
          .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
      .padding(.top, 2)
    }
    .padding(.horizontal, 20)
    .padding(.top, 18)
    .padding(.bottom, 16)
    .frame(width: 452)
    .background(Color.black, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    .preferredColorScheme(.dark)
  }
}

extension String {
  fileprivate var nilIfEmpty: String? {
    isEmpty ? nil : self
  }
}
