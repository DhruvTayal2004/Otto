import Foundation
import OttoModels
import OttoRuntime
import Testing

@Suite("Orchestration coordinator")
struct OrchestrationCoordinatorTests {
  @Test("Two workers converge through one reviewer under scheduler control")
  func twoWorkersOneReviewer() async throws {
    let fixture = fixtureURL()
    defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
    let assignments = [
      OrchestrationAssignment(title: "Implementation", expectedOutput: "Patch"),
      OrchestrationAssignment(title: "Validation", expectedOutput: "Test evidence"),
    ]
    let store = OrchestrationRunStore(fileURL: fixture)
    _ = try await store.create(
      OrchestrationRun(
        objective: "Complete one acceptance scenario",
        acceptanceCriteria: ["Both outputs exist", "Reviewer passes"],
        assignments: assignments,
        reviewer: .simplicityAware(provider: .codex),
        permissionGrant: .workspaceWrite,
        spendPolicy: OrchestrationSpendPolicy(maximumWorkers: 2)))
    let scheduler = AgentResourceScheduler(
      configuration: .init(nominalLimit: 1, elevatedLimit: 1, criticalLimit: 1))
    let worker = RecordingWorker()
    let reviewer = RecordingReviewer()

    let result = try await OrchestrationCoordinator(store: store, scheduler: scheduler)
      .run(worker: worker, reviewer: reviewer)

    #expect(result.phase == .passed)
    #expect(result.assignments.allSatisfy { $0.status == .completed })
    #expect(await worker.executionCount == 2)
    #expect(await worker.maximumConcurrency == 1)
    #expect(await reviewer.reviewCount == 1)
    #expect((result.checkpointSequence ?? 0) >= 6)
  }

  @Test("Reviewer disagreement stops for the user instead of looping")
  func reviewerDisagreement() async throws {
    let assignment = OrchestrationAssignment(title: "Review", expectedOutput: "Evidence")
    let store = OrchestrationRunStore(fileURL: fixtureURL())
    _ = try await store.create(
      OrchestrationRun(
        objective: "Surface disagreement",
        acceptanceCriteria: ["Stop safely"],
        assignments: [assignment],
        reviewer: .simplicityAware(provider: .codex),
        permissionGrant: .workspaceWrite,
        spendPolicy: OrchestrationSpendPolicy(maximumWorkers: 1)))

    let result = try await OrchestrationCoordinator(
      store: store, scheduler: AgentResourceScheduler()
    )
    .run(worker: RecordingWorker(), reviewer: WrongRoundReviewer())

    #expect(result.phase == .needsUser)
    #expect(result.handoff?.reason == "Reviewer disagreement")
  }

  @Test("A correction targets one worker and still terminates")
  func correctionRound() async throws {
    let first = OrchestrationAssignment(title: "First", expectedOutput: "Patch")
    let second = OrchestrationAssignment(title: "Second", expectedOutput: "Tests")
    let store = OrchestrationRunStore(fileURL: fixtureURL())
    _ = try await store.create(
      OrchestrationRun(
        objective: "Correct one output",
        acceptanceCriteria: ["Pass"],
        assignments: [first, second],
        reviewer: .simplicityAware(provider: .codex),
        maximumRounds: 2,
        permissionGrant: .workspaceWrite,
        spendPolicy: OrchestrationSpendPolicy(maximumWorkers: 2)))
    let reviewer = CorrectOnceReviewer(correctionID: first.id)
    let worker = RecordingWorker()

    let result = try await OrchestrationCoordinator(
      store: store, scheduler: AgentResourceScheduler()
    )
    .run(worker: worker, reviewer: reviewer)

    #expect(result.phase == .passed)
    #expect(result.currentRound == 2)
    #expect(await worker.count(for: first.id) == 2)
    #expect(await worker.count(for: second.id) == 1)
    #expect(await reviewer.reviewCount == 2)
  }

  @Test("Checkpoint failure stops coordination before review and never advances memory")
  func checkpointFailureStopsAndRequiresRecovery() async throws {
    let fixture = fixtureURL()
    defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
    let writer = FailingCheckpointWriter(failAt: 4)
    let store = OrchestrationRunStore(fileURL: fixture, write: writer.write)
    _ = try await store.create(
      OrchestrationRun(
        objective: "Do not lose a completed worker", acceptanceCriteria: ["Durable result"],
        assignments: [OrchestrationAssignment(title: "Worker", expectedOutput: "Result")],
        reviewer: .simplicityAware(provider: .codex), permissionGrant: .workspaceWrite,
        spendPolicy: OrchestrationSpendPolicy(maximumWorkers: 1)))
    let reviewer = RecordingReviewer()
    await #expect(throws: (any Error).self) {
      try await OrchestrationCoordinator(store: store, scheduler: AgentResourceScheduler())
        .run(worker: RecordingWorker(), reviewer: reviewer)
    }
    #expect(await reviewer.reviewCount == 0)
    let memory = try #require(await store.current())
    #expect(memory.phase == .workers)
    #expect(memory.assignments[0].result == nil)
    let recovered = OrchestrationRunStore(fileURL: fixture)
    let durable = try #require(await recovered.current())
    #expect(durable.phase == memory.phase)
    #expect(durable.checkpointSequence == memory.checkpointSequence)
    #expect(durable.assignments == memory.assignments)
    let worker = RecordingWorker()
    let stopped = try await OrchestrationCoordinator(
      store: recovered, scheduler: AgentResourceScheduler()
    )
    .run(worker: worker, reviewer: reviewer)
    #expect(stopped.phase == .needsUser)
    #expect(await worker.executionCount == 0)
  }

  @Test("Failed create and transition do not publish uncommitted state")
  func failedWritesLeaveLastDurableCheckpoint() async throws {
    let fixture = fixtureURL()
    defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
    let contract = OrchestrationRun(
      objective: "Keep disk and memory aligned", acceptanceCriteria: ["No uncommitted state"],
      assignments: [OrchestrationAssignment(title: "Worker", expectedOutput: "Result")],
      reviewer: .simplicityAware(provider: .codex), permissionGrant: .workspaceWrite,
      spendPolicy: OrchestrationSpendPolicy(maximumWorkers: 1))
    let failedCreate = OrchestrationRunStore(
      fileURL: fixture,
      write: { _, _ in
        throw CocoaError(.fileWriteOutOfSpace)
      })
    await #expect(throws: (any Error).self) { try await failedCreate.create(contract) }
    #expect(try await failedCreate.current() == nil)
    let writer = FailingCheckpointWriter(failAt: 2)
    let store = OrchestrationRunStore(fileURL: fixture, write: writer.write)
    _ = try await store.create(contract)
    await #expect(throws: (any Error).self) { try await store.beginWorkers() }
    #expect(try await store.current() == contract)
    let durable = try #require(await OrchestrationRunStore(fileURL: fixture).current())
    #expect(durable.id == contract.id)
    #expect(durable.phase == contract.phase)
    #expect(durable.checkpointSequence == contract.checkpointSequence)
  }

  @Test("A worker result and its spend share one idempotent checkpoint")
  func resultAndSpendAreAtomic() async throws {
    let fixture = fixtureURL()
    defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
    let assignment = OrchestrationAssignment(title: "Worker", expectedOutput: "Result")
    let store = OrchestrationRunStore(fileURL: fixture)
    _ = try await store.create(
      OrchestrationRun(
        objective: "Account once", acceptanceCriteria: ["Spend committed with output"],
        assignments: [assignment], reviewer: .simplicityAware(provider: .codex),
        permissionGrant: .workspaceWrite, spendPolicy: OrchestrationSpendPolicy(maximumWorkers: 1)))
    _ = try await store.beginWorkers()
    let execution = UUID()
    _ = try await store.claimAssignment(assignmentID: assignment.id, executionID: execution)
    let first = try await store.recordWorkerResult(
      assignmentID: assignment.id, result: "Done", succeeded: true,
      executionID: execution, estimatedCost: 2)
    #expect(first.spendPolicy.effectiveKnownSpend == 2)
    let durable = try #require(await OrchestrationRunStore(fileURL: fixture).current())
    #expect(durable.assignments == first.assignments)
    #expect(durable.checkpointSequence == first.checkpointSequence)
    #expect(durable.spendPolicy == first.spendPolicy)
    let replay = try await store.recordWorkerResult(
      assignmentID: assignment.id, result: "Done", succeeded: true,
      executionID: execution, estimatedCost: 2)
    #expect(replay == first)
  }

  @Test("Corrupt checkpoints continue to fail until repaired")
  func corruptLoadDoesNotBecomeEmptyOnSecondRead() async throws {
    let fixture = fixtureURL()
    defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(
      at: fixture.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("bad json".utf8).write(to: fixture)
    let store = OrchestrationRunStore(fileURL: fixture)
    await #expect(throws: (any Error).self) { try await store.current() }
    await #expect(throws: (any Error).self) { try await store.current() }
  }

  @Test("Review checkpoint failures propagate without a false disagreement handoff")
  func reviewWriteFailureIsNotReviewerDisagreement() async throws {
    let fixture = fixtureURL()
    defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
    let writer = FailingCheckpointWriter(failAt: 5)
    let store = OrchestrationRunStore(fileURL: fixture, write: writer.write)
    _ = try await store.create(
      OrchestrationRun(
        objective: "Keep a failed review checkpoint visible",
        acceptanceCriteria: ["No false handoff"],
        assignments: [OrchestrationAssignment(title: "Worker", expectedOutput: "Result")],
        reviewer: .simplicityAware(provider: .codex), permissionGrant: .workspaceWrite,
        spendPolicy: OrchestrationSpendPolicy(maximumWorkers: 1)))
    await #expect(throws: (any Error).self) {
      try await OrchestrationCoordinator(store: store, scheduler: AgentResourceScheduler())
        .run(worker: RecordingWorker(), reviewer: RecordingReviewer())
    }
    let current = try #require(await store.current())
    #expect(current.phase == .review)
    #expect(current.handoff == nil)
    let durable = try #require(await OrchestrationRunStore(fileURL: fixture).current())
    #expect(durable.phase == current.phase)
    #expect(durable.checkpointSequence == current.checkpointSequence)
    #expect(durable.assignments == current.assignments)
  }

  @Test("Read permission failure does not cache an empty orchestration")
  func deniedReadCanRecoverAfterPermissionReturns() async throws {
    let fixture = fixtureURL()
    let root = fixture.deletingLastPathComponent()
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
      try? FileManager.default.removeItem(at: root)
    }
    let creator = OrchestrationRunStore(fileURL: fixture)
    let contract = OrchestrationRun(
      objective: "Recover readable state", acceptanceCriteria: ["No false empty run"],
      assignments: [OrchestrationAssignment(title: "Worker", expectedOutput: "Result")],
      reviewer: .simplicityAware(provider: .codex), permissionGrant: .workspaceWrite,
      spendPolicy: OrchestrationSpendPolicy(maximumWorkers: 1))
    _ = try await creator.create(contract)
    let reader = OrchestrationRunStore(fileURL: fixture)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)
    await #expect(throws: (any Error).self) { try await reader.current() }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    #expect(try await reader.current()?.id == contract.id)
  }

  private func fixtureURL() -> URL {
    FileManager.default.temporaryDirectory
      .appending(path: "otto-coordinator-\(UUID().uuidString)", directoryHint: .isDirectory)
      .appending(path: "run.json")
  }
}

private actor RecordingWorker: OrchestrationWorkerExecutor {
  private var active = 0
  private(set) var maximumConcurrency = 0
  private(set) var executionCount = 0
  private var counts: [UUID: Int] = [:]

  func execute(
    assignment: OrchestrationAssignment,
    contract: OrchestrationRun,
    executionID: UUID
  ) async throws -> OrchestrationWorkerOutput {
    active += 1
    maximumConcurrency = max(maximumConcurrency, active)
    executionCount += 1
    counts[assignment.id, default: 0] += 1
    try await Task.sleep(for: .milliseconds(10))
    active -= 1
    return OrchestrationWorkerOutput(
      result: "Completed \(assignment.title)",
      evidence: ["fixture://\(contract.currentRound)/\(executionID.uuidString)"],
      completedRevision: "revision-\(contract.currentRound)")
  }

  func count(for assignmentID: UUID) -> Int { counts[assignmentID, default: 0] }
}

private actor RecordingReviewer: OrchestrationReviewExecutor {
  private(set) var reviewCount = 0

  func review(contract: OrchestrationRun) -> OrchestrationReview {
    reviewCount += 1
    return OrchestrationReview(
      round: contract.currentRound,
      verdict: .pass,
      findings: [],
      simplicityFinding: "The result is appropriately small",
      evidence: ["review://\(contract.currentRound)"])
  }
}

private actor CorrectOnceReviewer: OrchestrationReviewExecutor {
  let correctionID: UUID
  private(set) var reviewCount = 0

  init(correctionID: UUID) { self.correctionID = correctionID }

  func review(contract: OrchestrationRun) -> OrchestrationReview {
    reviewCount += 1
    if contract.currentRound == 1 {
      return OrchestrationReview(
        round: 1,
        verdict: .correctionsRequired,
        findings: ["First output needs correction"],
        simplicityFinding: "Remove one layer",
        evidence: ["review://1"],
        correctionAssignmentIDs: [correctionID])
    }
    return OrchestrationReview(
      round: contract.currentRound,
      verdict: .pass,
      findings: [],
      simplicityFinding: "Correction is simple",
      evidence: ["review://2"])
  }
}

private struct WrongRoundReviewer: OrchestrationReviewExecutor {
  func review(contract: OrchestrationRun) -> OrchestrationReview {
    OrchestrationReview(
      round: contract.currentRound + 1,
      verdict: .pass,
      findings: [],
      simplicityFinding: "Conflicting round",
      evidence: ["review://wrong-round"])
  }
}

private final class FailingCheckpointWriter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  private let failAt: Int
  init(failAt: Int) { self.failAt = failAt }
  func write(_ data: Data, _ url: URL) throws {
    let fail = lock.withLock {
      count += 1
      return count == failAt
    }
    if fail { throw CocoaError(.fileWriteOutOfSpace) }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
  }
}
