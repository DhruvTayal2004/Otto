import Foundation
import OttoModels
import OttoRuntime

/// What happened to one tool step of a finished stretch of work.
enum AgentStepStatus: Equatable, Sendable {
  case done
  /// The tool reported an error the agent got past: a routine probe (a search with no match,
  /// a missing-file check) or an error followed by later steps that worked.
  case recovered
  /// An error nothing after it recovered from. Only these are painted as failures.
  case failed
}

/// The status of every tool step in one thinking group, computed once per group so rows never
/// search the transcript while they render.
struct AgentStepGroupSummary: Equatable, Sendable {
  struct Step: Equatable, Sendable {
    let entry: AgentTranscriptEntry
    let status: AgentStepStatus
    /// The first line of the tool's error, for recovered and failed steps.
    let reason: String?
  }

  /// Tool steps only, in order. Reasoning and failure markers are not steps.
  let steps: [Step]
  /// Header count for long runs: reasoning and tool steps, never failure markers.
  let entryCount: Int

  static let flowRange = 1...6

  /// Short runs read as a row of ticked steps; long runs keep the plain list.
  var showsFlow: Bool { Self.flowRange.contains(steps.count) }
  var failedCount: Int { steps.filter { $0.status == .failed }.count }

  func status(of id: UUID) -> AgentStepStatus {
    steps.first { $0.entry.id == id }?.status ?? .done
  }

  /// "3 steps · all done", or "Thought through 9 steps · 1 needs a look" for a long run.
  var header: String {
    let count = showsFlow ? steps.count : entryCount
    let plural = count == 1 ? "" : "s"
    let failed = failedCount
    let problems = failed == 1 ? "1 needs a look" : "\(failed) need a look"
    if showsFlow { return "\(count) step\(plural) · " + (failed == 0 ? "all done" : problems) }
    return "Thought through \(count) step\(plural)" + (failed == 0 ? "" : " · " + problems)
  }

  /// True for the short marker Otto records when a tool's answer came back as an error.
  static func isStepFailure(_ entry: AgentTranscriptEntry) -> Bool {
    entry.role == .activity && entry.kind == .notice
      && entry.text.hasPrefix(ClaudeOutputParser.failedStepPrefix)
  }

  static func failureReason(_ entry: AgentTranscriptEntry) -> String {
    String(entry.text.dropFirst(ClaudeOutputParser.failedStepPrefix.count))
  }

  /// Errors an agent expects and handles as a matter of course: a search with no hits, a check
  /// that a file exists. They never read as failures, wherever they fall in the run.
  static func isRoutine(_ reason: String) -> Bool {
    let reason = reason.lowercased()
    return [
      ClaudeOutputParser.silentExitReason.lowercased(), "no matches found", "no files found",
      "no such file or directory", "file does not exist", "does not exist",
    ].contains { reason.contains($0) }
  }

  /// `entries` is one thinking group; `endedInError` is set when the provider's next message
  /// was an API error, which leaves the last step unfinished.
  init(entries: [AgentTranscriptEntry], endedInError: Bool = false) {
    var tools: [(entry: AgentTranscriptEntry, reason: String?)] = []
    var count = 0
    for entry in entries {
      if Self.isStepFailure(entry) {
        // A marker belongs to the step before it; one with no step has nothing to mark.
        if !tools.isEmpty, tools[tools.count - 1].reason == nil {
          tools[tools.count - 1].reason = Self.failureReason(entry)
        }
        continue
      }
      count += 1
      if entry.kind == .toolCall { tools.append((entry, nil)) }
    }
    entryCount = count
    // An error is terminal only when no later step in the same run worked.
    var laterStepWorked = false
    var statuses: [AgentStepStatus] = Array(repeating: .done, count: tools.count)
    for index in tools.indices.reversed() {
      let isLast = index == tools.count - 1
      if let reason = tools[index].reason {
        statuses[index] = Self.isRoutine(reason) || laterStepWorked ? .recovered : .failed
      } else if isLast, endedInError {
        statuses[index] = .failed
      } else {
        laterStepWorked = true
      }
    }
    steps = tools.indices.map {
      Step(
        entry: tools[$0].entry, status: statuses[$0],
        reason: tools[$0].reason
          ?? (statuses[$0] == .failed ? "The run stopped with an error" : nil))
    }
  }
}

/// Which finished runs the person opened. Finished runs start closed. The transcript row's
/// equality input and the disclosure header both read `isExpanded`, so a click always redraws.
struct FinishedGroupDisclosure: Equatable {
  private(set) var expanded: Set<UUID> = []

  func isExpanded(_ id: UUID) -> Bool { expanded.contains(id) }

  mutating func toggle(_ id: UUID) {
    if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
  }
}
