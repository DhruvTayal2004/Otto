import Foundation
import OttoModels
import OttoRuntime
import Testing

@testable import OttoApp

// Release audit: answer-card palette and ticked step flow edge cases beyond AnswerCardTests and
// AgentStepFlowTests: every theme, flow boundaries, singular headers, retried-versus-terminal
// errors next to routine probes, and repeated markers on one step.

@Suite("Chat polish release edge cases")
struct ChatPolishReleaseEdgeCaseTests {
  private func tool(_ name: String) -> AgentTranscriptEntry {
    AgentTranscriptEntry(role: .activity, kind: .toolCall, text: name, detail: name)
  }

  private func failure(_ reason: String) -> AgentTranscriptEntry {
    AgentTranscriptEntry(
      role: .activity, kind: .notice, text: ClaudeOutputParser.failedStepPrefix + reason)
  }

  // MARK: Answer card palette

  @Test("Every theme colours judged figures from its own tokens and tells good from bad")
  @MainActor
  func answerCardTintsInEveryTheme() {
    #expect(!OttoThemeCatalog.all.isEmpty)
    for theme in OttoThemeCatalog.all {
      let palette = OttoPalette(theme: theme)
      #expect(AnswerCardView.tint(.good, palette: palette) == palette.signal, "\(theme.id)")
      #expect(AnswerCardView.tint(.watch, palette: palette) == palette.amber, "\(theme.id)")
      #expect(AnswerCardView.tint(.bad, palette: palette) == palette.red, "\(theme.id)")
      #expect(AnswerCardView.tint(.neutral, palette: palette) == nil, "\(theme.id)")
      #expect(palette.signal != palette.red, "\(theme.id): good and bad must not look the same")
    }
  }

  // MARK: Step flow boundaries

  @Test("Six steps still show the flow; seven switch to the list header")
  func flowBoundary() {
    let six = AgentStepGroupSummary(entries: (1...6).map { tool("T\($0)") })
    #expect(six.showsFlow)
    #expect(six.header == "6 steps · all done")
    let seven = AgentStepGroupSummary(entries: (1...7).map { tool("T\($0)") })
    #expect(!seven.showsFlow)
    #expect(seven.header == "Thought through 7 steps")
  }

  @Test("One step reads in the singular; a group with only reasoning has no flow")
  func singularAndEmpty() {
    let one = AgentStepGroupSummary(entries: [tool("Read"), failure("Permission denied")])
    #expect(one.header == "1 step · 1 needs a look")
    let reasoningOnly = AgentStepGroupSummary(entries: [
      AgentTranscriptEntry(role: .assistant, kind: .reasoning, text: "plan")
    ])
    #expect(reasoningOnly.steps.isEmpty)
    #expect(!reasoningOnly.showsFlow)
    #expect(reasoningOnly.header == "Thought through 1 step")
    #expect(AgentStepGroupSummary(entries: []).header == "Thought through 0 steps")
  }

  // MARK: Retried versus terminal

  @Test("A routine probe after a real error does not count as getting past it")
  func probeDoesNotRecoverAnEarlierError() {
    let summary = AgentStepGroupSummary(entries: [
      tool("Bash"), failure("Exit code 2: build failed"), tool("Grep"), failure("No matches found"),
    ])
    #expect(summary.steps.map(\.status) == [.failed, .recovered])
    #expect(summary.failedCount == 1)
  }

  @Test("A working step after a probe and an error recovers both")
  func laterSuccessRecoversEverything() {
    let summary = AgentStepGroupSummary(entries: [
      tool("Bash"), failure("Exit code 2"), tool("Grep"), failure("No matches found"), tool("Edit"),
    ])
    #expect(summary.steps.map(\.status) == [.recovered, .recovered, .done])
    #expect(summary.header == "3 steps · all done")
  }

  @Test("Only the first marker after a step is its reason")
  func secondMarkerIsIgnored() {
    let summary = AgentStepGroupSummary(entries: [
      tool("Bash"), failure("first reason"), failure("second reason"),
    ])
    #expect(summary.steps.count == 1)
    #expect(summary.steps[0].reason == "first reason")
    #expect(summary.entryCount == 1)
  }

  @Test("An API error keeps the last step's own failure reason")
  func endedInErrorKeepsOwnReason() {
    let summary = AgentStepGroupSummary(
      entries: [tool("Read"), tool("Bash"), failure("Killed: 9")], endedInError: true)
    #expect(summary.steps.map(\.status) == [.done, .failed])
    #expect(summary.steps[1].reason == "Killed: 9")
    // Without its own marker, the last step gets the generic reason.
    let bare = AgentStepGroupSummary(entries: [tool("Read")], endedInError: true)
    #expect(bare.steps[0].reason == "The run stopped with an error")
  }

  @Test("Probe wording is matched without regard to case")
  func probeMatchingIgnoresCase() {
    for reason in ["NO MATCHES FOUND", "No Files Found", "The file Does Not Exist"] {
      #expect(AgentStepGroupSummary.isRoutine(reason), "\(reason)")
    }
    #expect(!AgentStepGroupSummary.isRoutine("Permission denied"))
  }

  // MARK: Redraw state

  @Test("Opening one finished run leaves the others closed and changes equality")
  func disclosureIsPerGroup() {
    var disclosure = FinishedGroupDisclosure()
    let a = UUID()
    let b = UUID()
    disclosure.toggle(a)
    let onlyA = disclosure
    disclosure.toggle(b)
    #expect(disclosure.isExpanded(a) && disclosure.isExpanded(b))
    #expect(disclosure != onlyA, "a second open group must redraw")
    disclosure.toggle(a)
    #expect(!disclosure.isExpanded(a) && disclosure.isExpanded(b))
  }
}
