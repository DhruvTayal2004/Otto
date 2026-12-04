import Foundation

/// What an automation's agent has to be allowed to do for its instruction to work.
public enum RoutineCapability: String, Codable, CaseIterable, Sendable, Equatable, Comparable {
  case browser
  case shell
  case fileWrite
  case messaging

  public var label: String {
    switch self {
    case .browser: "use the browser"
    case .shell: "run shell commands"
    case .fileWrite: "write files"
    case .messaging: "send messages"
    }
  }

  public static func < (lhs: Self, rhs: Self) -> Bool {
    allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
  }
}

/// Checks, before an automation is saved or run, whether its access level lets its agent do
/// what the instruction asks. A read-only run that needs the browser or a shell would otherwise
/// park on an approval nobody sees until the run times out (issues #131, #132).
///
/// Detection is deliberately conservative: only explicit tool names in the allow-list and
/// unambiguous phrases in the instruction count, so a routine that merely reads and summarises
/// is never flagged.
public struct RoutinePermissionPreflight: Codable, Sendable, Equatable {
  /// Access levels, weakest first, as stored in `Routine.permissionMode`.
  public static let readOnly = "readOnly"
  public static let workspaceWrite = "workspaceWrite"
  public static let unrestricted = "unrestricted"

  public var requiredCapabilities: [RoutineCapability]
  /// The access the run actually gets: the routine's own, or read-only when unset.
  public var effectiveMode: String
  /// The weakest access that lets the run do what it needs. Never `unrestricted`.
  public var suggestedMode: String
  /// Plain-English reasons the run cannot do its job at `effectiveMode`. Empty when it can.
  public var missing: [String]
  /// Actions that will still ask the person for approval at `effectiveMode`.
  public var approvalsExpected: [String]

  public var isBlocking: Bool { !missing.isEmpty }

  public init(
    requiredCapabilities: [RoutineCapability], effectiveMode: String, suggestedMode: String,
    missing: [String], approvalsExpected: [String]
  ) {
    self.requiredCapabilities = requiredCapabilities
    self.effectiveMode = effectiveMode
    self.suggestedMode = suggestedMode
    self.missing = missing
    self.approvalsExpected = approvalsExpected
  }

  public static func evaluate(_ routine: Routine) -> Self {
    evaluate(
      instruction: routine.instruction + "\n" + (routine.afterApproval ?? ""),
      toolAllowlist: routine.toolAllowlist, permissionMode: routine.permissionMode)
  }

  public static func evaluate(
    instruction: String, toolAllowlist: [String]?, permissionMode: String?
  ) -> Self {
    let needed = capabilities(instruction: instruction, toolAllowlist: toolAllowlist)
    let mode = normalizedMode(permissionMode)
    let suggested = needed.isEmpty ? readOnly : workspaceWrite
    var missing: [String] = []
    if mode == readOnly, !needed.isEmpty {
      let list = Self.sentenceList(needed.map(\.label))
      missing.append(
        "This automation needs to \(list), but it runs read only. Edit it in Automations and "
          + "turn on “Allow it to make changes” so its runs don’t wait on approvals nobody sees.")
    }
    var expected: [String] = []
    if mode == workspaceWrite {
      if needed.contains(.shell) { expected.append("Each shell command asks for approval.") }
      if needed.contains(.messaging) {
        expected.append("Sending messages or email asks for approval.")
      }
    }
    return Self(
      requiredCapabilities: needed, effectiveMode: mode, suggestedMode: suggested,
      missing: missing, approvalsExpected: expected)
  }

  /// `readOnly`, `workspaceWrite` or `unrestricted`; anything else (or nil) runs read-only.
  public static func normalizedMode(_ raw: String?) -> String {
    switch raw {
    case workspaceWrite: workspaceWrite
    case unrestricted: unrestricted
    default: readOnly
    }
  }

  public static func rank(_ mode: String) -> Int {
    switch normalizedMode(mode) {
    case unrestricted: 2
    case workspaceWrite: 1
    default: 0
    }
  }

  public static func capabilities(instruction: String, toolAllowlist: [String]?)
    -> [RoutineCapability]
  {
    var found = Set<RoutineCapability>()
    let allowlist = (toolAllowlist ?? []).filter {
      !$0.trimmingCharacters(in: .whitespaces).isEmpty
    }
    for tool in allowlist {
      if let capability = capability(forTool: tool) { found.insert(capability) }
    }
    // An explicit allow-list is the person's own statement of what the run uses; the wording of
    // the instruction is only a guess, so it counts only when there is no list.
    guard allowlist.isEmpty else { return found.sorted() }
    let text = instruction.lowercased()
    for (capability, patterns) in instructionSignals
    where patterns.contains(where: { text.range(of: $0, options: .regularExpression) != nil }) {
      found.insert(capability)
    }
    return found.sorted()
  }

  /// Tool names that only work with write access. Reading tools (browser.inspect,
  /// browser.screenshot, docs.read …) need no more than read-only.
  public static func capability(forTool raw: String) -> RoutineCapability? {
    let tool = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      .replacingOccurrences(of: "mcp__otto__", with: "").replacingOccurrences(of: "_", with: ".")
    let browserWrites = [
      "browser.open", "browser.navigate", "browser.click", "browser.type", "browser.sequence",
      "browser.open.tab", "browser.account",
    ]
    if browserWrites.contains(tool) { return .browser }
    if tool.hasPrefix("terminal.") || ["bash", "shell"].contains(tool) { return .shell }
    if [
      "write", "edit", "multiedit", "notebookedit", "file.write", "docs.write", "docs.create",
      "document.create", "document.append", "document.replace", "sheet.set.cells",
    ].contains(tool) {
      return .fileWrite
    }
    if [
      "gmail.send", "gmail.reply", "smtp.send", "bot.message", "slack.send", "discord.send",
      "telegram.send",
    ].contains(tool) {
      return .messaging
    }
    return nil
  }

  private static let instructionSignals: [(RoutineCapability, [String])] = [
    (
      .browser,
      [
        #"\bbrowser\.(open|navigate|click|type|sequence)\b"#,
        #"\b(open|visit|browse to|navigate to|go to) https?://"#,
        #"\bin (the|a) (web )?browser\b"#, #"\bclick (on )?(the )?\S+ button\b"#,
        #"\bfill (in|out) (the )?form\b"#, #"\blog ?in to\b"#,
      ]
    ),
    (
      .shell,
      [
        #"\bterminal\.run\b"#, #"\brun (the |a |this )?(shell )?(command|script)\b"#,
        #"\b(in|using|from) (the |a )?(terminal|shell)\b"#, #"\bbash\b"#,
        #"\b(npm|pnpm|yarn) (run|install|test)\b"#, #"\bgit (commit|push|pull|checkout|merge)\b"#,
        #"\bswift (build|test)\b"#,
      ]
    ),
    (
      .fileWrite,
      [
        #"\b(write|save|export|append) (it |them |this |the \w+ |results |a summary )?(to|into|in|as) (a |the )?(new )?(file|markdown|csv|json|txt)\b"#,
        #"\b(create|edit|update|modify|overwrite) (a |the )?(new )?file\b"#,
        #"\bdocs\.write\b"#, #"\bdocument\.(create|append|replace)\b"#,
      ]
    ),
    (
      .messaging,
      [
        #"\bsend (an? |the )?(email|e-mail|dm|direct message|slack message|message to)\b"#,
        #"\b(post|publish) (it |this |the \w+ )?(in|to|on) (#|slack|discord|x\b|twitter|linkedin)"#,
        #"\b(gmail|smtp)\.send\b"#, #"\breply to (the |each |every )?(email|message)s?\b"#,
      ]
    ),
  ]

  private static func sentenceList(_ items: [String]) -> String {
    switch items.count {
    case 0: return ""
    case 1: return items[0]
    case 2: return "\(items[0]) and \(items[1])"
    default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
    }
  }
}

/// How an automation is doing, in words a person can act on.
public struct RoutineHealth: Codable, Sendable, Equatable {
  public enum Status: String, Codable, Sendable, Equatable {
    /// On, and nothing is wrong that Otto knows of.
    case healthy
    /// Turned off.
    case paused
    /// On, but its last run failed or its access doesn't match what it needs.
    case needsAttention
    /// On, but stuck: it waited too long for an approval or failed several times in a row.
    case stalled
  }

  public var status: Status
  public var reason: String?
  public var lastSuccessfulRunAt: Date?
  public var consecutiveFailures: Int

  public init(
    status: Status, reason: String? = nil, lastSuccessfulRunAt: Date? = nil,
    consecutiveFailures: Int = 0
  ) {
    self.status = status
    self.reason = reason
    self.lastSuccessfulRunAt = lastSuccessfulRunAt
    self.consecutiveFailures = consecutiveFailures
  }

  /// Failures in a row after which an automation counts as stalled rather than unlucky.
  public static let stalledAfterFailures = 3

  public var isHealthy: Bool { status == .healthy }
}

extension Routine {
  public var preflight: RoutinePermissionPreflight { RoutinePermissionPreflight.evaluate(self) }

  public var health: RoutineHealth {
    let failures = consecutiveFailures ?? 0
    func make(_ status: RoutineHealth.Status, _ reason: String?) -> RoutineHealth {
      RoutineHealth(
        status: status, reason: reason, lastSuccessfulRunAt: lastSuccessfulRunAt,
        consecutiveFailures: failures)
    }
    guard enabled else {
      return make(.paused, suspendedByProfileArchive == true ? "Its bot was archived." : nil)
    }
    if let stalledReason, !stalledReason.isEmpty { return make(.stalled, stalledReason) }
    if failures >= RoutineHealth.stalledAfterFailures {
      let detail = lastError.map { " Last error: \(String($0.prefix(200)))" } ?? ""
      return make(.stalled, "The last \(failures) runs failed.\(detail)")
    }
    let preflight = self.preflight
    if let missing = preflight.missing.first { return make(.needsAttention, missing) }
    if failures > 0 {
      let detail = lastError.map { ": \(String($0.prefix(200)))" } ?? "."
      return make(.needsAttention, "The last run failed\(detail)")
    }
    if let lastError, !lastError.isEmpty { return make(.needsAttention, lastError) }
    return make(.healthy, nil)
  }
}
