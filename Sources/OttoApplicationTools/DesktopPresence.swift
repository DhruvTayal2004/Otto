import Foundation
import OttoTools

/// What each desktop tool shows on the screen-presence indicator while it runs. Typed text is
/// never shown: the indicator names the field, not what goes into it.
enum DesktopPresence {
  static func click(_ input: DesktopClickInput) -> ScreenPresenceAction {
    let target = element(input.label)
    switch input.kind ?? "click" {
    case "right_click":
      return .init(
        kind: .controlling, summary: "Opening the menu on \(target)",
        realInput: input.headed == true)
    case "double_click":
      return .init(kind: .controlling, summary: "Double-clicking \(target)", realInput: true)
    default:
      return .init(
        kind: .controlling, summary: "Clicking \(target)", realInput: input.headed == true)
    }
  }

  static func type(_ input: DesktopTypeInput) -> ScreenPresenceAction {
    .init(
      kind: .controlling, summary: "Typing into \(element(input.label))",
      realInput: input.headed == true)
  }

  static func act(_ input: DesktopActInput) -> ScreenPresenceAction {
    .init(kind: .controlling, summary: "Using \(element(input.label))")
  }

  static func scroll(_ input: DesktopScrollInput) -> ScreenPresenceAction {
    .init(
      kind: .controlling, summary: "Scrolling \(element(input.label))",
      realInput: input.headed == true)
  }

  static func press(_ input: DesktopPressInput) -> ScreenPresenceAction {
    let keys = input.keys.trimmingCharacters(in: .whitespaces)
    let purpose = input.label.trimmingCharacters(in: .whitespacesAndNewlines)
    let app = DesktopPresence.app(input.app)
    var summary = "Pressing \(keys)"
    if let app { summary += " in \(app)" }
    if !purpose.isEmpty { summary += " to \(purpose)" }
    // Without an app the keys land in whatever is in front, which is real input.
    return .init(kind: .controlling, summary: summary, realInput: app == nil)
  }

  static func launch(_ input: DesktopLaunchInput) -> ScreenPresenceAction {
    .init(kind: .controlling, summary: "Opening \(app(input.app) ?? "an app")")
  }

  static func snapshot(_ input: DesktopSnapshotInput) -> ScreenPresenceAction {
    .init(kind: .looking, summary: "Reading \(appOrFront(input.app))")
  }

  static func find(_ input: DesktopFindInput) -> ScreenPresenceAction {
    let what = [input.name, input.text, input.role]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty }
    let subject = what.map { "“\(clipped($0))”" } ?? "something"
    return .init(kind: .looking, summary: "Looking for \(subject) in \(appOrFront(input.app))")
  }

  static func get(_ input: DesktopGetInput) -> ScreenPresenceAction {
    .init(kind: .looking, summary: "Reading an item on screen")
  }

  static func wait(_ input: DesktopWaitInput) -> ScreenPresenceAction {
    .init(kind: .looking, summary: "Watching \(appOrFront(input.app))")
  }

  static func screenshot(_ input: DesktopScreenshotInput) -> ScreenPresenceAction {
    let label = input.label?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let label, !label.isEmpty {
      return .init(kind: .looking, summary: "Taking a screenshot of \(clipped(label))")
    }
    return .init(kind: .looking, summary: "Taking a screenshot of \(appOrFront(input.app))")
  }

  private static func element(_ label: String) -> String {
    let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "an item on screen" : clipped(trimmed)
  }

  private static func app(_ app: String?) -> String? {
    guard let trimmed = app?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return nil }
    return clipped(trimmed)
  }

  private static func appOrFront(_ app: String?) -> String {
    self.app(app) ?? "the app in front"
  }

  /// Labels come from the model; keep them to one readable line.
  static func clipped(_ text: String, limit: Int = 80) -> String {
    let line = text.replacingOccurrences(of: "\n", with: " ")
    guard line.count > limit else { return line }
    return String(line.prefix(limit - 1)) + "…"
  }

  /// Registers the desktop tools. Everything except the setup check and the app list shows on
  /// the screen-presence indicator while it runs.
  static func register(
    in registry: ToolRegistry, runner desktop: any DesktopCommandRunning,
    presence: ScreenPresence, workspacePath: String
  ) async throws {
    try await registry.register(DesktopStatusTool(runner: desktop))
    try await registry.register(DesktopAppsTool(runner: desktop))
    try await registry.register(
      PresenceTrackedTool(DesktopLaunchTool(runner: desktop), presence: presence, describe: launch))
    try await registry.register(
      PresenceTrackedTool(
        DesktopSnapshotTool(runner: desktop), presence: presence, describe: snapshot))
    try await registry.register(
      PresenceTrackedTool(DesktopFindTool(runner: desktop), presence: presence, describe: find))
    try await registry.register(
      PresenceTrackedTool(DesktopGetTool(runner: desktop), presence: presence, describe: get))
    try await registry.register(
      PresenceTrackedTool(DesktopClickTool(runner: desktop), presence: presence, describe: click))
    try await registry.register(
      PresenceTrackedTool(DesktopTypeTool(runner: desktop), presence: presence, describe: type))
    try await registry.register(
      PresenceTrackedTool(DesktopActTool(runner: desktop), presence: presence, describe: act))
    try await registry.register(
      PresenceTrackedTool(DesktopScrollTool(runner: desktop), presence: presence, describe: scroll))
    try await registry.register(
      PresenceTrackedTool(DesktopPressTool(runner: desktop), presence: presence, describe: press))
    try await registry.register(
      PresenceTrackedTool(DesktopWaitTool(runner: desktop), presence: presence, describe: wait))
    try await registry.register(
      PresenceTrackedTool(
        DesktopScreenshotTool(runner: desktop, workspacePath: workspacePath), presence: presence,
        describe: screenshot))
  }
}
