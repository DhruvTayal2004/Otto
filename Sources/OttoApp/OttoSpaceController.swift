import AppKit
import Combine
import OttoCore
import OttoModels
import OttoObservability
import OttoPersistence
import OttoServices
import OttoTools
import SwiftUI

private struct SpaceVisibleKey: EnvironmentKey {
  static let defaultValue = true
}
private struct SwitchSpaceKey: EnvironmentKey {
  static let defaultValue: @MainActor (OttoProfile) async throws -> Void = { _ in
    throw OttoProfileRegistry.RegistryError.unavailable("Space switching is not ready.")
  }
}
/// Delete and re-point actions for spaces. They go through the controller so a space that is
/// open in the background is closed before its data or folder changes.
struct OttoSpaceManagement {
  var delete: @MainActor (OttoProfile, Bool) async throws -> OttoProfileRegistry.DeletionReport
  var relocate: @MainActor (OttoProfile, URL) async throws -> OttoProfile

  static let unavailable = OttoSpaceManagement(
    delete: { _, _ in
      throw OttoProfileRegistry.RegistryError.unavailable("Space management is not ready.")
    },
    relocate: { _, _ in
      throw OttoProfileRegistry.RegistryError.unavailable("Space management is not ready.")
    })
}
private struct SpaceManagementKey: EnvironmentKey {
  static let defaultValue = OttoSpaceManagement.unavailable
}
extension EnvironmentValues {
  var ottoSpaceManagement: OttoSpaceManagement {
    get { self[SpaceManagementKey.self] }
    set { self[SpaceManagementKey.self] = newValue }
  }
  var ottoSpaceVisible: Bool {
    get { self[SpaceVisibleKey.self] }
    set { self[SpaceVisibleKey.self] = newValue }
  }
  var ottoSwitchSpace: @MainActor (OttoProfile) async throws -> Void {
    get { self[SwitchSpaceKey.self] }
    set { self[SwitchSpaceKey.self] = newValue }
  }
}

/// Strong ownership lasts until the app quits, independent of which view is on screen.
@MainActor
final class OttoSpaceRuntime: Identifiable {
  let id: String
  let store: CanvasStore
  let services: ApplicationServices
  let voice: VoiceController
  let uiState = WorkspaceUIState()
  private var startup: Task<Void, Never>?

  init(store: CanvasStore, services: ApplicationServices, voice: VoiceController) {
    id = URL(fileURLWithPath: services.defaultWorkspacePath).standardizedFileURL.path
    self.store = store
    self.services = services
    self.voice = voice
  }

  func start() {
    guard startup == nil else { return }
    // A view's .task is cancelled when it leaves the hierarchy; runtime startup must survive it.
    startup = Task { @MainActor in
      if store.isAwaitingRestore { await store.restore() }
      await BrowserRendererPool.configure(store: store, runtime: services.browserRuntime)
      await services.start()
      // Watchers poll once a minute and the Mac's sleep/wake drives "Welcome back".
      services.startProactiveBackground()
      services.websiteAccounts.onOpenLogin = { [weak services = services] id in
        guard let services else { return }
        PrivateWebsiteLoginWindows.shared.open(id, service: services.websiteAccounts)
      }
      services.messaging.start()
    }
  }

  func ready() async { await startup?.value }
}

@MainActor
final class OttoSpaceController: ObservableObject {
  @Published private(set) var active: OttoSpaceRuntime
  @Published private(set) var opened: [OttoSpaceRuntime]
  private let registry: OttoProfileRegistry?
  private let observability: ObservabilityStore?
  private let presentationEnabled: Bool
  private var presentation: Task<Void, Never>?
  private var isSwitching = false
  private var recentProfileIDs: [UUID] = []

  var switcherProfiles: [OttoProfile] {
    let profiles = registry?.profiles ?? []
    let current = registry?.profile(workspacePath: active.id)?.id
    let ids = [current].compactMap { $0 } + recentProfileIDs.filter { $0 != current }
    return ids.compactMap { id in profiles.first { $0.id == id } }
      + profiles.filter { !ids.contains($0.id) }
  }

  init(
    initial: OttoSpaceRuntime, registry: OttoProfileRegistry?,
    observability: ObservabilityStore? = nil,
    presentationEnabled: Bool = true
  ) {
    active = initial
    opened = [initial]
    self.registry = registry
    self.observability = observability
    self.presentationEnabled = presentationEnabled
    CompletionNotifications.shared.onOpenConversation = { [weak self] nodeID in
      guard let self,
        let owner = opened.first(where: {
          $0.store.snapshot.canvases.contains { $0.nodes.contains { $0.id == nodeID } }
        })
      else { return }
      Task { @MainActor in
        if let profile = registry?.profile(workspacePath: owner.id) {
          do { try await switchTo(profile) } catch { return }
        }
        await Task.yield()
        NotificationCenter.default.post(name: .ottoOpenCompletedConversation, object: nodeID)
      }
    }
  }

  func startActive() {
    active.start()
    if presentationEnabled {
      // profile.switch from voice or an agent goes through the same path as the space menu.
      ApplicationServices.spaceSwitchHandler = { [weak self] profile in
        try await self?.switchTo(profile)
      }
      ScreenPresenceIndicatorController.shared.start(spaces: self)
    }
    presentActive(previous: nil)
  }

  func switchTo(_ profile: OttoProfile) async throws {
    guard !isSwitching else {
      throw OttoProfileRegistry.RegistryError.unavailable(
        "Another space is opening. Try again in a moment.")
    }
    isSwitching = true
    defer { isSwitching = false }
    guard let registry, let target = registry.profile(id: profile.id) else {
      throw OttoProfileRegistry.RegistryError.unknownProfile
    }
    let key = URL(fileURLWithPath: target.workspacePath).standardizedFileURL.path
    guard key != active.id else { return }
    // Construct/open the destination before touching the current space. A failed database open
    // leaves both the running agents and the visible space alone.
    let runtime: OttoSpaceRuntime
    if let existing = opened.first(where: { $0.id == key }) {
      runtime = existing
    } else {
      runtime = try await makeRuntime(profile: target, registry: registry)
    }
    let previousProfileID = registry.profile(workspacePath: active.id)?.id
    try registry.setActive(target.id)
    if let previousProfileID {
      recentProfileIDs.removeAll { $0 == previousProfileID }
      recentProfileIDs.insert(previousProfileID, at: 0)
    }
    let previous = active
    if !opened.contains(where: { $0.id == key }) { opened.append(runtime) }
    NSApp?.keyWindow?.makeFirstResponder(nil)
    active = runtime
    // Yield one main-actor turn so SwiftUI paints the newly selected space before background
    // services, watchers, and floating overlays re-attach.
    await Task.yield()
    runtime.start()
    presentActive(previous: previous)
  }

  /// Deletes a space other than the visible one. Its background runtime, if any, is shut down
  /// first so nothing keeps writing to data that is about to move to the Trash.
  func delete(_ profile: OttoProfile, removingOttoData: Bool) async throws
    -> OttoProfileRegistry.DeletionReport
  {
    guard let registry, let target = registry.profile(id: profile.id) else {
      throw OttoProfileRegistry.RegistryError.unknownProfile
    }
    guard registry.profiles.count > 1 else { throw OttoProfileRegistry.RegistryError.lastProfile }
    try await closeRuntime(for: target)
    let report = try registry.delete(target.id, removingOttoData: removingOttoData)
    recentProfileIDs.removeAll { $0 == target.id }
    return report
  }

  /// Re-points a space other than the visible one at another folder. Nothing is moved.
  func relocate(_ profile: OttoProfile, to folder: URL) async throws -> OttoProfile {
    guard let registry, let target = registry.profile(id: profile.id) else {
      throw OttoProfileRegistry.RegistryError.unknownProfile
    }
    try await closeRuntime(for: target)
    return try registry.relocate(target.id, to: folder)
  }

  private func closeRuntime(for profile: OttoProfile) async throws {
    guard !isSwitching else {
      throw OttoProfileRegistry.RegistryError.unavailable(
        "Another space is opening. Try again in a moment.")
    }
    let key = URL(fileURLWithPath: profile.workspacePath).standardizedFileURL.path
    guard key != active.id else { throw OttoProfileRegistry.RegistryError.activeProfile }
    guard let index = opened.firstIndex(where: { $0.id == key }) else { return }
    // The launch space's services also back Settings and app commands; it cannot be closed.
    guard index != 0 else { throw OttoProfileRegistry.RegistryError.openedAtLaunch }
    let runtime = opened[index]
    await runtime.services.flushPersistence()
    await runtime.services.shutdown()
    await runtime.voice.setSpaceActive(false)
    opened.remove(at: index)
  }

  private func makeRuntime(profile: OttoProfile, registry: OttoProfileRegistry) async throws
    -> OttoSpaceRuntime
  {
    let locations = registry.locations(for: profile)
    let workspacePath = profile.workspacePath
    let databaseDirectory = URL(fileURLWithPath: locations.databasePath)
      .deletingLastPathComponent()
    // Run filesystem access probing, legacy folder migration, and directory creation off the
    // main thread so iCloud-synced folders never freeze the UI during a space switch.
    try await Task.detached(priority: .userInitiated) {
      if let blocked = WorkspaceAccess.probe(workspacePath).explanation {
        throw OttoProfileRegistry.RegistryError.folderBlocked(blocked)
      }
      OttoWorkspaceMigration.migrateStateFolder(workspacePath: workspacePath)
      try FileManager.default.createDirectory(
        at: databaseDirectory,
        withIntermediateDirectories: true)
    }.value
    let database = SQLiteWorkspaceStore(path: locations.databasePath)
    try await database.migrate()
    let store = CanvasStore(persistence: database)
    await store.restore()
    if let error = store.persistenceError {
      throw OttoProfileRegistry.RegistryError.unavailable(error)
    }
    var sinks: [any ToolAuditSink] = [database]
    if let observability { sinks.append(observability) }
    let tools = ToolRegistry(auditSink: CompositeToolAuditSink(sinks))
    Task { try? await tools.register(AuditRecentTool(store: database)) }
    let services = ApplicationServices(
      store: store, registry: tools, observability: observability,
      providerAccounts: opened[0].services.providerAccounts, workspacePath: profile.workspacePath,
      personalMemoryPath: locations.personalMemoryPath,
      profiles: registry)
    let voice = VoiceController(
      registry: tools, store: store, services: services, observability: observability,
      workspacePath: profile.workspacePath)
    return OttoSpaceRuntime(store: store, services: services, voice: voice)
  }

  private func presentActive(previous: OttoSpaceRuntime?) {
    guard presentationEnabled else { return }
    CompletionNotifications.shared.start(services: active.services, store: active.store)
    // Serialize microphone ownership even when the user switches again during startup.
    let preceding = presentation
    let target = active
    presentation = Task { @MainActor in
      await preceding?.value
      let previousWasConversing = previous?.voice.isActivelyConversing ?? false
      if let previous {
        await previous.voice.setSpaceActive(false, handOffToNextSpace: previousWasConversing)
      }
      await target.ready()
      guard active === target else { return }
      ProviderModelCatalogStore.shared.configure(
        accounts: target.services.providerAccounts, projects: target.services.conversationProjects)
      OttoBuddyController.shared.start(services: target.services, store: target.store)
      NotchIslandController.shared.start(services: target.services, store: target.store)
      SideAgentDockController.shared.start(services: target.services, store: target.store)
      #if DEBUG
        OttoDevProbe.shared.attach(services: target.services)
      #endif
      let switchedSpaceName: String? =
        previous != nil
        ? (registry?.profile(workspacePath: target.id)?.name
          ?? URL(fileURLWithPath: target.id).lastPathComponent)
        : nil
      await target.voice.setSpaceActive(
        true,
        resumeListening: previousWasConversing,
        switchedToSpaceName: switchedSpaceName
      )
    }
  }

  var activeProcessCount: Int { opened.reduce(0) { $0 + $1.services.activeProcessCount } }
  func busyProcessCount() async -> Int {
    var count = 0
    for runtime in opened { count += await runtime.services.busyProcessCount() }
    return count
  }
  func stopAllProcesses() async {
    for runtime in opened { await runtime.services.stopAllProcesses() }
  }
  func markCleanTermination() {
    for runtime in opened { runtime.services.markCleanTermination() }
  }
  func flushPersistence() async {
    for runtime in opened { await runtime.services.flushPersistence() }
  }
}

struct SpaceWorkspace: View {
  let runtime: OttoSpaceRuntime
  var body: some View {
    WorkspaceView(
      store: runtime.store, services: runtime.services,
      voice: runtime.voice, uiState: runtime.uiState
    )
    .environmentObject(runtime.services.messageQueue)
    .environment(\.providerAccounts, ProviderAccountUIContext.shared(for: runtime.services))
    .onReceive(runtime.store.$snapshot) { snapshot in
      BrowserRendererPool.prune(snapshot: snapshot, runtime: runtime.services.browserRuntime)
    }
  }
}

/// Keep each view mounted: composer drafts, selection and drawer state belong to its space.
struct SpaceWorkspaceStack: View {
  @ObservedObject var spaces: OttoSpaceController
  @State private var selection = ProfileCycleSelection()
  @State private var switchError: String?
  @State private var switching = false

  var body: some View {
    ZStack {
      ForEach(spaces.opened) { runtime in
        SpaceWorkspace(runtime: runtime)
          .opacity(runtime.id == spaces.active.id ? 1 : 0)
          .zIndex(runtime.id == spaces.active.id ? 1 : 0)
          .allowsHitTesting(runtime.id == spaces.active.id)
          .disabled(runtime.id != spaces.active.id)
          .accessibilityHidden(runtime.id != spaces.active.id)
          .environment(\.ottoSpaceVisible, runtime.id == spaces.active.id)
          .environment(\.ottoSwitchSpace, { profile in try await spaces.switchTo(profile) })
          .environment(
            \.ottoSpaceManagement,
            OttoSpaceManagement(
              delete: { profile, removingData in
                try await spaces.delete(profile, removingOttoData: removingData)
              },
              relocate: { profile, folder in try await spaces.relocate(profile, to: folder) }))
      }
    }
    .overlay {
      if !selection.profiles.isEmpty {
        ProfileCycleOverlay(profiles: selection.profiles, selectedID: selection.selectedID) { id in
          selection.selectedID = id
          commitSelection()
        } cancel: {
          selection.cancel()
        }
        .zIndex(10)
      }
    }
    .background {
      ProfileShortcutEvents(handle: handleShortcut, cancel: { selection.cancel() })
    }
    .onChange(of: spaces.active.id) { _, _ in selection.cancel() }
    .alert(
      "Couldn’t switch space",
      isPresented: Binding(
        get: { switchError != nil }, set: { if !$0 { switchError = nil } }
      )
    ) {
      Button("OK", role: .cancel) { switchError = nil }
    } message: {
      Text(switchError ?? "")
    }
  }

  private func handleShortcut(_ event: NSEvent) -> Bool {
    guard !switching else {
      let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
      return event.type == .keyDown && event.keyCode == 48
        && (flags == .option || flags == [.option, .shift])
    }
    switch selection.handle(event, available: spaces.switcherProfiles) {
    case .ignored: return false
    case .consumed: return true
    case .commit:
      commitSelection()
      return event.type == .keyDown
    }
  }

  private func commitSelection() {
    let profile = selection.profiles.first { $0.id == selection.selectedID }
    selection.cancel()
    guard let profile, !switching else { return }
    switching = true
    Task { @MainActor in
      defer { switching = false }
      do { try await spaces.switchTo(profile) } catch { switchError = error.localizedDescription }
    }
  }
}
