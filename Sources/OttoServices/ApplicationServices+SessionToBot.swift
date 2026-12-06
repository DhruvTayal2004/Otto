import Foundation
import OttoMemory
import OttoModels
import OttoRuntime
import OttoTools

/// What Otto proposes when a one-off session becomes a saved bot. Name, job title and
/// instructions are drafts the person edits; the launch settings are the session's own.
public struct SessionBotDraft: Sendable, Equatable {
  public var sessionID: UUID
  public var sessionName: String
  public var name: String
  public var jobTitle: String
  public var instructions: String
  /// Compact record of the session's conversation, saved to the new bot's notes.
  public var historySummary: String
  public var provider: AgentProvider
  public var accountID: UUID?
  public var model: String?
  public var effort: String?
  public var permissionMode: String
  public var executionStrategy: AgentExecutionStrategy
  public var workingDirectory: String
}

public struct SessionBotConversionRequest: Sendable {
  public var sessionID: UUID
  public var name: String
  public var jobTitle: String
  public var instructions: String
  public var historySummary: String
  /// Closes the original session after the bot is saved. Off unless the person asks.
  public var closeOriginal: Bool

  public init(
    sessionID: UUID,
    name: String,
    jobTitle: String,
    instructions: String,
    historySummary: String,
    closeOriginal: Bool = false
  ) {
    self.sessionID = sessionID
    self.name = name
    self.jobTitle = jobTitle
    self.instructions = instructions
    self.historySummary = historySummary
    self.closeOriginal = closeOriginal
  }

  public init(draft: SessionBotDraft, closeOriginal: Bool = false) {
    self.init(
      sessionID: draft.sessionID,
      name: draft.name,
      jobTitle: draft.jobTitle,
      instructions: draft.instructions,
      historySummary: draft.historySummary,
      closeOriginal: closeOriginal
    )
  }
}

public enum SessionBotConversionError: Error, LocalizedError, Equatable, Sendable {
  case notASession
  case noLaunchSettings
  case unsupportedProvider

  public var errorDescription: String? {
    switch self {
    case .notASession: "That is not a one-off session. Saved bots are already bots."
    case .noLaunchSettings: "This session has no saved launch settings to copy."
    case .unsupportedProvider: "Terminal sessions cannot become bots. Bots need a coding agent."
    }
  }
}

/// Drafts a bot from a session's conversation without a model call, so the result is the same
/// every time and works offline. The person edits the draft before anything is saved.
public enum SessionBotDrafting {
  public struct Message: Sendable, Equatable {
    public var isUser: Bool
    public var text: String
    public var createdAt: Date

    public init(isUser: Bool, text: String, createdAt: Date = .now) {
      self.isUser = isUser
      self.text = text
      self.createdAt = createdAt
    }
  }

  public static let nameLimit = 80
  public static let jobTitleLimit = 80
  /// Bot notes share a 4,000-character vault; the summary leaves room for the bot's own notes.
  public static let historyCharacterBudget = 2_400
  static let standingInstructionLimit = 8
  static let quoteLimit = 300

  private static let standingCues = [
    "always", "never", "from now on", "going forward", "every time", "each time", "whenever",
    "make sure", "remember", "don't", "do not", "prefer", "only ", "must ",
  ]

  /// The conversation as the person saw it: prose turns only, no tool chatter or hidden prompts.
  public static func messages(from transcript: [AgentTranscriptEntry]) -> [Message] {
    transcript.compactMap { entry in
      guard entry.kind == .text, entry.role != .activity else { return nil }
      let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty, !PromptSubmission.isHiddenControlPrompt(text) else { return nil }
      return Message(isUser: entry.role == .user, text: text, createdAt: entry.createdAt)
    }
  }

  public static func jobTitle(workTitle: String?, sessionName: String, messages: [Message])
    -> String
  {
    // The first request is what the session was for; the work title follows the latest prompt,
    // which is often a passing instruction ("hand coding to OpenCode").
    let candidates = [
      messages.first(where: \.isUser).map {
        AgentWorkTitleGenerator.deterministicTitle(for: $0.text)
      },
      workTitle,
      sessionName,
    ]
    let title =
      candidates.lazy
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty } ?? "Ongoing work"
    return clipped(title, to: jobTitleLimit)
  }

  /// The first request sets the job; later user turns that read as rules ("always…", "never…")
  /// are kept as standing instructions. Lines holding secrets are dropped.
  public static func standingInstructions(_ messages: [Message]) -> [String] {
    let userTurns = messages.filter(\.isUser).map(\.text)
    guard let brief = userTurns.first else { return [] }
    let rules = userTurns.dropFirst().filter { text in
      let lower = text.lowercased()
      return standingCues.contains(where: lower.contains)
    }
    var seen = Set<String>()
    return ([brief] + rules)
      .map { singleLine(clipped($0, to: quoteLimit)) }
      .filter { MemorySecretScanner.firstSecretMarker(in: $0) == nil }
      .filter { seen.insert($0.lowercased()).inserted }
      .prefix(standingInstructionLimit)
      .map { $0 }
  }

  public static func instructions(
    name: String, jobTitle: String, sessionName: String, messages: [Message]
  ) -> String {
    var sections = [
      "You are \(name), responsible for \(jobTitle).",
      "You began as the one-off session \"\(sessionName)\" and were saved as a bot so this work "
        + "can continue. Your notes hold a summary of that session; pick up where it left off.",
    ]
    let standing = standingInstructions(messages)
    if !standing.isEmpty {
      sections.append(
        "Standing instructions from the user:\n"
          + standing.map { "- \($0)" }.joined(separator: "\n"))
    }
    sections.append(
      "Work toward concrete outcomes, keep the user informed when a decision is genuinely needed, "
        + "and never expand your permissions or connected-app access on your own.")
    return sections.joined(separator: "\n\n")
  }

  /// A bounded record of the session: the first request plus as many of the latest turns as fit.
  /// Lines a bot note would reject (prompt-injection phrasing, secrets) are left out.
  public static func historySummary(
    sessionName: String,
    messages: [Message],
    budget: Int = historyCharacterBudget
  ) -> String {
    let header: String
    if let first = messages.first?.createdAt, let last = messages.last?.createdAt {
      header =
        "Carried over from the session \"\(sessionName)\" (\(messages.count) messages, "
        + "\(dayString(first)) to \(dayString(last)))."
    } else {
      return clipped(
        "Carried over from the session \"\(sessionName)\". It had no conversation yet.", to: budget)
    }
    var lines = [header]
    if let brief = messages.first(where: \.isUser) {
      lines.append(contentsOf: acceptable(["First request: " + quote(brief.text)]))
    }
    let fixed = lines.joined(separator: "\n").count
    var recent: [String] = []
    var used = fixed + "\nLatest turns:".count
    for message in messages.reversed() {
      guard
        let line = acceptable([(message.isUser ? "User: " : "Assistant: ") + quote(message.text)])
          .first
      else { continue }
      guard used + line.count + 1 <= budget else { break }
      recent.append(line)
      used += line.count + 1
    }
    if !recent.isEmpty {
      lines.append("Latest turns:")
      lines.append(contentsOf: recent.reversed())
    }
    return clipped(lines.joined(separator: "\n"), to: budget)
  }

  /// Keeps the session name unless a saved bot already uses it.
  public static func uniqueName(_ base: String, taken: (String) -> Bool) -> String {
    let trimmed = clipped(base.trimmingCharacters(in: .whitespacesAndNewlines), to: nameLimit)
    let root = trimmed.isEmpty ? "New bot" : trimmed
    if !taken(root) { return root }
    for suffix in ["bot"] + (2...50).map(String.init) {
      let candidate = clipped(root, to: nameLimit - suffix.count - 1) + " " + suffix
      if !taken(candidate) { return candidate }
    }
    return clipped(root, to: nameLimit - 9) + " " + String(UUID().uuidString.prefix(8))
  }

  private static func acceptable(_ lines: [String]) -> [String] {
    lines.filter {
      BotPromptInjectionScanner.firstStrictHit(in: $0) == nil
        && MemorySecretScanner.firstSecretMarker(in: $0) == nil
    }
  }

  private static func quote(_ text: String) -> String {
    singleLine(clipped(text, to: quoteLimit))
  }

  private static func singleLine(_ text: String) -> String {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }.joined(separator: " ")
  }

  static func clipped(_ text: String, to limit: Int) -> String {
    guard text.count > limit else { return text }
    return String(text.prefix(max(0, limit - 1))).trimmingCharacters(in: .whitespaces) + "…"
  }

  private static func dayString(_ date: Date) -> String {
    date.formatted(.iso8601.year().month().day())
  }
}

extension ApplicationServices {
  /// Where a profile's sessions start: its saved folder while that folder still exists,
  /// otherwise the workspace.
  func launchDirectory(for profile: AgentProfile?) -> String {
    guard
      let path = profile?.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
      !path.isEmpty
    else { return workspacePath }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else { return workspacePath }
    return path
  }

  /// Drafts a bot from a session in the Sessions list. Reads a dormant session's saved
  /// conversation from disk when it is not running. `name` replaces the default (the session's
  /// own name, made unique among saved bots).
  public func sessionBotDraft(sessionID: UUID, name requestedName: String? = nil) async throws
    -> SessionBotDraft
  {
    let (node, definition) = try convertibleSession(sessionID)
    let snapshot: AgentRuntimeSnapshot?
    if let live = fleet[sessionID], !live.transcript.isEmpty {
      snapshot = live
    } else {
      snapshot = await dormantAgentSnapshot(sessionID)
    }
    let messages = SessionBotDrafting.messages(from: snapshot?.transcript ?? [])
    let sessionName = node.displayName
    let requested = requestedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let name =
      requested.isEmpty
      ? SessionBotDrafting.uniqueName(sessionName) { [agentProfiles] candidate in
        agentProfiles.exactMatch(name: candidate) != nil
      } : requested
    let jobTitle = SessionBotDrafting.jobTitle(
      workTitle: node.workTitle, sessionName: sessionName, messages: messages)
    return SessionBotDraft(
      sessionID: sessionID,
      sessionName: sessionName,
      name: name,
      jobTitle: jobTitle,
      instructions: SessionBotDrafting.instructions(
        name: name, jobTitle: jobTitle, sessionName: sessionName, messages: messages),
      historySummary: SessionBotDrafting.historySummary(
        sessionName: sessionName, messages: messages),
      provider: definition.provider,
      accountID: definition.accountID,
      model: definition.model,
      effort: definition.effort,
      permissionMode: definition.permissionMode,
      executionStrategy: definition.effectiveExecutionStrategy,
      workingDirectory: definition.workingDirectory
    )
  }

  /// Saves a bot that launches exactly like the session: same harness, account, model, effort,
  /// permission mode, execution strategy and folder. The session's summary becomes the bot's
  /// first note so its canonical channel knows what it was doing. The session itself is kept
  /// unless `closeOriginal` is set.
  @discardableResult
  public func convertSessionToBot(_ request: SessionBotConversionRequest) async throws
    -> AgentProfile
  {
    // Re-read the session now: its settings may have changed since the draft was made.
    let (_, definition) = try convertibleSession(request.sessionID)
    let accountID = definition.accountID.flatMap { providerAccounts.account(id: $0)?.id }
    let profile = try createBot(
      BotCreationRequest(
        name: request.name,
        responsibility: request.jobTitle,
        instructions: request.instructions,
        provider: definition.provider,
        accountID: accountID,
        model: definition.model,
        effort: definition.effort,
        permissionMode: definition.permissionMode,
        executionStrategy: definition.effectiveExecutionStrategy,
        // The session's folder is pinned; a fresh worktree per launch would leave it behind.
        isolatedWorktree: false,
        workingDirectory: definition.workingDirectory
      ))
    // Written before the bot first launches: its launch prompt reads its notes once.
    await saveCarriedOverHistory(
      request.historySummary, profileID: profile.id, sessionID: request.sessionID)
    if request.closeOriginal { closeConvertedSession(request.sessionID) }
    return profile
  }

  /// Voice and tool entry point: drafts, saves and opens the bot in the Bots tab.
  func controlConvertSessionToBot(_ input: SessionConvertToBotInput, context: ToolContext)
    async throws -> SessionConvertToBotOutput
  {
    // Turning a session into a standing bot is the person's decision. An automation has nobody
    // to ask; an agent's request goes to the person as an approval card in its chat.
    if context.source == .automation {
      throw ToolRegistryError.invalidInput(
        "Only the user can turn a session into a bot. Ask them to choose Turn into bot on the session in Chat › Sessions."
      )
    }
    if context.source == .agent, !context.confirmed {
      throw ToolRegistryError.confirmationRequired(SessionConvertToBotTool.definition.name)
    }
    let session = try resolveControlSession(input.session)
    let draft = try await sessionBotDraft(sessionID: session.sessionID, name: input.botName)
    let closeOriginal = input.closeOriginal ?? false
    let profile = try await convertSessionToBot(
      SessionBotConversionRequest(draft: draft, closeOriginal: closeOriginal))
    let opened = try await controlOpenBot(profile.id.uuidString)
    return SessionConvertToBotOutput(
      profileID: profile.id,
      agentID: opened.agentID,
      name: profile.name,
      jobTitle: profile.jobTitle,
      sessionID: session.sessionID,
      closedOriginal: closeOriginal
    )
  }

  private func convertibleSession(_ sessionID: UUID) throws -> (OttoNode, AgentDefinition) {
    guard controlSessionList().sessions.contains(where: { $0.sessionID == sessionID }),
      let node = store.snapshot.canvases.lazy.flatMap(\.nodes).first(where: { $0.id == sessionID })
    else { throw SessionBotConversionError.notASession }
    guard let definition = node.agentDefinition else {
      throw SessionBotConversionError.noLaunchSettings
    }
    guard definition.provider != .shell else {
      throw SessionBotConversionError.unsupportedProvider
    }
    return (node, definition)
  }

  /// Saves the summary where the bot's launch prompt reads its notes: the Project Brain when the
  /// workspace has one (as bot.memory_add does), with the legacy notes vault kept in step. The
  /// summary is a convenience: a bot saved without it still works, so a note the vault refuses is
  /// shortened once and otherwise skipped rather than undoing the conversion.
  private func saveCarriedOverHistory(_ summary: String, profileID: UUID, sessionID: UUID) async {
    let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let shorter = SessionBotDrafting.clipped(
      trimmed, to: SessionBotDrafting.historyCharacterBudget / 2)
    let note =
      (try? botNotes.add(profileID: profileID, body: trimmed))
      ?? (try? botNotes.add(profileID: profileID, body: shorter))
    guard let brain else { return }
    let body = note?.body ?? trimmed
    let source = "session:\(sessionID.uuidString)"
    let record = MemoryRecord(
      id: "bot-memory-\((note?.id ?? UUID()).uuidString.lowercased())",
      type: .wiki,
      scope: .agentRole,
      project: await brain.manifest.project,
      title: String(body.prefix(72)),
      body: body,
      author: "otto-session-to-bot",
      confidence: MemorySourcePolicy.confidence(for: [source]),
      sourceIDs: [source],
      tags: ["bot-memory", "session-history"],
      factKind: .fact,
      profileID: profileID
    )
    _ = try? await brain.write(record, expectedRevision: nil)
  }

  private func closeConvertedSession(_ sessionID: UUID) {
    agentLoopTasks[sessionID]?.cancel()
    agentLoopTasks[sessionID] = nil
    Task { [supervisor] in _ = try? await supervisor.stopIfPresent(agentID: sessionID) }
    guard let canvasID = store.canvasID(containing: sessionID) else { return }
    store.dispatch(.closeNode(sessionID), targetCanvasID: canvasID)
  }

  /// Resolves a session by stable UUID or exact name, the same way session.open does.
  func resolveControlSession(_ target: String) throws -> SessionControlSummary {
    let requested = target.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !requested.isEmpty else {
      throw ToolRegistryError.invalidInput("Session name or ID cannot be empty")
    }
    let sessions = controlSessionList().sessions
    let matches: [SessionControlSummary]
    if let id = UUID(uuidString: requested) {
      matches = sessions.filter { $0.sessionID == id }
    } else {
      matches = sessions.filter {
        $0.name.compare(requested, options: [.caseInsensitive]) == .orderedSame
      }
    }
    guard let session = matches.first else {
      throw ToolRegistryError.invalidInput("No session found for \(requested)")
    }
    guard matches.count == 1 else {
      throw ToolRegistryError.invalidInput(
        "More than one session is named \(requested); use the stable session UUID")
    }
    return session
  }
}
