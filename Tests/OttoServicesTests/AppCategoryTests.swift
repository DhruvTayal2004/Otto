import Foundation
import OttoCore
import OttoModels
import OttoTools
import Testing

@testable import OttoServices

@Suite("App categories: defaults")
struct AppCategoryDefaultsTests {
  @Test("New apps start on the categories their tags clearly point to")
  func defaults() {
    #expect(
      AppCategory.defaultIDs(
        for: AppMetadata(
          displayName: "wan", topics: ["text-to-video"], capability: .videoGeneration))
        == ["video"])
    #expect(
      AppCategory.defaultIDs(
        for: AppMetadata(
          displayName: "comfy", topics: ["stable-diffusion", "video-generation"],
          capability: .videoGeneration)) == ["video", "image"])
    #expect(
      AppCategory.defaultIDs(for: AppMetadata(displayName: "kokoro", capability: .voice))
        == ["voice"])
    #expect(AppCategory.defaultIDs(for: AppMetadata(displayName: "cli")) == ["tools"])
  }

  @Test("Built-in categories are Image, Video, Voice and Tools")
  func builtIns() {
    #expect(AppCategory.builtIn.map(\.name) == ["Image", "Video", "Voice", "Tools"])
    let allBuiltIn = AppCategory.builtIn.allSatisfy { $0.isBuiltIn }
    #expect(allBuiltIn)
  }
}

@MainActor
@Suite("App categories: store")
struct AppCategoryStoreTests {
  @Test("An app can be on several categories, and that survives a restart")
  func multipleCategoriesPersist() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let store = workspace.store()
    let app = try await store.add(link: "acme/painter")
    #expect(store.categoryIDs(of: app) == ["image"])

    try store.setCategory("video", assigned: true, for: app.id)
    #expect(store.categoryIDs(of: store.app(id: app.id)!) == ["image", "video"])
    #expect(store.apps(in: "video").map(\.id) == [app.id])
    #expect(store.apps(in: "image").map(\.id) == [app.id])
    #expect(store.apps(in: "voice").isEmpty)
    #expect(store.apps(in: nil).count == 1)

    let reloaded = workspace.store()
    #expect(reloaded.categoryIDs(of: reloaded.app(id: app.id)!) == ["image", "video"])

    try reloaded.setCategory("image", assigned: false, for: app.id)
    #expect(reloaded.categoryIDs(of: reloaded.app(id: app.id)!) == ["video"])
    #expect(throws: AppLibraryStore.AppError.self) {
      try reloaded.setCategory("nope", assigned: true, for: app.id)
    }
  }

  @Test("People make, rename and delete their own categories; built-in ones stay put")
  func customCategories() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let store = workspace.store()
    let app = try await store.add(link: "acme/painter")

    let reels = try store.createCategory(named: "  Reels  ")
    #expect(reels.name == "Reels")
    #expect(!reels.isBuiltIn)
    #expect(store.categories.map(\.name) == ["Image", "Video", "Voice", "Tools", "Reels"])
    #expect(throws: AppLibraryStore.AppError.duplicateCategory("Reels")) {
      try store.createCategory(named: "reels")
    }
    #expect(throws: AppLibraryStore.AppError.duplicateCategory("Video")) {
      try store.createCategory(named: "VIDEO")
    }
    #expect(throws: AppLibraryStore.AppError.emptyCategoryName) {
      try store.createCategory(named: "   ")
    }
    #expect(throws: AppLibraryStore.AppError.categoryNameTooLong) {
      try store.createCategory(named: String(repeating: "x", count: 41))
    }

    try store.setCategory(reels.id, assigned: true, for: app.id)
    try store.renameCategory(reels.id, to: "Short videos")
    #expect(store.category(id: reels.id)?.name == "Short videos")
    #expect(store.category(named: "short VIDEOS")?.id == reels.id)
    #expect(throws: AppLibraryStore.AppError.builtInCategory("Image")) {
      try store.renameCategory("image", to: "Pictures")
    }
    #expect(throws: AppLibraryStore.AppError.builtInCategory("Tools")) {
      try store.deleteCategory("tools")
    }

    let reloaded = workspace.store()
    #expect(reloaded.category(id: reels.id)?.name == "Short videos")
    #expect(reloaded.apps(in: reels.id).map(\.id) == [app.id])

    try reloaded.deleteCategory(reels.id)
    #expect(reloaded.category(id: reels.id) == nil)
    #expect(reloaded.app(id: app.id) != nil)
    #expect(reloaded.categoryIDs(of: reloaded.app(id: app.id)!) == ["image"])
  }

  @Test("Apps saved before categories existed show on their default categories")
  func legacyAppsUseDefaults() throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let file = workspace.root.appending(path: ".otto/apps/apps.json")
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(
      #"""
      {"schemaVersion":1,"apps":[{"reference":{"source":"huggingFace","kind":"model","owner":"Wan-AI","name":"Wan2.2-TI2V-5B"},
      "metadata":{"displayName":"Wan2.2-TI2V-5B","summary":"","popularity":1111,"topics":["text-to-video"],"capability":"videoGeneration"},
      "status":"ready","runApproved":false,"addedAt":"2026-12-05T10:00:00Z","updatedAt":"2026-12-05T10:00:00Z"}]}
      """#.utf8
    ).write(to: file)
    let store = workspace.store()
    let app = try #require(store.apps.first)
    #expect(app.categoryIDs == nil)
    #expect(store.categoryIDs(of: app) == ["video"])
    #expect(store.categories == AppCategory.builtIn)
  }

  @Test("A swapped-in app takes over the old app's categories")
  func swapKeepsCategories() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let store = workspace.store()
    let old = try await store.add(link: "acme/painter")
    let mine = try store.createCategory(named: "Client work")
    try store.setCategory(mine.id, assigned: true, for: old.id)
    let added = try await store.swap(
      AppReplacement(
        installed: old.id,
        candidate: AppCandidate(
          reference: AppReference.parse("acme/better")!,
          metadata: AppMetadata(displayName: "better", capability: .tool))))
    #expect(store.app(id: old.id) == nil)
    #expect(store.categoryIDs(of: store.app(id: added.id)!) == ["image", mine.id])
  }
}

@MainActor
@Suite("App categories: tools")
struct AppCategoryToolTests {
  @Test("apps.list filters by category and reports each app's categories")
  func listByCategory() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let services = ApplicationServices(
      store: CanvasStore(), appLibrary: workspace.store(), workspacePath: workspace.root.path)
    await services.start()
    defer { services.stop() }
    let app = try await services.appLibrary.add(link: "acme/painter")
    let reels = try services.appLibrary.createCategory(named: "Reels")
    try services.appLibrary.setCategory(reels.id, assigned: true, for: app.id)

    let context = ToolContext(actorID: "agent", scopes: [.agentRead], source: .agent)
    func list(_ input: AppListInput) async throws -> AppListOutput {
      try await services.registry.call(
        name: "apps.list", input: try JSONValue.encode(input), context: context
      ).decode(AppListOutput.self)
    }
    #expect(try await list(AppListInput(category: "reels")).apps.map(\.app) == [app.id])
    #expect(try await list(AppListInput(category: "Video")).apps.isEmpty)
    #expect(try await list(AppListInput()).apps.first?.categories == ["Image", "Reels"])
    await #expect(throws: ToolRegistryError.self) {
      try await list(AppListInput(category: "Games"))
    }
    #expect(services.appPromptLines().first?.contains("image and reels") == true)
  }
}
