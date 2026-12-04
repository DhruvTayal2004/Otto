import Foundation
import OttoModels
import Testing

@testable import OttoRuntime

@Suite("Failed step markers and restored steps")
struct FailedStepMarkerTests {
  private typealias Turn = ProviderSessionStore.Turn

  private func record(_ results: [[String: Any]]) -> [String: Any] {
    ["type": "user", "message": ["content": results]]
  }

  @Test("Only error results leave a marker, with the first line as the reason")
  func markersForFailedResults() {
    let results: [[String: Any]] = [
      ["type": "tool_result", "is_error": true, "content": "Permission denied\nsecond line"],
      ["type": "tool_result", "is_error": false, "content": "all fine"],
      [
        "type": "tool_result", "is_error": true,
        "content": [
          ["type": "text", "text": "<tool_use_error>File does not exist.</tool_use_error>"]
        ],
      ],
      ["type": "tool_result", "is_error": true, "content": ""],
      ["type": "text", "text": "not a tool result"],
    ]
    #expect(
      ClaudeOutputParser.failedSteps(in: record(results)) == [
        "Step failed: Permission denied",
        "Step failed: File does not exist.",
        "Step failed: no reason given",
      ])
  }

  @Test("A command that exits 1 with no output is recorded as a silent probe")
  func silentExit() {
    let silent: [[String: Any]] = [
      ["type": "tool_result", "is_error": true, "content": "Exit code 1"]
    ]
    #expect(
      ClaudeOutputParser.failedSteps(in: record(silent))
        == [ClaudeOutputParser.failedStepPrefix + ClaudeOutputParser.silentExitReason])
    let loud: [[String: Any]] = [
      ["type": "tool_result", "is_error": true, "content": "Exit code 1\n3 tests failed"]
    ]
    #expect(ClaudeOutputParser.failedSteps(in: record(loud)) == ["Step failed: Exit code 1"])
  }

  @Test("A long reason is cut to 160 characters")
  func longReasonIsCut() {
    let results: [[String: Any]] = [
      ["type": "tool_result", "is_error": true, "content": String(repeating: "x", count: 400)]
    ]
    #expect(
      ClaudeOutputParser.failedSteps(in: record(results))
        == [ClaudeOutputParser.failedStepPrefix + String(repeating: "x", count: 160)])
  }

  @Test("The live parser reports failed steps, but not a sub-agent's")
  func liveParser() {
    var parser = ClaudeOutputParser()
    let own = parser.ingest(
      line:
        #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"a","is_error":true,"content":"Permission denied"}]}}"#
    )
    #expect(
      own.contains {
        if case .diagnostic("Step failed: Permission denied") = $0 { true } else { false }
      })
    let child = parser.ingest(
      line:
        #"{"type":"user","parent_tool_use_id":"toolu_child","message":{"content":[{"type":"tool_result","tool_use_id":"b","is_error":true,"content":"boom"}]}}"#
    )
    #expect(!child.contains { if case .diagnostic = $0 { true } else { false } })
  }

  @Test("Only the latest completed turn keeps its steps, and never more than the limit")
  func capKeepsLatestTurnSteps() {
    let step = { (name: String) in Turn(role: .activity, text: name, kind: .toolCall, detail: name)
    }
    var turns: [Turn] = [.init(role: .user, text: "first"), step("old1"), step("old2")]
    turns.append(.init(role: .assistant, text: "first answer"))
    turns.append(.init(role: .user, text: "second"))
    turns += (1...20).map { step("new\($0)") }
    turns.append(.init(role: .activity, text: "Step failed: boom", kind: .notice))
    turns.append(.init(role: .assistant, text: "second answer"))

    let capped = ProviderSessionStore.cappingRestoredSteps(turns)
    #expect(
      capped.filter { !$0.isStep }.map(\.text)
        == ["first", "first answer", "second", "second answer"])
    let steps = capped.filter(\.isStep)
    #expect(steps.count == ProviderSessionStore.restoredStepLimit)
    #expect(steps.last?.text == "Step failed: boom")
    #expect(!steps.contains { $0.text.hasPrefix("old") })
    #expect(ProviderSessionStore.cappingRestoredSteps(capped) == capped)
  }

  @Test("Steps after an unanswered prompt are dropped; turns without steps pass unchanged")
  func capEdgeCases() {
    let plain: [Turn] = [.init(role: .user, text: "hi"), .init(role: .assistant, text: "hello")]
    #expect(ProviderSessionStore.cappingRestoredSteps(plain) == plain)
    let unfinished =
      plain + [
        .init(role: .user, text: "again"),
        .init(role: .activity, text: "ls", kind: .toolCall, detail: "Bash"),
      ]
    #expect(ProviderSessionStore.cappingRestoredSteps(unfinished) == plain + [unfinished[2]])
  }

  @Test("Restoring a long Claude session never lets steps crowd out the conversation")
  func restoredClaudeSessionIsCapped() throws {
    let home = FileManager.default.temporaryDirectory
      .appending(path: "otto-step-restore-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let workspace = "/workspace/steps"
    let directory = ProviderSessionStore.claudeProjectDirectory(
      workingDirectory: workspace, home: home)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    func line(_ object: [String: Any]) throws -> String {
      String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    var lines: [String] = []
    for turn in 1...30 {
      lines.append(
        try line(["type": "user", "message": ["role": "user", "content": "question \(turn)"]]))
      for call in 1...15 {
        lines.append(
          try line([
            "type": "assistant",
            "message": [
              "role": "assistant",
              "content": [
                [
                  "type": "tool_use", "id": "t\(turn)-\(call)", "name": "Read",
                  "input": ["file_path": "/tmp/file\(call).swift"],
                ]
              ],
            ],
          ]))
      }
      lines.append(
        try line([
          "type": "assistant",
          "message": [
            "role": "assistant", "content": [["type": "text", "text": "answer \(turn)"]],
          ],
        ]))
    }
    try Data(lines.joined(separator: "\n").utf8).write(to: directory.appending(path: "s1.jsonl"))

    let restored = ProviderSessionStore.restore(
      provider: .claudeCode, workingDirectory: workspace, sessionID: "s1", home: home)
    let messages = restored.turns.filter { !$0.isStep }
    #expect(messages.count == 60)
    #expect(restored.turns.filter(\.isStep).count == ProviderSessionStore.restoredStepLimit)
    // Even in a 200-entry transcript every restored message still fits.
    #expect(restored.turns.count <= 200)
    #expect(restored.turns.last?.text == "answer 30")
  }
}
