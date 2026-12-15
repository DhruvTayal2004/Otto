import Combine
import Foundation
import OttoModels
import OttoRuntime

/// App-owned FIFO queues survive navigation. Restored queues require an explicit resume.
/// When the agent becomes ready, every pending message is sent together as one prompt, in
/// order, so several messages typed during a long turn cost one new turn rather than one each.
/// Slash commands are the exception: each is sent on its own because the command parser reads
/// the whole prompt.
@MainActor
public final class AgentMessageQueue: ObservableObject {
  public enum DeliveryError: Error {
    case notAccepted(String)
  }
  public struct Message: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let text: String
  }

  private struct Checkpoint: Codable {
    var version = 1
    var pending: [UUID: [Message]]
    var inFlight: [UUID: [Message]]
    var uncertain: Set<UUID>
  }

  @Published public private(set) var messages: [UUID: [Message]] = [:]
  @Published public private(set) var paused: Set<UUID> = []
  @Published public private(set) var errors: [UUID: String] = [:]
  @Published public private(set) var persistenceError: String?
  @Published public private(set) var uncertainMessageIDs: Set<UUID> = []
  private var claimed: [UUID: [Message]] = [:]
  private var tasks: [UUID: Task<Void, Never>] = [:]
  private let url: URL?
  private let state: @MainActor (UUID) async -> AgentLifecycleState?
  private let send: @MainActor (UUID, String) async throws -> Void
  private let write: @MainActor (Data, URL) throws -> Void
  private var loadFailed = false

  public init(
    url: URL? = nil,
    state: @escaping @MainActor (UUID) async -> AgentLifecycleState?,
    send: @escaping @MainActor (UUID, String) async throws -> Void,
    write: @escaping @MainActor (Data, URL) throws -> Void = { data, url in
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
    }
  ) {
    self.url = url
    self.state = state
    self.send = send
    self.write = write
    if let url {
      do {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        if let saved = try? decoder.decode(Checkpoint.self, from: data) {
          guard saved.version == 1 else { throw CocoaError(.coderReadCorrupt) }
          messages = saved.pending
          uncertainMessageIDs = saved.uncertain
          for (id, batch) in saved.inFlight {
            messages[id, default: []].insert(contentsOf: batch, at: 0)
            uncertainMessageIDs.formUnion(batch.map(\.id))
          }
        } else {
          messages = try decoder.decode([UUID: [Message]].self, from: data)
        }
        paused = Set(messages.filter { !$0.value.isEmpty }.keys)
        for id in paused where hasUncertain(id) { errors[id] = Self.uncertainNotice }
      } catch let error as CocoaError
        where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
      {
        // A missing file is an empty queue; an unreadable file must never be treated as one.
      } catch {
        loadFailed = true
        persistenceError =
          "Saved queue could not be read. The original file has been preserved: \(error.localizedDescription)"
      }
    }
  }

  @discardableResult
  public func enqueue(agentID: UUID, text: String) -> Bool {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
    let message = Message(id: UUID(), text: text)
    messages[agentID, default: []].append(message)
    guard persist(agentID) else {
      messages[agentID]?.removeAll { $0.id == message.id }
      paused.insert(agentID)
      return false
    }
    schedule(agentID)
    return true
  }

  /// Pending internal notices still dispatch and persist, but never appear as user drafts.
  public func visibleMessages(agentID: UUID) -> [Message] {
    messages[agentID, default: []].compactMap { message in
      guard let text = PromptSubmission.visibleUserText(message.text) else {
        return uncertainMessageIDs.contains(message.id)
          ? Message(id: message.id, text: "Background completion notice with uncertain delivery")
          : nil
      }
      return Message(id: message.id, text: text)
    }
  }

  /// True while at least one queued or in-flight message is waiting for `agentID`.
  public func hasPending(agentID: UUID) -> Bool {
    messages[agentID]?.isEmpty == false || claimed[agentID]?.isEmpty == false
  }

  /// Number of user-visible queued prompts waiting for `agentID`.
  public func pendingVisibleCount(agentID: UUID) -> Int {
    visibleMessages(agentID: agentID).count
  }

  public func remove(agentID: UUID, messageID: UUID) {
    // A claimed item is already being dispatched; it is no longer in the pending list.
    guard messages[agentID]?.contains(where: { $0.id == messageID }) == true else { return }
    let previous = messages[agentID]
    let previousUncertain = uncertainMessageIDs
    messages[agentID]?.removeAll { $0.id == messageID }
    uncertainMessageIDs.remove(messageID)
    guard persist(agentID) else {
      messages[agentID] = previous
      uncertainMessageIDs = previousUncertain
      paused.insert(agentID)
      return
    }
    if messages[agentID]?.isEmpty != false, claimed[agentID]?.isEmpty != false {
      paused.remove(agentID)
      errors[agentID] = nil
    }
  }

  /// Removes all user-visible queued messages for `agentID` while leaving internal notices intact.
  @discardableResult
  public func clearVisible(agentID: UUID) -> Int {
    guard var existing = messages[agentID], !existing.isEmpty else { return 0 }
    let original = existing
    let before = existing.count
    let previousUncertain = uncertainMessageIDs
    existing.removeAll {
      PromptSubmission.visibleUserText($0.text) != nil || uncertainMessageIDs.contains($0.id)
    }
    let removed = before - existing.count
    guard removed > 0 else { return 0 }
    messages[agentID] = existing.isEmpty ? nil : existing
    let retained = Set(existing.map(\.id))
    uncertainMessageIDs.subtract(original.map(\.id).filter { !retained.contains($0) })
    guard persist(agentID) else {
      messages[agentID] = original
      uncertainMessageIDs = previousUncertain
      paused.insert(agentID)
      return 0
    }
    if messages[agentID]?.isEmpty != false, claimed[agentID]?.isEmpty != false {
      paused.remove(agentID)
      errors[agentID] = nil
    }
    return removed
  }

  public func pause(_ agentID: UUID) {
    guard messages[agentID]?.isEmpty == false || claimed[agentID]?.isEmpty == false else { return }
    paused.insert(agentID)
    tasks[agentID]?.cancel()
  }

  public func pauseAll() {
    for id in Set(messages.keys).union(tasks.keys) { pause(id) }
  }

  public func resume(_ agentID: UUID) {
    guard !hasUncertain(agentID) else {
      errors[agentID] = Self.uncertainNotice
      paused.insert(agentID)
      return
    }
    guard persist(agentID) else { return }
    paused.remove(agentID)
    errors[agentID] = nil
    schedule(agentID, restarting: true)
  }

  public func observe(agentID: UUID, state: AgentLifecycleState) {
    switch state {
    case .failed, .interrupted, .stopped: pause(agentID)
    case .done, .idle: schedule(agentID)
    default: break
    }
  }

  private func schedule(_ agentID: UUID, restarting: Bool = false) {
    guard tasks[agentID] == nil, !paused.contains(agentID),
      messages[agentID]?.isEmpty == false
    else { return }
    tasks[agentID] = Task { [weak self] in
      guard let self else { return }
      var delivered = false
      defer {
        self.tasks[agentID] = nil
        if delivered {
          self.schedule(agentID)
        } else if Task.isCancelled && !self.paused.contains(agentID) {
          self.schedule(agentID, restarting: true)
        }
      }
      let current = await self.state(agentID)
      guard !Task.isCancelled, !self.paused.contains(agentID) else { return }
      let ready =
        current == .idle || current == .done
        || (restarting
          && (current == nil || current == .interrupted
            || current == .stopped || current == .failed))
      guard ready, let pending = self.messages[agentID], !pending.isEmpty else { return }
      let batch = Self.batch(pending)
      self.claimed[agentID] = batch
      self.messages[agentID]?.removeFirst(batch.count)
      guard self.persist(agentID) else {
        self.claimed[agentID] = nil
        self.messages[agentID, default: []].insert(contentsOf: batch, at: 0)
        self.paused.insert(agentID)
        return
      }
      // Keep the claimed messages on disk until the provider accepts them.
      do {
        try await self.send(agentID, Self.prompt(joining: batch))
        self.claimed[agentID] = nil
        if self.persist(agentID) {
          delivered = true
        } else {
          self.messages[agentID, default: []].insert(contentsOf: batch, at: 0)
          self.uncertainMessageIDs.formUnion(batch.map(\.id))
          self.errors[agentID] = Self.uncertainNotice
          self.paused.insert(agentID)
        }
      } catch {
        self.claimed[agentID] = nil
        self.messages[agentID, default: []].insert(contentsOf: batch, at: 0)
        self.paused.insert(agentID)
        if case DeliveryError.notAccepted(let reason) = error {
          self.errors[agentID] =
            "Could not send queued \(batch.count == 1 ? "message" : "messages"): \(reason)"
        } else {
          self.uncertainMessageIDs.formUnion(batch.map(\.id))
          self.errors[agentID] = Self.uncertainNotice
        }
        self.persist(agentID)
      }
    }
  }

  /// Separates merged messages so the agent can tell where one ends and the next begins.
  public nonisolated static let mergedMessageSeparator = PromptSubmission.queuedMessageSeparator

  /// The leading run of messages to send as one prompt: everything up to the next slash command,
  /// or a single slash command on its own.
  nonisolated static func batch(_ pending: [Message]) -> [Message] {
    guard let first = pending.first else { return [] }
    if isSlashCommand(first.text) { return [first] }
    return Array(pending.prefix { !isSlashCommand($0.text) })
  }

  nonisolated static func prompt(joining batch: [Message]) -> String {
    batch.map(\.text).joined(separator: mergedMessageSeparator)
  }

  private nonisolated static func isSlashCommand(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
  }

  private static let uncertainNotice =
    "A previous delivery may already have been accepted. Verify the conversation, then remove these queued messages before resuming."

  private func hasUncertain(_ agentID: UUID) -> Bool {
    messages[agentID, default: []].contains { uncertainMessageIDs.contains($0.id) }
  }

  @discardableResult
  private func persist(_ agentID: UUID) -> Bool {
    guard !loadFailed else {
      errors[agentID] = persistenceError
      return false
    }
    guard let url else { return true }
    do {
      let saved = Checkpoint(pending: messages, inFlight: claimed, uncertain: uncertainMessageIDs)
      try write(JSONEncoder().encode(saved), url)
      persistenceError = nil
      return true
    } catch {
      errors[agentID] = "Queue could not be saved: \(error.localizedDescription)"
      persistenceError = errors[agentID]
      return false
    }
  }
}
