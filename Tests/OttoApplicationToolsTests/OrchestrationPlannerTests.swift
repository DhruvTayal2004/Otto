import Foundation
import OttoModels
import OttoRuntime
import OttoTools
import Testing

@testable import OttoApplicationTools

@Suite("Orchestration planner")
struct OrchestrationPlannerTests {
  @Test func emptyProvidersArePlacedBeforeTheRunIsRecorded() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "plan-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let tool = OrchestrationCreateTool(
      store: OrchestrationRunStore(fileURL: folder.appending(path: "run.json")),
      planner: { _, assignments in
        assignments.map {
          var placed = $0
          placed.provider = placed.provider ?? .openCode
          return placed
        }
      })
    let run = try await tool.call(
      OrchestrationCreateInput(
        objective: "Two parts", acceptanceCriteria: ["Tests pass"],
        assignments: [
          OrchestrationAssignment(title: "A", expectedOutput: "Code"),
          OrchestrationAssignment(title: "B", expectedOutput: "Code", provider: .codex),
        ],
        reviewerProvider: .claudeCode, maximumRounds: 1, permissionGrant: .workspaceWrite,
        maximumWorkers: 2, deadline: nil, billingMode: nil, maximumEstimatedCost: nil),
      context: ToolContext(actorID: "test", scopes: [.agentControl]))
    #expect(run.assignments.map(\.provider) == [.openCode, .codex])
  }

  @Test func aPlannerCannotSlipInAnUnsuitableWorker() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "plan-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let tool = OrchestrationCreateTool(
      store: OrchestrationRunStore(fileURL: folder.appending(path: "run.json")),
      planner: { _, assignments in
        assignments.map {
          var placed = $0
          placed.provider = .kimi
          return placed
        }
      })
    await #expect(throws: ToolRegistryError.self) {
      try await tool.call(
        OrchestrationCreateInput(
          objective: "One part", acceptanceCriteria: [],
          assignments: [OrchestrationAssignment(title: "A", expectedOutput: "Code")],
          reviewerProvider: .claudeCode, maximumRounds: 1, permissionGrant: .workspaceWrite,
          maximumWorkers: 1, deadline: nil, billingMode: nil, maximumEstimatedCost: nil),
        context: ToolContext(actorID: "test", scopes: [.agentControl]))
    }
  }

  @Test func assignmentsDecodeFromWhatAnAgentSends() throws {
    let json = #"{"title":"A","expectedOutput":"Code"}"#
    let assignment = try JSONDecoder().decode(OrchestrationAssignment.self, from: Data(json.utf8))
    #expect(assignment.title == "A" && assignment.status == .pending && assignment.provider == nil)
    // A stored assignment keeps every field through a round trip.
    var stored = OrchestrationAssignment(
      title: "B", expectedOutput: "Code", provider: .openCode, status: .running)
    stored.evidence = ["log"]
    let decoded = try JSONDecoder().decode(
      OrchestrationAssignment.self, from: try JSONEncoder().encode(stored))
    #expect(decoded == stored)
  }
}
