import Foundation
import OttoModels
import OttoRuntime
import OttoTools
import Testing

@testable import OttoApplicationTools

@Suite("Orchestration worker providers")
struct OrchestrationWorkerProviderTests {
  private func create(worker: AgentProvider, reviewer: AgentProvider = .claudeCode) async throws
    -> OrchestrationRun
  {
    let folder = FileManager.default.temporaryDirectory.appending(path: "orch-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let tool = OrchestrationCreateTool(
      store: OrchestrationRunStore(fileURL: folder.appending(path: "run.json")))
    return try await tool.call(
      OrchestrationCreateInput(
        objective: "Add a status endpoint", acceptanceCriteria: ["Tests pass"],
        assignments: [
          OrchestrationAssignment(
            title: "Implement endpoint", expectedOutput: "Code and tests", provider: worker)
        ],
        reviewerProvider: reviewer, maximumRounds: 2, permissionGrant: .workspaceWrite,
        maximumWorkers: 2, deadline: nil, billingMode: nil, maximumEstimatedCost: nil),
      context: ToolContext(actorID: "test", scopes: [.agentControl]))
  }

  @Test(
    "Any coding agent can implement while Claude Code plans and reviews",
    arguments: [
      AgentProvider.claudeCode, .codex, .openCode, .antigravity, .cursor, .grok, .pi, .hermes,
      .openAI,
    ])
  func codingAgentsCanTakeAssignments(provider: AgentProvider) async throws {
    let run = try await create(worker: provider)
    #expect(run.assignments.first?.provider == provider)
  }

  @Test("Terminals and Kimi are refused with a reason")
  func unsuitableWorkersAreRefused() async throws {
    await #expect(
      throws: ToolRegistryError.invalidInput(
        "A terminal cannot take an orchestration assignment; choose a coding agent")
    ) { try await create(worker: .shell) }
    await #expect(
      throws: ToolRegistryError.invalidInput(
        "Kimi cannot take orchestration assignments yet: parallel Kimi workers would share a session"
      )
    ) { try await create(worker: .kimi) }
  }

  @Test("Reviewers stay Claude Code or Codex")
  func reviewersStayOnHarvestableProviders() async throws {
    await #expect(
      throws: ToolRegistryError.invalidInput(
        "Otto orchestration supports Claude Code and Codex reviewers")
    ) { try await create(worker: .openCode, reviewer: .openCode) }
    _ = try await create(worker: .openCode, reviewer: .codex)
  }

  @Test("Every provider is either accepted or refused with a reason, never silently")
  func everyProviderHasAnAnswer() {
    let refused = AgentProvider.allCases.filter {
      OrchestrationCreateTool.workerRejection($0) != nil
    }
    #expect(Set(refused) == [.shell, .kimi])
  }
}
