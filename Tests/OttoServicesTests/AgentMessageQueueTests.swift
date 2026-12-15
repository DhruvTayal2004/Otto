import Foundation
import OttoModels
import OttoRuntime
import Testing

@testable import OttoServices

@MainActor
@Suite("Queued conversation messages")
struct AgentMessageQueueTests {
  @MainActor
  final class Provider {
    var state: AgentLifecycleState = .working
    var sent: [String] = []
    var rejects = false
    var gate: CheckedContinuation<Void, Never>?
    var waits = false
    func queue(url: URL? = nil) -> AgentMessageQueue {
      AgentMessageQueue(
        url: url, state: { _ in self.state },
        send: { _, text in
          MainActor.assertIsolated()
          if self.waits { await withCheckedContinuation { self.gate = $0 } }
          try Task.checkCancellation()
          if self.rejects {
            throw AgentMessageQueue.DeliveryError.notAccepted("Rejected before send")
          }
          self.sent.append(text)
          self.state = .working
        })
    }
  }

  private func settle(_ condition: () -> Bool) async throws {
    for _ in 0..<500 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(2))
    }
    #expect(condition())
  }

  @Test func internalNoticesAreDeliveredButNeverShownAsQueuedDrafts() async throws {
    let p = Provider()
    let id = UUID()
    let q = p.queue()
    let notice =
      PromptSubmission.backgroundCompletionPrefix + "has finished.\n"
      + PromptSubmission.backgroundCompletionSuffix
    q.enqueue(agentID: id, text: notice)
    q.enqueue(agentID: id, text: "Continue please")
    #expect(q.messages[id]?.count == 2)
    #expect(q.visibleMessages(agentID: id).map(\.text) == ["Continue please"])
    p.state = .done
    q.observe(agentID: id, state: .done)
    try await settle { !p.sent.isEmpty }
    #expect(p.sent[0].contains(notice))
    #expect(PromptSubmission.visibleUserText(p.sent[0]) == "Continue please")
  }

  @Test func pendingMessagesMergeIntoOnePromptAndIgnoreDuplicateEvents() async throws {
    let p = Provider()
    let id = UUID()
    let other = UUID()
    let q = p.queue()
    q.enqueue(agentID: id, text: "first")
    q.enqueue(agentID: id, text: "second")
    q.enqueue(agentID: other, text: "other session")
    try await Task.sleep(for: .milliseconds(20))
    #expect(p.sent.isEmpty)
    p.state = .done
    q.observe(agentID: id, state: .done)
    q.observe(agentID: id, state: .done)
    let separator = AgentMessageQueue.mergedMessageSeparator
    try await settle { p.sent == ["first\(separator)second"] }
    try await Task.sleep(for: .milliseconds(20))
    #expect(p.sent.count == 1)
    #expect(q.messages[id, default: []].isEmpty)
    #expect(q.messages[other]?.map(\.text) == ["other session"])
    q.enqueue(agentID: id, text: "third")
    p.state = .done
    q.observe(agentID: id, state: .done)
    try await settle { p.sent.last == "third" }
  }

  @Test func slashCommandsAreNeverMergedWithOtherMessages() async throws {
    let p = Provider()
    let id = UUID()
    let q = p.queue()
    for text in ["one", "two", "/goal ship it", "three"] { q.enqueue(agentID: id, text: text) }
    let separator = AgentMessageQueue.mergedMessageSeparator
    for expected in ["one\(separator)two", "/goal ship it", "three"] {
      p.state = .done
      q.observe(agentID: id, state: .done)
      try await settle { p.sent.last == expected }
    }
    #expect(p.sent.count == 3)
  }

  @Test func failedMergedSendReturnsEveryMessageToTheFrontInOrder() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "queue.json")
    let p = Provider()
    let id = UUID()
    p.rejects = true
    let q = p.queue(url: url)
    q.enqueue(agentID: id, text: "a")
    q.enqueue(agentID: id, text: "b")
    q.enqueue(agentID: id, text: "c")
    p.state = .done
    q.observe(agentID: id, state: .done)
    try await settle { q.errors[id] != nil }
    #expect(q.messages[id]?.map(\.text) == ["a", "b", "c"])
    #expect(q.paused.contains(id))
    #expect(q.errors[id]?.contains("queued messages") == true)
    #expect(p.queue(url: url).messages[id]?.map(\.text) == ["a", "b", "c"])
    q.enqueue(agentID: id, text: "d")
    p.rejects = false
    q.resume(id)
    let separator = AgentMessageQueue.mergedMessageSeparator
    try await settle { p.sent == [["a", "b", "c", "d"].joined(separator: separator)] }
  }

  @Test func interruptionPausesUntilExplicitResumeAndRemovalWorks() async throws {
    let p = Provider()
    let id = UUID()
    let q = p.queue()
    q.enqueue(agentID: id, text: "remove")
    q.enqueue(agentID: id, text: "keep")
    q.remove(agentID: id, messageID: try #require(q.messages[id]?.first?.id))
    q.pause(id)
    p.state = .interrupted
    q.observe(agentID: id, state: .interrupted)
    p.state = .done
    q.observe(agentID: id, state: .done)
    try await Task.sleep(for: .milliseconds(20))
    #expect(p.sent.isEmpty)
    q.resume(id)
    try await settle { p.sent == ["keep"] }
  }

  @Test func failedSendRetainsMessageAndPauses() async throws {
    let p = Provider()
    let id = UUID()
    p.state = .done
    p.rejects = true
    let q = p.queue()
    q.enqueue(agentID: id, text: "retry me")
    try await settle { q.errors[id] != nil }
    #expect(q.messages[id]?.map(\.text) == ["retry me"])
    #expect(q.paused.contains(id))
    p.rejects = false
    q.resume(id)
    try await settle { p.sent == ["retry me"] }
  }

  @Test func stopDuringPreparationPreventsSend() async throws {
    let p = Provider()
    let id = UUID()
    p.state = .done
    p.waits = true
    let q = p.queue()
    q.enqueue(agentID: id, text: "still pending")
    try await settle { p.gate != nil }
    q.pause(id)
    p.gate?.resume()
    try await settle { q.messages[id]?.count == 1 }
    #expect(p.sent.isEmpty)
    #expect(q.paused.contains(id))
  }

  @Test func restoredQueuesArePausedAndRetainInFlightMessage() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "queue.json")
    let id = UUID()
    let p = Provider()
    p.state = .done
    p.waits = true
    let q = p.queue(url: url)
    q.enqueue(agentID: id, text: "preparing")
    try await settle { p.gate != nil }
    q.enqueue(agentID: id, text: "next")
    let restored = p.queue(url: url)
    #expect(restored.messages[id]?.map(\.text) == ["preparing", "next"])
    #expect(restored.paused.contains(id))
    q.pause(id)
    p.gate?.resume()
    try await settle { q.messages[id]?.count == 2 }
  }

  @Test func failedDurableAdmissionNeverDispatchesOrLosesDraft() async throws {
    let id = UUID()
    var sent = false
    let q = AgentMessageQueue(
      url: URL(fileURLWithPath: "/unused/queue.json"), state: { _ in .done },
      send: { _, _ in sent = true },
      write: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
    #expect(!q.enqueue(agentID: id, text: "Keep this draft"))
    try await Task.sleep(for: .milliseconds(20))
    #expect(!sent)
    #expect(q.visibleMessages(agentID: id).isEmpty)
    #expect(q.errors[id] != nil)
  }

  @Test func failedClaimCheckpointStopsBeforeProviderIsCalled() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "queue.json")
    let id = UUID()
    let provider = Provider()
    var sent = false
    var writes = 0
    let q = AgentMessageQueue(
      url: url, state: { _ in provider.state }, send: { _, _ in sent = true },
      write: { data, url in
        writes += 1
        if writes == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
      })
    #expect(q.enqueue(agentID: id, text: "First"))
    provider.state = .done
    q.observe(agentID: id, state: .done)
    try await settle { q.errors[id] != nil }
    #expect(!sent)
    #expect(q.messages[id]?.map(\.text) == ["First"])
    let restored = AgentMessageQueue(url: url, state: { _ in .done }, send: { _, _ in })
    #expect(restored.messages[id]?.map(\.text) == ["First"])
    #expect(restored.uncertainMessageIDs.isEmpty)
  }

  @Test func acceptedDeliveryWithFailedCleanupIsNotReplayedAfterRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "queue.json")
    let id = UUID()
    var sends = 0
    var writes = 0
    let q = AgentMessageQueue(
      url: url, state: { _ in .done }, send: { _, _ in sends += 1 },
      write: { data, url in
        writes += 1
        if writes == 3 { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
      })
    #expect(q.enqueue(agentID: id, text: "May have run"))
    try await settle { q.errors[id] != nil }
    #expect(sends == 1)
    let restored = AgentMessageQueue(
      url: url, state: { _ in .done }, send: { _, _ in sends += 1 })
    #expect(restored.uncertainMessageIDs.count == 1)
    restored.resume(id)
    try await Task.sleep(for: .milliseconds(20))
    #expect(sends == 1)
    #expect(restored.paused.contains(id))
    #expect(restored.errors[id]?.contains("may already have been accepted") == true)
    restored.remove(agentID: id, messageID: try #require(restored.messages[id]?.first?.id))
    #expect(restored.uncertainMessageIDs.isEmpty)
  }

  @Test func corruptQueueIsPreservedAndRejectsNewAdmission() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appending(path: "queue.json")
    let corrupt = Data("{broken".utf8)
    try corrupt.write(to: url)
    var sent = false
    let q = AgentMessageQueue(url: url, state: { _ in .done }, send: { _, _ in sent = true })
    #expect(q.persistenceError != nil)
    #expect(!q.enqueue(agentID: UUID(), text: "New work"))
    #expect(try Data(contentsOf: url) == corrupt)
    #expect(!sent)
  }

  @Test func legacyQueueLoadsAndFailedCancellationKeepsTheEntry() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appending(path: "queue.json")
    let id = UUID()
    let message = AgentMessageQueue.Message(id: UUID(), text: "Legacy")
    try JSONEncoder().encode([id: [message]]).write(to: url)
    let q = AgentMessageQueue(
      url: url, state: { _ in .done }, send: { _, _ in },
      write: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
    #expect(q.messages[id] == [message])
    q.remove(agentID: id, messageID: message.id)
    #expect(q.messages[id] == [message])
    #expect(q.clearVisible(agentID: id) == 0)
    #expect(q.messages[id] == [message])
  }

  @Test func ambiguousProviderErrorRequiresVerificationInsteadOfRetry() async throws {
    let id = UUID()
    var sends = 0
    let q = AgentMessageQueue(
      state: { _ in .done },
      send: { _, _ in
        sends += 1
        throw CocoaError(.fileReadUnknown)
      })
    #expect(q.enqueue(agentID: id, text: "Possibly accepted"))
    try await settle { q.errors[id] != nil }
    q.resume(id)
    try await Task.sleep(for: .milliseconds(20))
    #expect(sends == 1)
    #expect(q.uncertainMessageIDs.count == 1)
  }

  @Test func cancellationAfterAcceptanceCannotReplayAutomatically() async throws {
    let id = UUID()
    var sends = 0
    let q = AgentMessageQueue(
      state: { _ in .done },
      send: { _, _ in
        sends += 1
        throw CancellationError()
      })
    #expect(q.enqueue(agentID: id, text: "Accepted before cancellation"))
    try await settle { q.paused.contains(id) }
    let messageID = try #require(q.messages[id]?.first?.id)
    q.remove(agentID: UUID(), messageID: messageID)
    #expect(q.uncertainMessageIDs.contains(messageID))
    q.resume(id)
    try await Task.sleep(for: .milliseconds(20))
    #expect(sends == 1)
    #expect(q.uncertainMessageIDs.count == 1)
  }

  @Test func deniedQueueReadCannotOverwriteSavedWorkAfterPermissionReturns() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appending(path: "queue.json")
    let id = UUID()
    let saved = try JSONEncoder().encode([
      id: [AgentMessageQueue.Message(id: UUID(), text: "Saved")]
    ])
    try saved.write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)
    let q = AgentMessageQueue(url: url, state: { _ in .done }, send: { _, _ in })
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    #expect(q.persistenceError != nil)
    #expect(!q.enqueue(agentID: id, text: "New work"))
    #expect(try Data(contentsOf: url) == saved)
  }

}
