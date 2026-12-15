import Foundation
import OttoModels
import OttoTools

// MARK: Scoped Ticket Cancellation & Control Tools

extension ApplicationServices {
  /// Registers Phase 3 ticket/bot control tools (`ticket.cancel` and `bot.interrupt`).
  func registerTicketControlTools() async throws {
    try await registry.register(
      TicketCancelTool { [weak self] input, context in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.toolCancelTicket(input, context: context)
      })
    try await registry.register(
      BotInterruptTool { [weak self] input, context in
        guard let self else { throw ToolRegistryError.invalidInput("Otto unavailable") }
        return try await self.toolInterruptBot(input, context: context)
      })
  }

  /// Cancels an open/in-progress ticket, records a `.cancelled` event with reason, actively
  /// interrupts the assignee's running turn if it is working on this ticket, and releases any
  /// held resource locks (auto-dispatching the next queued ticket).
  @discardableResult
  public func cancelTicket(
    id: UUID, reason: String? = nil, by actor: Ticket.Party = .person
  ) async throws -> Ticket {
    guard let current = tickets.ticket(id: id) else { throw TicketStore.TicketError.unknown }
    guard current.isOpen else {
      throw TicketStore.TicketError.wrongStatus(
        "\(current.label) is already \(current.status.rawValue).")
    }
    try authorizeTicketCancel(current, by: actor)

    let cleanReason = reason.map(TicketStore.clip).flatMap { $0.isEmpty ? nil : $0 }
    let wasDoing = current.status == .doing
    let activeNodeID =
      current.activeExecutionNodeID
      ?? current.assigneeProfileID.flatMap { nodeID(forProfile: $0) }
    let assigneeID = current.assigneeProfileID

    let cancelled = try tickets.update(id: id) { ticket in
      ticket.status = .cancelled
      ticket.closedAt = .now
      ticket.checking = nil
      ticket.awaitingGoAhead = nil
      ticket.waitingOnResources = nil
      ticket.question = nil
      ticket.events.append(
        Ticket.Event(
          kind: .cancelled,
          actor: actor,
          text: cleanReason ?? "Cancelled."))
    }

    // Actively interrupt the assignee's turn if it was running this ticket (never interrupt self),
    // and deactivate its isolated execution node so cancelled tickets never leak child processes.
    let isSelfCancel = assigneeID.map { actor == .bot($0) } ?? false
    if wasDoing, let nodeID = activeNodeID, !isSelfCancel {
      try? await interruptBotNode(nodeID)
    }
    if !isSelfCancel {
      await deactivateTicketExecutionNode(for: cancelled)
    }

    // Release any resource locks held by this ticket and start the next queued ticket.
    await dispatchQueuedTicketsForReleasedResources(of: cancelled)
    return cancelled
  }

  private func authorizeTicketCancel(_ ticket: Ticket, by actor: Ticket.Party) throws {
    if actor == .person { return }
    guard case .bot(let actorID) = actor else {
      if ticket.creator == actor { return }
      throw ToolRegistryError.invalidInput(
        "Only the person, the CEO, or whoever created \(ticket.label) can cancel it.")
    }
    if ticket.creator == actor { return }
    if let parentID = ticket.parentID,
      let parent = tickets.ticket(id: parentID),
      parent.assigneeProfileID == actorID || parent.creator == actor
    {
      return
    }
    if isCEO(actorID) {
      // CEO may cancel its own tickets or tickets assigned to its direct reports (or unassigned).
      if ticket.assigneeProfileID == nil || ticket.assigneeProfileID == actorID { return }
      if let assignee = ticket.assigneeProfileID, reportsToCEO(assignee) { return }
    }
    throw ToolRegistryError.invalidInput(
      "Only the person, the CEO, or whoever created \(ticket.label) can cancel it.")
  }

  /// Interrupts a live agent node (or invokes the test override when installed).
  func interruptBotNode(_ nodeID: UUID) async throws {
    if let override = botInterruptOverride {
      try await override(nodeID)
      return
    }
    try await interrupt(agentID: nodeID)
  }

  private func toolCancelTicket(
    _ input: TicketCancelInput, context: ToolContext
  ) async throws -> TicketOutput {
    let ticket = try resolveTicket(input.ticket)
    let cancelled = try await cancelTicket(
      id: ticket.id, reason: input.reason, by: ticketActor(context))
    return TicketOutput(
      tickets: [summary(cancelled, events: false)],
      note: "\(cancelled.label) is cancelled. Any running turn was stopped and locks were released."
    )
  }
}

public struct TicketCancelInput: Codable, Sendable {
  public var ticket: String
  public var reason: String?
  public init(ticket: String, reason: String? = nil) {
    self.ticket = ticket
    self.reason = reason
  }
}

public struct TicketCancelTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "ticket.cancel",
    description: """
      Cancels an open or in-progress Otto ticket, stops the assignee's active turn if it is \
      working on it, records the reason, and releases any resource locks so queued tickets can \
      start. Only the person, the CEO, or the ticket's creator can cancel it.
      """,
    inputSchema: .objectSchema(
      properties: [
        "ticket": .stringSchema(description: "The ticket's label, such as T-14"),
        "reason": .stringSchema(description: "Why the ticket is being cancelled"),
      ], required: ["ticket"]),
    outputSchema: .objectSchema(), requiredScopes: [.canvasWrite], riskLevel: .reversible)
  private let handler: @Sendable (TicketCancelInput, ToolContext) async throws -> TicketOutput
  public init(
    handler: @escaping @Sendable (TicketCancelInput, ToolContext) async throws -> TicketOutput
  ) { self.handler = handler }
  public func call(_ input: TicketCancelInput, context: ToolContext) async throws -> TicketOutput {
    try await handler(input, context)
  }
}
