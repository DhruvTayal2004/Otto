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

  @Test("Agents can create a run from the JSON the published schema allows")
  func createsFromSchemaShapedJSON() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "orch-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let registry = ToolRegistry()
    try await registry.register(
      OrchestrationCreateTool(
        store: OrchestrationRunStore(fileURL: folder.appending(path: "run.json"))))
    // Exactly what a model sends: assignments carry only the schema's fields, no id or status.
    let json = """
      {"objective":"Add pow","acceptanceCriteria":["pow works"],
       "assignments":[{"title":"Implement pow","expectedOutput":"A commit","provider":"OpenCode"}],
       "reviewerProvider":"Claude Code","maximumRounds":1,"permissionGrant":"workspaceWrite",
       "maximumWorkers":1,"billingMode":"metered","maximumEstimatedCost":0.5}
      """
    let run = try await registry.call(
      name: "orchestration.create",
      input: JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)),
      context: ToolContext(actorID: "test", scopes: [.agentControl])
    ).decode(OrchestrationRun.self)
    let assignment = try #require(run.assignments.first)
    #expect(assignment.provider == .openCode)
    #expect(assignment.status == .pending)
  }

  @Test("A review with only the schema's required fields is accepted")
  func reviewFromSchemaShapedJSON() throws {
    let json = """
      {"round":1,"verdict":"pass","findings":["Meets the criteria"],"simplicityFinding":"Nothing to remove"}
      """
    let input = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    let review = try input.decode(OrchestrationReviewInput.self)
    #expect(review.evidence.isEmpty)
    #expect(review.correctionAssignmentIDs.isEmpty)
  }

  @Test("Every provider is either accepted or refused with a reason, never silently")
  func everyProviderHasAnAnswer() {
    let refused = AgentProvider.allCases.filter {
      OrchestrationCreateTool.workerRejection($0) != nil
    }
    #expect(Set(refused) == [.shell, .kimi])
  }
}
