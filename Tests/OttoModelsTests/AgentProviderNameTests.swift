import Foundation
import OttoModels
import Testing

@Suite("Agent provider names")
struct AgentProviderNameTests {
  @Test(
    "Display names and aliases decode to the stored provider",
    arguments: [
      ("Otto Harness", AgentProvider.openAI), ("otto harness", .openAI), ("OpenAI API", .openAI),
      (" OpenCode ", .openCode), ("opencode", .openCode), ("Claude Code", .claudeCode),
      ("codex", .codex),
    ])
  func decodesAliases(name: String, expected: AgentProvider) throws {
    let data = try JSONEncoder().encode([name])
    #expect(try JSONDecoder().decode([AgentProvider].self, from: data) == [expected])
  }

  @Test("Encoding keeps the stored raw value")
  func encodesRawValue() throws {
    let data = try JSONEncoder().encode([AgentProvider.openAI])
    #expect(String(decoding: data, as: UTF8.self) == #"["OpenAI API"]"#)
  }

  @Test("An unknown provider names the accepted values")
  func unknownProviderIsReadable() {
    let data = Data(#"["Gemini Pro"]"#.utf8)
    do {
      _ = try JSONDecoder().decode([AgentProvider].self, from: data)
      Issue.record("Expected an unknown provider to fail")
    } catch {
      #expect(error.localizedDescription.contains("Unknown provider \"Gemini Pro\""))
      #expect(error.localizedDescription.contains("Otto Harness"))
    }
  }
}
