import Foundation
import OttoModels
import Testing

@Suite("Reply style settings")
struct ReplyStyleSettingsTests {
  private func freshDefaults() throws -> UserDefaults {
    let name = "otto.tests.replystyle.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  @Test("Nothing chosen means Classic with no extra instructions")
  func defaultsAreClassic() throws {
    let defaults = try freshDefaults()
    #expect(ReplyStyleSettings.style(defaults) == .classic)
    #expect(ReplyStyleSettings.emojiEnabled(defaults))
    #expect(ReplyStyleSettings.guidanceSuffix(defaults).isEmpty)
  }

  @Test("An unknown stored style falls back to Classic")
  func unknownStyleFallsBack() throws {
    let defaults = try freshDefaults()
    defaults.set("sparkly", forKey: ReplyStyleSettings.styleKey)
    #expect(ReplyStyleSettings.style(defaults) == .classic)
  }

  @Test("Simple asks for a short answer with a visual, without the Rich layout rules")
  func simpleStyle() throws {
    let defaults = try freshDefaults()
    defaults.set(ReplyStyleSettings.Style.simple.rawValue, forKey: ReplyStyleSettings.styleKey)
    let suffix = ReplyStyleSettings.guidanceSuffix(defaults)
    #expect(suffix.contains("Reading load"))
    #expect(!suffix.contains("Polished look"))
  }

  @Test("Rich adds the layout rules and uses emoji only when allowed")
  func richStyleAndEmoji() throws {
    let defaults = try freshDefaults()
    defaults.set(ReplyStyleSettings.Style.rich.rawValue, forKey: ReplyStyleSettings.styleKey)
    let withEmoji = ReplyStyleSettings.guidanceSuffix(defaults)
    #expect(withEmoji.contains("Polished look"))
    #expect(withEmoji.contains("🎥"))

    defaults.set(false, forKey: ReplyStyleSettings.emojiKey)
    let withoutEmoji = ReplyStyleSettings.guidanceSuffix(defaults)
    #expect(withoutEmoji.contains("Polished look"))
    #expect(!withoutEmoji.contains("🎥"))
    #expect(withoutEmoji.contains("Do not use emoji"))
  }

  @Test("Classic with emoji turned off still forbids emoji")
  func classicWithoutEmoji() throws {
    let defaults = try freshDefaults()
    defaults.set(false, forKey: ReplyStyleSettings.emojiKey)
    let suffix = ReplyStyleSettings.guidanceSuffix(defaults)
    #expect(suffix.contains("Do not use emoji"))
    #expect(!suffix.contains("Reading load"))
  }
}
