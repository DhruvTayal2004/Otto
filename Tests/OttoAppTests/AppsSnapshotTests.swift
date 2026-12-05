import AppKit
import OttoCore
import OttoModels
import OttoSecurity
import OttoServices
import OttoTools
import OttoVoice
import SwiftUI
import Testing

@testable import OttoApp

/// Opt-in renders of the Apps place with sample apps (no network, nothing cloned), for design
/// review. Set OTTO_APPS_SNAPSHOT_DIR (and optionally OTTO_APPS_SNAPSHOT_THEME) to write PNGs.
@Suite("Apps snapshots")
struct AppsSnapshotTests {
  @Test @MainActor func renderAppsPlace() async throws {
    guard let output = ProcessInfo.processInfo.environment["OTTO_APPS_SNAPSHOT_DIR"] else {
      return
    }
    let themeID = ProcessInfo.processInfo.environment["OTTO_APPS_SNAPSHOT_THEME"] ?? "shorelight"
    try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
    let workspace = FileManager.default.temporaryDirectory.appending(path: "apps-\(UUID())")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workspace) }

    let offline = AppCatalogClient(fetch: { _ in throw AppCatalogError.unavailable("offline") })
    func cloner(_ files: [String], fail: Bool = false) -> AppRepositoryCloner {
      AppRepositoryCloner { _, destination in
        if fail { throw AppCloneError.failed("the repository wasn't found, or it's private.") }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in files { try Data().write(to: destination.appending(path: name)) }
        // A little weight so the Size section has something to show.
        try Data(count: 3_400_000).write(to: destination.appending(path: "sample.bin"))
      }
    }
    func add(_ link: String, _ metadata: AppMetadata, files: [String], fail: Bool = false)
      async throws -> InstalledApp
    {
      let store = AppLibraryStore(
        workspacePath: workspace.path, catalog: offline, cloner: cloner(files, fail: fail),
        approvalsDirectory: workspace.appending(path: "approvals"))
      return try await store.add(AppReference.parse(link)!, metadata: metadata)
    }
    _ = try await add(
      "acme/private-repo", AppMetadata(displayName: "private-repo"), files: [], fail: true)
    _ = try await add(
      "someone/old-video-tool",
      AppMetadata(
        displayName: "old-video-tool", summary: "Older text-to-video pipeline.", popularity: 300,
        capability: .videoGeneration), files: ["requirements.txt", "app.py"])
    let wan = try await add(
      "hf:Wan-AI/Wan2.2-TI2V-5B",
      AppMetadata(
        displayName: "Wan2.2-TI2V-5B", summary: "Text To Video model for diffusers",
        popularity: 1111, license: "apache-2.0", capability: .videoGeneration,
        downloadBytes: 10_900_000_000),
      files: ["model_index.json"])
    let comfy = try await add(
      "https://github.com/comfyanonymous/ComfyUI",
      AppMetadata(
        displayName: "ComfyUI",
        summary:
          "The most powerful and modular diffusion model GUI, API and backend with a graph/nodes interface.",
        popularity: 98_400, license: "GPL-3.0", capability: .imageGeneration,
        downloadBytes: 41_000_000),
      files: ["requirements.txt", "main.py"])

    let canvas = CanvasStore()
    canvas.dispatch(.setTheme(themeID))
    let library = AppLibraryStore(
      workspacePath: workspace.path, catalog: offline,
      approvalsDirectory: workspace.appending(path: "approvals"))
    try library.setRunApproved(true, for: wan.id)
    try library.setCategory("video", assigned: true, for: comfy.id)
    let reels = try library.createCategory(named: "Reels")
    try library.setCategory(reels.id, assigned: true, for: comfy.id)
    try library.setCategory(reels.id, assigned: true, for: wan.id)
    let services = ApplicationServices(
      store: canvas, appLibrary: library, workspacePath: workspace.path)
    let voice = VoiceController(
      registry: ToolRegistry(), store: canvas, services: services,
      workspacePath: workspace.path, secrets: InMemorySecretStore())
    let theme = OttoThemeCatalog.theme(id: themeID)
    let palette = OttoPalette(theme: theme)

    let place = ZStack {
      ThemeBackgroundView(theme: theme, isActive: false, scrimScale: 0.25)
      ChatWorkspaceView(
        store: canvas, services: services, voice: voice,
        navigation: .constant(ChatSurfaceNavigationState(destination: .apps)),
        launchAgent: {})
    }
    .environmentObject(services.messageQueue)
    .environment(\.ottoPalette, palette)
    try render(
      place, size: CGSize(width: 1440, height: 900), to: "\(output)/apps-\(themeID).png",
      light: theme.isLightAppearance)

    let detail = ZStack {
      ThemeBackgroundView(theme: theme, isActive: false, scrimScale: 0.25)
      AppsLibraryView(library: library, selected: comfy.id)
    }
    .environment(\.ottoPalette, palette)
    try render(
      detail, size: CGSize(width: 1280, height: 860),
      to: "\(output)/apps-detail-\(themeID).png", light: theme.isLightAppearance)

    let model = ZStack {
      ThemeBackgroundView(theme: theme, isActive: false, scrimScale: 0.25)
      AppsLibraryView(library: library, selected: wan.id)
    }
    .environment(\.ottoPalette, palette)
    try render(
      model, size: CGSize(width: 1280, height: 980),
      to: "\(output)/apps-model-\(themeID).png", light: theme.isLightAppearance)
  }

  @MainActor private func render<V: View>(
    _ view: V, size: CGSize, to path: String, light: Bool = false
  ) throws {
    let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    let data = try #require(rep.representation(using: .png, properties: [:]))
    try data.write(to: URL(fileURLWithPath: path))
  }
}
