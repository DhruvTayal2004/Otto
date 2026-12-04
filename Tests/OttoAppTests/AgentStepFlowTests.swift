import Foundation
import OttoRuntime
import Testing

@testable import OttoApp

@Suite("Agent step flow")
struct AgentStepFlowTests {
  private func tool(_ name: String, _ text: String = "detail") -> AgentTranscriptEntry {
    AgentTranscriptEntry(role: .activity, kind: .toolCall, text: text, detail: name)
  }

  private func failure(_ reason: String) -> AgentTranscriptEntry {
    AgentTranscriptEntry(
      role: .activity, kind: .notice, text: ClaudeOutputParser.failedStepPrefix + reason)
  }

  private let reasoning = AgentTranscriptEntry(role: .assistant, kind: .reasoning, text: "plan")

  @Test("A clean run is all done and shows the ticked flow")
  func cleanRun() {
    let summary = AgentStepGroupSummary(entries: [reasoning, tool("Read"), tool("Edit")])
    #expect(summary.steps.map(\.status) == [.done, .done])
    #expect(summary.showsFlow)
    #expect(summary.failedCount == 0)
    #expect(summary.header == "2 steps · all done")
  }

  @Test("An error the agent got past is recovered, not failed")
  func recoveredError() {
    let summary = AgentStepGroupSummary(entries: [
      tool("Bash"), failure("command not found: pnpm"), tool("Bash"), tool("Edit"),
    ])
    #expect(summary.steps.map(\.status) == [.recovered, .done, .done])
    #expect(summary.steps[0].reason == "command not found: pnpm")
    #expect(summary.header == "3 steps · all done")
  }

  @Test("Routine probes never paint red, even as the last step")
  func routineProbes() {
    for reason in [
      ClaudeOutputParser.silentExitReason, "File does not exist.",
      "ls: x: No such file or directory", "No matches found",
    ] {
      let summary = AgentStepGroupSummary(entries: [tool("Read"), tool("Grep"), failure(reason)])
      #expect(summary.steps.map(\.status) == [.done, .recovered], "\(reason)")
      #expect(summary.failedCount == 0)
    }
  }

  @Test("Only an unrecovered failure is failed")
  func terminalFailure() {
    let summary = AgentStepGroupSummary(entries: [
      tool("Read"), tool("Bash"), failure("Exit code 1"), tool("Bash"), failure("Exit code 2"),
    ])
    // The first Bash error was followed by another error, not by a working step.
    #expect(summary.steps.map(\.status) == [.done, .failed, .failed])
    #expect(summary.header == "3 steps · 2 need a look")
  }

  @Test("An API error after the run fails the last step")
  func endedInError() {
    let summary = AgentStepGroupSummary(entries: [tool("Read"), tool("Edit")], endedInError: true)
    #expect(summary.steps.map(\.status) == [.done, .failed])
    #expect(summary.steps[1].reason != nil)
  }

  @Test("Markers are not counted as steps, and a stray marker marks nothing")
  func markersAreNotSteps() {
    let summary = AgentStepGroupSummary(entries: [failure("boom"), reasoning, tool("Read")])
    #expect(summary.steps.map(\.status) == [.done])
    #expect(summary.entryCount == 2)
  }

  @Test("Long runs use the list header instead of the flow")
  func longRun() {
    let entries =
      [reasoning] + (1...7).map { tool("Read", "/f\($0)") } + [failure("Permission denied")]
    let summary = AgentStepGroupSummary(entries: entries)
    #expect(!summary.showsFlow)
    #expect(summary.header == "Thought through 8 steps · 1 needs a look")
    #expect(summary.status(of: entries[7].id) == .failed)
    #expect(summary.status(of: UUID()) == .done)
  }

  @Test("Summaries are equal for equal groups, so stable rows can skip work")
  func summaryEquality() {
    let entries = [tool("Read"), failure("boom")]
    #expect(AgentStepGroupSummary(entries: entries) == AgentStepGroupSummary(entries: entries))
    #expect(
      AgentStepGroupSummary(entries: entries)
        != AgentStepGroupSummary(entries: [tool("Read")]))
  }

  @Test("Finished runs start closed and each click toggles the row's real state")
  func disclosureToggle() {
    var disclosure = FinishedGroupDisclosure()
    let id = UUID()
    let other = UUID()
    #expect(!disclosure.isExpanded(id))
    let before = disclosure
    disclosure.toggle(id)
    #expect(disclosure.isExpanded(id))
    #expect(!disclosure.isExpanded(other))
    #expect(disclosure != before)
    disclosure.toggle(id)
    #expect(!disclosure.isExpanded(id))
    #expect(disclosure == before)
  }
}
