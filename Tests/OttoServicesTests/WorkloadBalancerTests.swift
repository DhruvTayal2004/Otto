import Foundation
import OttoModels
import Testing

@testable import OttoServices

@Suite("Workload balancer")
struct WorkloadBalancerTests {
  private func parts(_ count: Int) -> [OrchestrationAssignment] {
    (1...count).map { OrchestrationAssignment(title: "Part \($0)", expectedOutput: "Code") }
  }

  @Test func partsSpreadAcrossTheBestValueToolsByLoad() {
    let candidates = [
      CodingHandoffRoute(provider: .antigravity), CodingHandoffRoute(provider: .codex),
      CodingHandoffRoute(provider: .openCode), CodingHandoffRoute(provider: .claudeCode),
    ]
    let placed = WorkloadBalancer.assign(parts(4), candidates: candidates, load: [:])
    // The top three share the work; the fourth part goes back to the best value.
    #expect(placed.map(\.provider) == [.antigravity, .codex, .openCode, .antigravity])
    // A busy tool is skipped until the others catch up.
    let busy = WorkloadBalancer.assign(
      parts(2), candidates: candidates, load: [.antigravity: 2, .codex: 1])
    #expect(busy.map(\.provider) == [.openCode, .codex])
  }

  @Test func chosenProvidersStayAndCountAsLoad() {
    var mine = parts(3)
    mine[0].provider = .antigravity
    let placed = WorkloadBalancer.assign(
      mine,
      candidates: [
        CodingHandoffRoute(provider: .antigravity), CodingHandoffRoute(provider: .codex),
      ],
      load: [:])
    #expect(placed.map(\.provider) == [.antigravity, .codex, .antigravity])
  }

  @Test func freeRoutesBringTheirModelAndStrategiesStaySupported() {
    var part = OrchestrationAssignment(
      title: "Part", expectedOutput: "Code", executionStrategy: .scriptedWorkflow)
    part.model = nil
    let placed = WorkloadBalancer.assign(
      [part],
      candidates: [
        CodingHandoffRoute(provider: .openAI, model: "gemini/gemini-flash-latest", isFreeTier: true)
      ], load: [:])
    #expect(placed.first?.provider == .openAI)
    #expect(placed.first?.model == "gemini/gemini-flash-latest")
    // Scripted workflows are Claude Code only, so the strategy is dropped for another tool.
    #expect(placed.first?.executionStrategy == nil)
    // Nothing installed: assignments are left as they were.
    #expect(WorkloadBalancer.assign(parts(1), candidates: [], load: [:]).first?.provider == nil)
  }

  @Test func workersIncludeTheSessionToolAndFreeRoutesRankedByValue() {
    let workers = CodingHandoffRouting.workerCandidates(
      sources: CodingHandoffSources(
        installed: [.claudeCode, .codex, .openAI, .kimi, .shell], localModel: "local/qwen3:8b",
        freeTierModels: ["gemini/gemini-flash-latest"]))
    // Gemini's free tier (3 - 0) beats Claude Code (5 - 2.25) and Codex (4 - 1.5); the light local
    // model and unsuitable tools drop out.
    #expect(workers.map(\.provider) == [.openAI, .claudeCode, .codex, .openAI])
    #expect(workers.first?.isFreeTier == true)
    #expect(!workers.contains { $0.provider == .kimi || $0.provider == .shell })
  }
}
