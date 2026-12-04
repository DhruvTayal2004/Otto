import Foundation
import OttoTools

/// A compact record of the tool work done in one turn. It is persisted after every tool call so a
/// turn that fails, is stopped, or runs out of tool rounds leaves the next turn ("continue", "?")
/// knowing what was already inspected instead of starting blind.
public struct HarnessCheckpoint: Codable, Equatable, Sendable {
  public struct Step: Codable, Equatable, Sendable {
    public var name: String
    public var arguments: String
    public var result: String
    public var failed: Bool

    public init(name: String, arguments: String, result: String, failed: Bool) {
      self.name = name
      self.arguments = arguments
      self.result = result
      self.failed = failed
    }
  }

  /// Bounds for the persisted copy. The in-turn copy used for a forced final answer is larger.
  public static let persistedResultLimit = 1_200
  public static let detailedResultLimit = 6_000
  public static let argumentLimit = 300
  public static let maximumSteps = 40

  public var steps: [Step]
  /// Steps dropped from the front once `maximumSteps` was reached.
  public var omittedSteps: Int

  public init(steps: [Step] = [], omittedSteps: Int = 0) {
    self.steps = steps
    self.omittedSteps = omittedSteps
  }

  public var isEmpty: Bool { steps.isEmpty && omittedSteps == 0 }

  public mutating func record(
    _ call: HarnessToolCall, output: String, failed: Bool,
    resultLimit: Int = HarnessCheckpoint.persistedResultLimit
  ) {
    let arguments =
      (try? HarnessJSON.stableEncoder.encode(call.arguments)).map {
        String(decoding: $0, as: UTF8.self)
      } ?? "{}"
    steps.append(
      Step(
        name: call.name,
        arguments: Self.bounded(arguments, Self.argumentLimit),
        result: Self.bounded(output, resultLimit),
        failed: failed))
    if steps.count > Self.maximumSteps {
      let overflow = steps.count - Self.maximumSteps
      steps.removeFirst(overflow)
      omittedSteps += overflow
    }
  }

  /// The steps as plain text for the model, newest last, within `characterBudget`.
  public func rendered(characterBudget: Int = 12_000) -> String {
    var lines: [String] = []
    var used = 0
    var skipped = omittedSteps
    for (offset, step) in steps.enumerated().reversed() {
      let line =
        "\(offset + 1 + omittedSteps). \(step.name) \(step.arguments)\n"
        + "   \(step.failed ? "error" : "result"): \(step.result)"
      if used + line.count > characterBudget, !lines.isEmpty {
        skipped += offset + 1
        break
      }
      lines.insert(line, at: 0)
      used += line.count
    }
    if skipped > 0 { lines.insert("(\(skipped) earlier tool calls omitted)", at: 0) }
    return lines.joined(separator: "\n")
  }

  /// The persisted note a turn that did not finish leaves in the conversation.
  public func interruptionNote(reason: String) -> String {
    let work =
      isEmpty
      ? "No tool calls had completed."
      : "Tool calls already completed in that turn (results are bounded excerpts):\n"
        + rendered()
    return """
      [Otto checkpoint] My previous turn stopped before I gave a final answer (\(reason)). \
      If asked to continue, build on this instead of repeating it.
      \(work)
      """
  }

  static func bounded(_ text: String, _ limit: Int) -> String {
    guard text.count > limit else { return text }
    let head = text.prefix(limit * 2 / 3)
    let tail = text.suffix(limit / 3)
    return "\(head)\n[… \(text.count - limit) characters omitted …]\n\(tail)"
  }
}
