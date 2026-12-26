import Foundation
import OttoCore
import OttoTools
import Testing

@testable import OttoApplicationTools

/// A runner whose calls hang until cancelled, like a click that has not landed yet.
private actor HangingDesktopRunner: DesktopCommandRunning {
  private(set) var started = 0
  private(set) var cancelled = 0
  func executablePath() async -> String? { "/opt/homebrew/bin/agent-desktop" }
  func run(_ arguments: [String], timeout: Duration) async throws -> DesktopCommandResult {
    started += 1
    do {
      try await Task.sleep(for: .seconds(30))
    } catch {
      cancelled += 1
      throw error
    }
    return DesktopCommandResult(exitCode: 0, envelope: FakeDesktopRunner.ok)
  }
}

/// A clock the test moves by hand, so linger and halt never depend on real time.
private final class ManualClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current = Date(timeIntervalSince1970: 1_000_000)
  var now: Date {
    lock.lock()
    defer { lock.unlock() }
    return current
  }
  func advance(_ seconds: TimeInterval) {
    lock.lock()
    current = current.addingTimeInterval(seconds)
    lock.unlock()
  }
}

@Suite("Screen presence")
struct ScreenPresenceTests {
  private let voice = ToolContext(
    actorID: "otto-voice", scopes: Set(ToolScope.allCases), source: .voice)
  private let agentNode = UUID()
  private var agent: ToolContext {
    ToolContext(
      actorID: "otto-agent-1", scopes: Set(ToolScope.allCases), source: .agent,
      sourceNodeID: agentNode)
  }

  private func presence(_ clock: ManualClock) -> ScreenPresence {
    ScreenPresence(linger: .seconds(3), haltDuration: .seconds(60), now: { clock.now })
  }

  @Test("A desktop click is shown while it runs and lingers briefly after, with who asked")
  func clickIsShownAndLingers() async throws {
    let clock = ManualClock()
    let presence = presence(clock)
    let runner = FakeDesktopRunner()
    let click = PresenceTrackedTool(
      DesktopClickTool(runner: runner), presence: presence, describe: DesktopPresence.click)
    _ = try await click.call(
      DesktopClickInput(ref: "@s1:e2", label: "the Archive button in Mail"), context: agent)

    let shown = await presence.visible()
    #expect(shown.count == 1)
    #expect(shown.first?.summary == "Clicking the Archive button in Mail")
    #expect(shown.first?.kind == .controlling)
    #expect(shown.first?.source == .agent)
    #expect(shown.first?.sourceNodeID == agentNode)
    #expect(shown.first?.finishedAt != nil)

    clock.advance(2)
    #expect(await presence.visible().count == 1)
    clock.advance(2)
    #expect(await presence.visible().isEmpty)
  }

  @Test("A real-input click waiting for approval does not show; once approved it does")
  func approvalGateComesFirst() async throws {
    let presence = presence(ManualClock())
    let click = PresenceTrackedTool(
      DesktopClickTool(runner: FakeDesktopRunner()), presence: presence,
      describe: DesktopPresence.click)
    let input = DesktopClickInput(ref: "@s1:e2", label: "Send", headed: true)
    await #expect(throws: ToolRegistryError.confirmationRequired("desktop.click")) {
      _ = try await click.call(input, context: agent)
    }
    #expect(await presence.visible().isEmpty)

    var approved = agent
    approved.confirmed = true
    _ = try await click.call(input, context: approved)
    #expect(await presence.visible().first?.realInput == true)
  }

  @Test("Stop cancels the running action, clears the screen and refuses that actor for a while")
  func stopCancelsAndHalts() async throws {
    let clock = ManualClock()
    let presence = presence(clock)
    let runner = HangingDesktopRunner()
    let type = PresenceTrackedTool(
      DesktopTypeTool(runner: runner), presence: presence, describe: DesktopPresence.type)
    let context = agent
    let call = Task {
      try await type.call(
        DesktopTypeInput(ref: "@s1:e3", text: "secret words", label: "the To field"),
        context: context)
    }
    while await runner.started == 0 { await Task.yield() }
    let shown = await presence.visible()
    #expect(shown.first?.summary == "Typing into the To field")
    #expect(shown.first?.summary.contains("secret") == false)

    let stopped = await presence.stop()
    #expect(stopped.actorIDs == ["otto-agent-1"])
    #expect(stopped.sourceNodeIDs == [agentNode])
    #expect(!stopped.stoppedVoice)
    #expect(await presence.visible().isEmpty)

    await #expect(throws: ToolRegistryError.invalidInput(ScreenPresence.haltedMessage())) {
      _ = try await call.value
    }
    #expect(await runner.cancelled == 1)

    // The same agent is refused; voice is not.
    let snapshot = PresenceTrackedTool(
      DesktopSnapshotTool(runner: FakeDesktopRunner()), presence: presence,
      describe: DesktopPresence.snapshot)
    await #expect(throws: ToolRegistryError.invalidInput(ScreenPresence.haltedMessage())) {
      _ = try await snapshot.call(DesktopSnapshotInput(app: "Mail"), context: context)
    }
    _ = try await snapshot.call(DesktopSnapshotInput(app: "Mail"), context: voice)

    // Fresh approval from the person lifts it early; otherwise it ends on its own.
    var approved = context
    approved.confirmed = true
    _ = try await snapshot.call(DesktopSnapshotInput(app: "Mail"), context: approved)
    #expect(await presence.isHalted("otto-agent-1") == false)
  }

  @Test("A halt expires after its duration")
  func haltExpires() async throws {
    let clock = ManualClock()
    let presence = presence(clock)
    _ = try await presence.begin(.init(kind: .looking, summary: "Reading Mail"), context: voice)
    let stopped = await presence.stop()
    #expect(stopped.stoppedVoice)
    #expect(await presence.isHalted("otto-voice"))
    clock.advance(61)
    #expect(await presence.isHalted("otto-voice") == false)
  }

  @Test("Observers get the current state at once and each change after")
  func updatesStream() async throws {
    let presence = presence(ManualClock())
    var iterator = await presence.updates().makeAsyncIterator()
    #expect(await iterator.next()?.isEmpty == true)
    let id = try await presence.begin(
      .init(kind: .controlling, summary: "Opening Notes"), context: voice)
    #expect(await iterator.next()?.first?.id == id)
  }

  @Test("Descriptions name what is touched and never what is typed")
  func descriptions() {
    #expect(
      DesktopPresence.click(DesktopClickInput(ref: "@a:e1", label: "Save", kind: "double_click"))
        == ScreenPresenceAction(
          kind: .controlling, summary: "Double-clicking Save", realInput: true))
    #expect(
      DesktopPresence.press(DesktopPressInput(keys: "cmd+s", app: "Notes", label: "save the note"))
        .summary == "Pressing cmd+s in Notes to save the note")
    #expect(
      DesktopPresence.press(DesktopPressInput(keys: "return", label: "")).realInput)
    #expect(
      DesktopPresence.snapshot(DesktopSnapshotInput()).summary == "Reading the app in front")
    #expect(
      DesktopPresence.find(DesktopFindInput(app: "Mail", name: "Archive")).summary
        == "Looking for “Archive” in Mail")
    #expect(DesktopPresence.clipped(String(repeating: "a", count: 200)).count == 80)
  }
}
