import Foundation
import Testing

@testable import OttoModels

@Suite("Routing cost table editing")
struct RoutingCostTableEditingTests {
  @Test func theBuiltInTableHasNoProblems() {
    #expect(RoutingCostTable.defaults.problems().isEmpty)
    #expect(RoutingCostTable.costNames.count == 5)
    #expect(RoutingCostTable.abilityNames.count == 5)
  }

  @Test func problemsAreExplainedInPlainEnglish() {
    var blank = RoutingCostEntry(provider: .codex, model: "  ", cost: 1, ability: 3)
    blank.note = "  "
    var outOfRange = RoutingCostEntry(provider: .pi, cost: 1, ability: 3)
    outOfRange.cost = 9
    outOfRange.ability = 0
    let table = RoutingCostTable(entries: [
      .init(provider: .codex, cost: 2, ability: 4),
      blank,
      .init(provider: .openAI, model: "gem*ini/*", cost: 0, ability: 3),
      .init(provider: .openAI, model: "my model", cost: 0, ability: 3),
      .init(provider: .shell, cost: 0, ability: 1),
      outOfRange,
    ])
    let problems = table.problems(title: { $0 == .openAI ? "Otto" : $0.rawValue })
    #expect(
      problems.contains(
        "Rows 1 and 2 both set Codex with the tool's default model. Remove one."))
    #expect(problems.contains { $0.hasPrefix("Row 3 (Otto): a * can only go at the end") })
    #expect(problems.contains("Row 4 (Otto): model names can't contain spaces."))
    #expect(problems.contains("Row 5 (Shell): Shell can't take work. Pick a tool."))
    #expect(problems.contains("Row 6 (Pi): cost must be from 0 (free) to 4 (premium)."))
    #expect(problems.contains("Row 6 (Pi): ability must be from 1 (basic) to 5 (best available)."))
    #expect(table.normalized().entries[1].model == nil)
    #expect(table.normalized().entries[1].note == nil)
  }

  @Test func onlyRowsOttoShipsCountAsBuiltIn() {
    #expect(
      RoutingCostTable.isBuiltIn(.init(provider: .claudeCode, model: "opus", cost: 0, ability: 1)))
    #expect(
      !RoutingCostTable.isBuiltIn(.init(provider: .codex, model: "gpt-5", cost: 2, ability: 4)))
  }

  @Test func savedEditsLoadBackAndBadTablesAreNotSaved() throws {
    let url = FileManager.default.temporaryDirectory
      .appending(path: "routing-\(UUID())/routing-costs.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var edited = RoutingCostTable.defaults
    edited.entries[0].cost = 0
    edited.entries.append(.init(provider: .codex, model: " gpt-5.4-mini ", cost: 1, ability: 3))
    try edited.save(to: url)
    let loaded = RoutingCostTable.load(overridesAt: url)
    #expect(loaded.entry(provider: .claudeCode, model: nil)?.cost == 0)
    #expect(loaded.entry(provider: .codex, model: "gpt-5.4-mini")?.ability == 3)

    let duplicate = RoutingCostTable(entries: [
      .init(provider: .pi, cost: 1, ability: 3), .init(provider: .pi, cost: 2, ability: 3),
    ])
    #expect(throws: RoutingCostTableError.self) { try duplicate.save(to: url) }
    #expect(
      RoutingCostTable.load(overridesAt: url).entry(provider: .claudeCode, model: nil)?.cost == 0)
  }

  @Test func handEditedJSONRoundTripsAndMistakesReadPlainly() throws {
    let text = try RoutingCostTable.defaults.jsonText()
    #expect(try RoutingCostTable.parse(jsonText: text) == RoutingCostTable.defaults)
    #expect(text.contains("gemini/*"))

    func reason(_ json: String) -> String? {
      do {
        _ = try RoutingCostTable.parse(jsonText: json)
        return nil
      } catch { return error.localizedDescription }
    }
    #expect(
      reason(#"{"entries": [ {"provider": "Codex", "cost": 1 "ability": 2} ]}"#)?
        .contains("isn't valid JSON") == true)
    #expect(
      reason(#"{"entries": [ {"provider": "Codez", "cost": 1, "ability": 2} ]}"#)
        == #"In row 1, "provider", that tool name isn't one Otto knows. Use a name like "Claude Code" or "OpenCode"."#
    )
    #expect(
      reason(#"{"entries": [ {"provider": "Codex", "ability": 2} ]}"#)
        == #"In row 1, "cost" is missing."#)
    #expect(
      reason(#"{"entries": [ {"provider": "Codex", "cost": "low", "ability": 2} ]}"#)?
        .hasPrefix(#"In row 1, "cost", the value has the wrong type."#) == true)
  }
}
