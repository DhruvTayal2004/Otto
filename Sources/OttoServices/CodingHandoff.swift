import Foundation
import OttoModels

extension ApplicationServices {
  /// Per-turn guidance for a session whose project hands implementation work to another tool.
  /// Nil when the project names no coding tool, or the session already is that tool.
  func codingHandoffContext(nodeID: UUID) -> String? {
    guard
      let provider = projectChannel(nodeID: nodeID)
        .flatMap({ conversationProjects.project(channelID: $0) })?.codingProvider,
      let current = store.snapshot.canvases.lazy.flatMap(\.nodes)
        .first(where: { $0.id == nodeID })?.agentDefinition?.provider
    else { return nil }
    return Self.codingHandoffGuidance(handingTo: provider, from: current)
  }

  /// The guidance text. Planning, decisions and review stay in the session; self-contained coding
  /// goes to `provider`, so one subscription is not spent on every edit.
  nonisolated static func codingHandoffGuidance(
    handingTo provider: AgentProvider, from current: AgentProvider
  ) -> String? {
    guard provider != current, provider != .shell, current != .shell else { return nil }
    let name = provider.rawValue
    return """
      Coding hand-off (project setting): keep planning, design decisions and review in this \
      session. Hand self-contained implementation work, such as writing code, tests or repetitive \
      edits across files, to \(name): start it with agent.spawn using provider "\(name)", give it \
      the plan and the acceptance criteria, wait with event.wait, then review its work with \
      agent.get_result before reporting. For several independent parts, use orchestration.create \
      with \(name) workers. Do small edits, answers and anything the user asked you to do \
      yourself directly. If \(name) is unavailable, say so and do the work here.
      """
  }
}
