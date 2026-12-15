import Foundation
import OttoRuntime
import Testing

@Suite("Agent resource scheduler priority ordering")
struct AgentResourceSchedulerPriorityTests {
  @Test("Queued workers admit by priority (userInteractive > delegated > routine) with FIFO ties")
  func admitsByPriorityAndPreservesFIFO() async throws {
    let scheduler = AgentResourceScheduler(
      configuration: .init(nominalLimit: 1, elevatedLimit: 1, criticalLimit: 1))
    let active = UUID()
    let routine1 = UUID()
    let routine2 = UUID()
    let delegated1 = UUID()
    let delegated2 = UUID()
    let interactive1 = UUID()
    let interactive2 = UUID()

    try await scheduler.acquire(active)

    let order = AdmissionOrder()

    func enqueue(_ id: UUID, priority: AgentResourcePriority) async throws -> Task<Void, any Error>
    {
      let task = Task {
        try await scheduler.acquire(id, priority: priority)
        await order.record(id)
      }
      try await waitForQueued(id, in: scheduler)
      return task
    }

    let r1 = try await enqueue(routine1, priority: .routine)
    let r2 = try await enqueue(routine2, priority: .routine)
    let d1 = try await enqueue(delegated1, priority: .delegated)
    let d2 = try await enqueue(delegated2, priority: .delegated)
    let u1 = try await enqueue(interactive1, priority: .userInteractive)
    let u2 = try await enqueue(interactive2, priority: .userInteractive)

    let snapshot = await scheduler.snapshot()
    #expect(
      snapshot.queued == [
        interactive1, interactive2, delegated1, delegated2, routine1, routine2,
      ])

    await scheduler.release(active)
    try await u1.value
    await scheduler.release(interactive1)
    try await u2.value
    await scheduler.release(interactive2)
    try await d1.value
    await scheduler.release(delegated1)
    try await d2.value
    await scheduler.release(delegated2)
    try await r1.value
    await scheduler.release(routine1)
    try await r2.value
    await scheduler.release(routine2)

    let recorded = await order.values()
    #expect(
      recorded == [
        interactive1, interactive2, delegated1, delegated2, routine1, routine2,
      ])
  }
}

private actor AdmissionOrder {
  private var ids: [UUID] = []
  func record(_ id: UUID) { ids.append(id) }
  func values() -> [UUID] { ids }
}

private func waitForQueued(_ id: UUID, in scheduler: AgentResourceScheduler) async throws {
  let deadline = ContinuousClock.now + .seconds(5)
  while ContinuousClock.now < deadline {
    if await scheduler.snapshot().queued.contains(id) { return }
    try await Task.sleep(for: .milliseconds(5))
  }
  Issue.record("Timed out waiting for \(id) to enter scheduler queue")
}
