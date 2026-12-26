import AppKit
import Foundation
import OttoApplicationTools
import OttoServices
import OttoTools
import OttoVoice
import SwiftUI
import Testing

@testable import OttoApp

@Suite("Screen presence indicator")
@MainActor
struct ScreenPresenceIndicatorTests {
  private func activity(
    _ kind: ScreenPresenceActivity.Kind, _ summary: String, source: ToolInvocationSource = .agent,
    at seconds: TimeInterval, finished: Bool = false, realInput: Bool = false
  ) -> ScreenPresenceActivity {
    let start = Date(timeIntervalSince1970: seconds)
    return ScreenPresenceActivity(
      kind: kind, summary: summary, realInput: realInput, actorID: "a", source: source,
      sourceNodeID: nil, startedAt: start,
      finishedAt: finished ? start.addingTimeInterval(0.2) : nil
    )
  }

  @Test("The newest desktop action and the microphone each get a row")
  func rows() {
    let rows = ScreenPresenceRows.rows(
      activities: [
        activity(.looking, "Reading Mail", at: 1, finished: true),
        activity(.controlling, "Clicking Archive", at: 2, realInput: true),
      ],
      microphone: ScreenPresenceMicrophone(mode: .talk, state: .callingTool),
      requesterName: { _ in "asked by Scout" })
    #expect(rows.map(\.kind) == [.controlling, .listening])
    #expect(rows[0].title == "Otto is using your Mac")
    #expect(rows[0].detail == "Clicking Archive · asked by Scout · real input")
    #expect(rows[1].detail == "Microphone on · working")
  }

  @Test("Reading alone says looking; nothing at all shows nothing")
  func lookingAndEmpty() {
    let looking = ScreenPresenceRows.rows(
      activities: [activity(.looking, "Reading Notes", source: .voice, at: 1)], microphone: nil,
      requesterName: ScreenPresenceRows.fallbackRequester)
    #expect(looking.first?.title == "Otto is looking at your screen")
    #expect(looking.first?.detail == "Reading Notes · asked by voice")
    #expect(
      ScreenPresenceRows.rows(activities: [], microphone: nil, requesterName: { _ in "" }).isEmpty)
    #expect(
      ScreenPresenceRows.microphoneDetail(.init(mode: .dictate, state: .sleeping))
        == "Microphone on · dictation")
  }

  @Test("app.open's settings sections are exactly the Settings window's pages")
  func settingsSectionsMatch() {
    #expect(AppOpenTool.settingsSections == OttoSettingsPage.allCases.map(\.rawValue))
  }

  /// Opt-in visual check. Set OTTO_PRESENCE_SNAPSHOT_DIR to write PNGs.
  @Test func renderIndicator() throws {
    guard let output = ProcessInfo.processInfo.environment["OTTO_PRESENCE_SNAPSHOT_DIR"] else {
      return
    }
    let cases: [(String, [ScreenPresenceRow])] = [
      (
        "presence-controlling",
        [
          .init(
            kind: .controlling, title: "Otto is using your Mac",
            detail: "Clicking the Archive button in Mail · asked by Scout")
        ]
      ),
      (
        "presence-listening",
        [
          .init(
            kind: .listening, title: "Otto is listening",
            detail: "Microphone on · voice conversation")
        ]
      ),
      (
        "presence-both",
        [
          .init(
            kind: .controlling, title: "Otto is using your Mac",
            detail: "Typing into the To field · asked by voice"),
          .init(kind: .listening, title: "Otto is listening", detail: "Microphone on · working"),
        ]
      ),
    ]
    for (name, rows) in cases {
      let size = CGSize(
        width: 360, height: ScreenPresenceIndicatorView.height(rowCount: rows.count))
      let view = ZStack {
        Color(red: 0.25, green: 0.3, blue: 0.36)
        ScreenPresenceIndicatorView(rows: rows, onStop: {}).padding(8)
      }
      .frame(width: size.width + 16, height: size.height + 16)
      let host = NSHostingView(rootView: view)
      host.frame = CGRect(
        origin: .zero, size: CGSize(width: size.width + 16, height: size.height + 16))
      host.layoutSubtreeIfNeeded()
      let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: bitmap)
      let png = try #require(bitmap.representation(using: .png, properties: [:]))
      try png.write(to: URL(fileURLWithPath: "\(output)/\(name).png"))
    }
  }
}
