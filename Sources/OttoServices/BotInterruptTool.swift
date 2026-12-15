import Foundation
import OttoModels
import OttoTools

// MARK: Scoped Bot Interrupt Tool (`bot.interrupt`)

public struct BotInterruptInput: Codable, Sendable {
  public var bot: String
  public var reason: String?

  public init(bot: String, reason: String? = nil) {
    self.bot = bot
    self.reason = reason
  }
}

public struct BotInterruptOutput: Codable, Sendable, Equatable {
  public var bot: String
  public var botID: UUID
  public var interrupted: Bool
  public var cancelledDeliveries: Int
  public var note: String

  public init(
    bot: String,
    botID: UUID,
    interrupted: Bool,
    cancelledDeliveries: Int,
    note: String
  ) {
    self.bot = bot
    self.botID = botID
    self.interrupted = interrupted
    self.cancelledDeliveries = cancelledDeliveries
    self.note = note
  }
}

public struct BotInterruptTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "bot.interrupt",
    description: """
      Interrupts another bot's active turn and cancels queued messages you sent it. Allowed only \
      when the target bot is currently working on a ticket or message you delegated (or when the \
      CEO interrupts a direct report's delegated work). Never interrupts an unrelated user DM turn.
      """,
    inputSchema: .objectSchema(
      properties: [
        "bot": .stringSchema(description: "Target bot's name, @handle, or profile ID"),
        "reason": .stringSchema(description: "Optional reason for interrupting"),
      ], required: ["bot"]),
    outputSchema: .objectSchema(), requiredScopes: [.agentControl], riskLevel: .reversible)

  private let handler: @Sendable (BotInterruptInput, ToolContext) async throws -> BotInterruptOutput

  public init(
    handler:
      @escaping @Sendable (BotInterruptInput, ToolContext) async throws -> BotInterruptOutput
  ) {
    self.handler = handler
  }

  public func call(_ input: BotInterruptInput, context: ToolContext) async throws
    -> BotInterruptOutput
  {
    try await handler(input, context)
  }
}

extension ApplicationServices {
  /// Ownership-checked interruption of another bot's active delegated work.
  ///
  /// Rules:
  /// - `.person` may interrupt any bot.
  /// - A bot may interrupt `target` ONLY if `target` is currently working on a `.doing` ticket
  ///   delegated by the caller (creator or parent ticket owner), OR a `.queued`/`.dispatching`/
  ///   active `.delivered` `bot.message` sent by the caller, OR if the caller is the CEO and
  ///   `target` is a direct report currently working on a delegated ticket (never an unrelated
  ///   user DM turn).
  public func interruptDelegatedBot(
    _ targetReference: String,
    reason: String? = nil,
    by actor: Ticket.Party,
    source: String = "agent"
  ) async throws -> BotInterruptOutput {
    let target = try resolveTicketBot(targetReference)
    let cleanReason = reason.map(TicketStore.clip).flatMap { $0.isEmpty ? nil : $0 }

    if case .bot(let callerID) = actor, callerID == target.id {
      throw ToolRegistryError.invalidInput("A bot cannot interrupt itself.")
    }

    let ownership = verifyInterruptOwnership(target: target, by: actor)
    guard ownership.allowed else {
      let senderID: UUID? =
        if case .bot(let id) = actor { id } else { nil }
      botAudit.record(
        BotInteractionAudit(
          kind: "bot.interrupt.rejected",
          senderProfileID: senderID,
          receiverProfileID: target.id,
          source: source,
          succeeded: false
        ))
      throw ToolRegistryError.invalidInput(
        "Cannot interrupt \(target.name): it is not currently working on a ticket or message you delegated."
      )
    }

    // Cancel any queued bot.message deliveries owned by this caller to the target.
    var cancelledDeliveries = 0
    if case .bot(let callerID) = actor {
      let callerName = Self.ticketPartyName(actor, profiles: agentProfiles.activeProfiles)
      let failReason =
        cleanReason.map { "Interrupted by \(callerName): \($0)" }
        ?? "Interrupted by \(callerName)."
      for delivery in botMessageDeliveries.queued(receiverProfileID: target.id)
      where delivery.senderProfileID == callerID {
        _ = try? botMessageDeliveries.markFailed(id: delivery.id, reason: failReason)
        cancelledDeliveries += 1
      }
    }

    let liveNodeID = ownership.nodeID ?? nodeID(forProfile: target.id)
    var interrupted = false
    if let liveNodeID {
      try await interruptBotNode(liveNodeID)
      interrupted = true
    }

    let senderID: UUID? =
      if case .bot(let id) = actor { id } else { nil }
    botAudit.record(
      BotInteractionAudit(
        kind: "bot.interrupt",
        senderProfileID: senderID,
        receiverProfileID: target.id,
        source: source,
        succeeded: interrupted || cancelledDeliveries > 0
      ))

    let note: String
    if interrupted && cancelledDeliveries > 0 {
      note =
        "Interrupted \(target.name) and cancelled \(cancelledDeliveries) queued message(s)."
    } else if interrupted {
      note = "Interrupted \(target.name)'s active turn."
    } else if cancelledDeliveries > 0 {
      note =
        "\(target.name) had no active turn; cancelled \(cancelledDeliveries) queued message(s)."
    } else {
      note = "\(target.name) had no active turn to interrupt."
    }

    return BotInterruptOutput(
      bot: target.name,
      botID: target.id,
      interrupted: interrupted,
      cancelledDeliveries: cancelledDeliveries,
      note: note
    )
  }

  private func verifyInterruptOwnership(
    target: AgentProfile, by actor: Ticket.Party
  ) -> (allowed: Bool, nodeID: UUID?) {
    if actor == .person {
      let activeTicketNodeID = tickets.all
        .filter { $0.status == .doing && $0.assigneeProfileID == target.id }
        .max(by: { $0.updatedAt < $1.updatedAt })?
        .activeExecutionNodeID
      return (true, activeTicketNodeID ?? nodeID(forProfile: target.id))
    }
    guard case .bot(let callerID) = actor else {
      return (false, nil)
    }

    // 1. Check active `.doing` tickets assigned to `target`.
    let activeTargetTickets = tickets.all.filter {
      $0.status == .doing && $0.assigneeProfileID == target.id
    }
    if let ownedTicket = activeTargetTickets.first(where: { ticket in
      if ticket.creator == .bot(callerID) { return true }
      if let parentID = ticket.parentID,
        let parent = tickets.ticket(id: parentID),
        parent.assigneeProfileID == callerID || parent.creator == .bot(callerID)
      {
        return true
      }
      // CEO may interrupt a direct report's active delegated ticket (created by a bot or CEO,
      // or any active ticket on its report — never an unrelated user DM with no ticket).
      if isCEO(callerID), reportsToCEO(target.id) {
        return true
      }
      return false
    }) {
      return (true, ownedTicket.activeExecutionNodeID ?? nodeID(forProfile: target.id))
    }

    // 2. Check queued, dispatching, or active delivered `bot.message` delegations from caller.
    let targetDeliveries = botMessageDeliveries.deliveries.filter {
      $0.receiverProfileID == target.id
    }
    let hasQueuedOrDispatching = targetDeliveries.contains {
      $0.senderProfileID == callerID && ($0.state == .queued || $0.state == .dispatching)
    }
    if hasQueuedOrDispatching {
      return (true, nodeID(forProfile: target.id))
    }

    // If the most recent delivery to `target` is from `callerID` (or from a report when CEO)
    // and was delivered recently (within the last 30 minutes), allow interrupting that delegated turn.
    if let latest =
      targetDeliveries
      .filter({ $0.state == .delivered })
      .max(by: { ($0.deliveredAt ?? $0.updatedAt) < ($1.deliveredAt ?? $1.updatedAt) }),
      latest.senderProfileID == callerID,
      Date.now.timeIntervalSince(latest.deliveredAt ?? latest.updatedAt) < 1_800
    {
      return (true, nodeID(forProfile: target.id))
    }

    return (false, nil)
  }

  func toolInterruptBot(
    _ input: BotInterruptInput, context: ToolContext
  ) async throws -> BotInterruptOutput {
    try await interruptDelegatedBot(
      input.bot,
      reason: input.reason,
      by: ticketActor(context),
      source: context.source.rawValue
    )
  }
}
