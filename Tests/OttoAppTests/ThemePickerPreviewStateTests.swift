import Testing

@testable import OttoApp

@Suite("Theme picker hover state")
struct ThemePickerPreviewStateTests {
  @Test("Hovering previews one theme at a time and leaving restores current")
  func hoverAndLeave() {
    var state = ThemePickerPreviewState()

    state.hover("aurora", isInside: true)
    #expect(state.previewedThemeID == "aurora")

    state.hover("ringfall", isInside: true)
    #expect(state.previewedThemeID == "ringfall")

    // A stale leave from the previous row must not clear the new hover.
    state.hover("aurora", isInside: false)
    #expect(state.previewedThemeID == "ringfall")

    state.hover("ringfall", isInside: false)
    #expect(state.previewedThemeID == nil)
  }

  @Test("Hover wins over keyboard focus and clearing both restores current")
  func focusPrecedence() {
    var state = ThemePickerPreviewState()
    state.focus("ringfall")
    #expect(state.previewedThemeID == "ringfall")

    state.hover("aurora", isInside: true)
    #expect(state.previewedThemeID == "aurora")

    state.hover("aurora", isInside: false)
    #expect(state.previewedThemeID == "ringfall")

    state.clear()
    #expect(state.previewedThemeID == nil)
  }
}
