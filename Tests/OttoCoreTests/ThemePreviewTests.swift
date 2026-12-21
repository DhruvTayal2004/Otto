import Foundation
import OttoCore
import OttoModels
import Testing

@MainActor
@Suite("Theme hover preview")
struct ThemePreviewTests {
  private func makeDefaults() throws -> (UserDefaults, String) {
    let suite = "otto-theme-preview-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    return (defaults, suite)
  }

  @Test("Previewing a theme overlays it without changing or saving the active theme")
  func previewDoesNotMutateActiveTheme() throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = CanvasStore(preferences: defaults)
    store.dispatch(.setTheme("field-notes"))
    let savedSnapshot = store.snapshot

    #expect(store.activeThemeID == "field-notes")
    #expect(store.displayedThemeID == "field-notes")
    #expect(defaults.string(forKey: OttoPreferenceKey.latestSelectedTheme) == "field-notes")

    store.previewTheme("aurora")

    #expect(store.previewThemeID == "aurora")
    #expect(store.isPreviewingTheme)
    #expect(store.displayedThemeID == "aurora")
    #expect(store.displayedTheme.id == "aurora")
    #expect(store.activeThemeID == "field-notes")
    #expect(store.snapshot == savedSnapshot)
    #expect(defaults.string(forKey: OttoPreferenceKey.latestSelectedTheme) == "field-notes")

    store.clearThemePreview()

    #expect(store.previewThemeID == nil)
    #expect(!store.isPreviewingTheme)
    #expect(store.displayedThemeID == "field-notes")
    #expect(store.displayedTheme.id == "field-notes")
  }

  @Test("Legacy and unknown IDs resolve cleanly and previewing the active theme clears")
  func canonicalPreviewResolution() throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = CanvasStore(preferences: defaults)
    store.dispatch(.setTheme("field-notes"))

    store.previewTheme("lakeside")
    #expect(store.previewThemeID == "shorelight")
    #expect(store.displayedTheme.id == "shorelight")

    store.previewTheme("field-notes")
    #expect(store.previewThemeID == nil)
    #expect(store.displayedThemeID == "field-notes")

    store.previewTheme("aurora")
    store.previewTheme("does-not-exist")
    #expect(store.previewThemeID == nil)
    #expect(store.displayedThemeID == "field-notes")

    store.previewTheme("aurora")
    store.previewTheme(nil)
    #expect(store.previewThemeID == nil)
    #expect(store.displayedThemeID == "field-notes")
  }

  @Test("Choosing a theme commits it and clears any preview")
  func selectionClearsPreview() throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = CanvasStore(preferences: defaults)
    store.dispatch(.setTheme("field-notes"))

    store.previewTheme("aurora")
    store.dispatch(.setTheme("ringfall"))

    #expect(store.previewThemeID == nil)
    #expect(store.activeThemeID == "ringfall")
    #expect(store.displayedThemeID == "ringfall")
    #expect(defaults.string(forKey: OttoPreferenceKey.latestSelectedTheme) == "ringfall")
  }

  @Test("Creating or switching canvases clears a transient preview")
  func canvasChangeClearsPreview() throws {
    let (defaults, suite) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = CanvasStore(preferences: defaults)
    store.dispatch(.setTheme("field-notes"))
    let firstCanvasID = store.activeCanvas.id

    store.previewTheme("aurora")
    store.dispatch(.createCanvas(name: "Second"))
    #expect(store.previewThemeID == nil)

    store.previewTheme("aurora")
    store.dispatch(.switchCanvas(firstCanvasID))
    #expect(store.previewThemeID == nil)
    #expect(store.displayedThemeID == "field-notes")
  }
}
