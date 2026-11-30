import Foundation
import Testing

@testable import OttoRuntime

@Suite("Failed step markers")
struct FailedStepMarkerTests {
  private func record(_ results: [[String: Any]]) -> [String: Any] {
    ["type": "user", "message": ["content": results]]
  }

  @Test("Only error results leave a marker, with the first line as the reason")
  func markersForFailedResults() {
    let results: [[String: Any]] = [
      ["type": "tool_result", "is_error": true, "content": "No such file\nsecond line"],
      ["type": "tool_result", "is_error": false, "content": "all fine"],
      [
        "type": "tool_result", "is_error": true,
        "content": [["type": "text", "text": "Permission denied"]],
      ],
      ["type": "tool_result", "is_error": true, "content": ""],
      ["type": "text", "text": "not a tool result"],
    ]
    #expect(
      ClaudeOutputParser.failedSteps(in: record(results)) == [
        "Step failed: No such file",
        "Step failed: Permission denied",
        "Step failed: no reason given",
      ])
  }

  @Test("A long reason is cut to 160 characters")
  func longReasonIsCut() {
    let results: [[String: Any]] = [
      ["type": "tool_result", "is_error": true, "content": String(repeating: "x", count: 400)]
    ]
    let markers = ClaudeOutputParser.failedSteps(in: record(results))
    #expect(markers.count == 1)
    #expect(
      markers.first == ClaudeOutputParser.failedStepPrefix + String(repeating: "x", count: 160))
  }

  @Test("A record without tool results has no markers")
  func noMarkers() {
    #expect(ClaudeOutputParser.failedSteps(in: [:]).isEmpty)
    #expect(ClaudeOutputParser.failedSteps(in: ["message": ["content": "plain text"]]).isEmpty)
  }
}
