import Foundation
import OttoApplicationTools
import OttoModels
import OttoTools
import Testing

@Suite("Routine mutation decoding (#190)")
struct RoutineMutationDecodingTests {
  private let botProfileID = UUID()

  @MainActor
  private func makeRegistry() async throws -> ToolRegistry {
    let registry = ToolRegistry()
    try await registry.register(RoutineCreateTool { routine, _ in routine })
    try await registry.register(RoutineUpdateTool { routine, _ in routine })
    return registry
  }

  private let writeContext = ToolContext(
    actorID: "bot-test",
    scopes: [.canvasWrite, .agentRead],
    source: .agent
  )

  @MainActor
  @Test("routine.create accepts minimal wrapped routine omitting engine-managed fields")
  func createAcceptsMinimalWrappedPayload() async throws {
    let registry = try await makeRegistry()
    let input: JSONValue = .object([
      "routine": .object([
        "name": .string("Daily summary"),
        "instruction": .string("Summarize inbox"),
        "trigger": .object(["schedule": .object(["cron": .string("0 9 * * *")])]),
        "target": .object(["spawnProfile": .object(["profileID": .string(botProfileID.uuidString)])]
        ),
      ])
    ])

    let output = try await registry.call(
      name: "routine.create", input: input, context: writeContext)
    let entry = try output.decode(RoutineListEntry.self)
    #expect(entry.routine.name == "Daily summary")
    #expect(entry.routine.instruction == "Summarize inbox")
    #expect(entry.routine.enabled == false)
    #expect(entry.routine.concurrency == .skip)
    #expect(entry.routine.delivery == .canvas)
    #expect(entry.routine.revision == 1)
    #expect(entry.routine.fireCount == 0)
  }

  @MainActor
  @Test("routine.update accepts flat top-level routine payload without routine wrapper")
  func updateAcceptsFlatPayload() async throws {
    let registry = try await makeRegistry()
    let existingID = UUID()
    let input: JSONValue = .object([
      "id": .string(existingID.uuidString),
      "name": .string("Morning brief"),
      "instruction": .string("Prepare morning brief"),
      "enabled": .bool(true),
      "trigger": .object(["schedule": .object(["cron": .string("30 7 * * *")])]),
      "target": .object(["spawnProfile": .object(["profileID": .string(botProfileID.uuidString)])]),
      "delivery": .object(["brief": .object([:])]),
    ])

    let output = try await registry.call(
      name: "routine.update", input: input, context: writeContext)
    let entry = try output.decode(RoutineListEntry.self)
    #expect(entry.routine.id == existingID)
    #expect(entry.routine.name == "Morning brief")
    #expect(entry.routine.enabled == true)
    #expect(entry.routine.delivery == .brief(profileID: nil))
  }

  @MainActor
  @Test("routine.create defaults trigger to chainedTrigger when runAfter is provided")
  func createDefaultsTriggerForChainedRoutine() async throws {
    let registry = try await makeRegistry()
    let parentID = UUID()
    let input: JSONValue = .object([
      "routine": .object([
        "name": .string("Step 2"),
        "instruction": .string("Follow up on step 1"),
        "runAfter": .object([
          "routineID": .string(parentID.uuidString),
          "when": .string("succeeded"),
        ]),
        "target": .object(["spawnProfile": .object(["profileID": .string(botProfileID.uuidString)])]
        ),
      ])
    ])

    let output = try await registry.call(
      name: "routine.create", input: input, context: writeContext)
    let entry = try output.decode(RoutineListEntry.self)
    #expect(entry.routine.trigger == Routine.chainedTrigger)
    #expect(entry.routine.runAfter == RoutineChainLink(routineID: parentID, when: .succeeded))
  }

  @MainActor
  @Test("missing required field reports exact field path instead of generic Foundation error")
  func missingFieldReportsExactFieldPath() async throws {
    let registry = try await makeRegistry()
    let input: JSONValue = .object([
      "routine": .object([
        "name": .string("Incomplete routine"),
        "instruction": .string("Missing target"),
        "trigger": .object(["schedule": .object(["cron": .string("0 9 * * *")])]),
      ])
    ])

    do {
      _ = try await registry.call(name: "routine.create", input: input, context: writeContext)
      Issue.record("Expected invalidInput error")
    } catch let error as ToolRegistryError {
      guard case .invalidInput(let message) = error else {
        Issue.record("Expected invalidInput, got \(error)")
        return
      }
      #expect(message.contains("routine.target"))
      #expect(!message.contains("The data couldn't be read because it is missing"))
    }
  }
}
