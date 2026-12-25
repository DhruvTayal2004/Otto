import Foundation
import Testing

@testable import OttoMedia

@Suite("Audio clip loudness and silence")
struct AudioClipAnalysisTests {
  private let rate = 16_000.0

  private func tone(seconds: Double, amplitude: Float, frequency: Double = 440) -> [Float] {
    (0..<Int(seconds * rate)).map {
      amplitude * Float(sin(2 * .pi * frequency * Double($0) / rate))
    }
  }
  private func silence(seconds: Double) -> [Float] {
    [Float](repeating: 0, count: Int(seconds * rate))
  }

  @Test("Digital silence is silent and reports the level floor")
  func digitalSilence() {
    let report = AudioClipAnalyzer.analyze(samples: silence(seconds: 3), sampleRate: rate)
    #expect(report.isSilent)
    #expect(report.durationSeconds == 3)
    #expect(report.averageLevelDBFS == AudioClipAnalyzer.floorDBFS)
    #expect(report.peakLevelDBFS == AudioClipAnalyzer.floorDBFS)
    #expect(report.soundLevelDBFS == nil)
    #expect(report.soundSeconds == 0)
    #expect(report.silentSeconds == 3)
    #expect(report.longestSilenceSeconds == 3)
    #expect(report.firstSoundAtSeconds == nil)
    #expect(report.levelPerSecondDBFS == [-120, -120, -120])
  }

  @Test("A full-scale sine measures about -3 dBFS average and 0 dBFS peak")
  func fullScaleSine() {
    let report = AudioClipAnalyzer.analyze(
      samples: tone(seconds: 2, amplitude: 1), sampleRate: rate)
    #expect(!report.isSilent)
    #expect(abs(report.averageLevelDBFS - -3.0) < 0.2)
    #expect(abs(report.peakLevelDBFS) < 0.1)
    #expect(report.soundSeconds == 2)
    #expect(report.silentSeconds == 0)
    #expect(report.firstSoundAtSeconds == 0)
  }

  @Test("Sound that stops is located: when it started, when it ended, how long the quiet lasted")
  func soundThenSilence() {
    // One second of quiet, two of speech-level tone, three of quiet: a call that ended.
    let samples =
      silence(seconds: 1) + tone(seconds: 2, amplitude: 0.1) + silence(seconds: 3)
    let report = AudioClipAnalyzer.analyze(samples: samples, sampleRate: rate)
    #expect(!report.isSilent)
    #expect(report.durationSeconds == 6)
    #expect(abs(report.soundSeconds - 2) < 0.06)
    #expect(abs(report.silentSeconds - 4) < 0.06)
    #expect(abs((report.firstSoundAtSeconds ?? -1) - 1) < 0.06)
    #expect(abs((report.lastSoundAtSeconds ?? -1) - 3) < 0.06)
    #expect(abs(report.longestSilenceSeconds - 3) < 0.06)
    #expect(abs((report.soundLevelDBFS ?? 0) - -23.0) < 0.3)
    #expect(report.levelPerSecondDBFS.count == 6)
    #expect(report.levelPerSecondDBFS[0] == -120)
    #expect(abs(report.levelPerSecondDBFS[1] - -23.0) < 0.3)
    #expect(report.levelPerSecondDBFS[5] == -120)
  }

  @Test("Faint noise under the threshold is silence; the threshold can be moved")
  func thresholdDecidesSilence() {
    let hiss = tone(seconds: 1, amplitude: 0.0003)  // about -73 dBFS
    #expect(AudioClipAnalyzer.analyze(samples: hiss, sampleRate: rate).isSilent)
    #expect(
      !AudioClipAnalyzer.analyze(samples: hiss, sampleRate: rate, silenceThresholdDBFS: -80)
        .isSilent)
  }

  @Test("An empty clip and broken samples do not crash or report sound")
  func degenerateInput() {
    let empty = AudioClipAnalyzer.analyze(samples: [], sampleRate: rate)
    #expect(empty.isSilent)
    #expect(empty.durationSeconds == 0)
    #expect(empty.levelPerSecondDBFS.isEmpty)
    let broken = AudioClipAnalyzer.analyze(samples: [.nan, .infinity, 0], sampleRate: rate)
    #expect(broken.isSilent)
  }

  @Test("The WAV the speech engine reads is 16-bit mono at the clip's rate")
  func waveFile() {
    let data = PCMWaveWriter.data(samples: [0, 1, -1, 0.5, 2, .nan], sampleRate: 48_000)
    #expect(data.count == 44 + 12)
    #expect(String(decoding: data.prefix(4), as: UTF8.self) == "RIFF")
    #expect(String(decoding: data[8..<16], as: UTF8.self) == "WAVEfmt ")
    func int<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T {
      data.subdata(in: offset..<offset + MemoryLayout<T>.size)
        .withUnsafeBytes { T(littleEndian: $0.loadUnaligned(as: T.self)) }
    }
    #expect(int(22, UInt16.self) == 1)  // mono
    #expect(int(24, UInt32.self) == 48_000)
    #expect(int(34, UInt16.self) == 16)
    #expect(int(40, UInt32.self) == 12)
    #expect(int(44, Int16.self) == 0)
    #expect(int(46, Int16.self) == Int16.max)
    #expect(int(48, Int16.self) == -Int16.max)
    #expect(int(52, Int16.self) == Int16.max)  // out-of-range is clamped, not wrapped
    #expect(int(54, Int16.self) == 0)  // NaN becomes silence
  }
}

@Suite("System audio listener")
struct SystemAudioListenerTests {
  @Test("One capture at a time, and the indicator hears about its start and end")
  func singleCaptureAndActivity() async throws {
    let capturer = GatedCapturer()
    let listener = SystemAudioListener(capturer: capturer)
    let activity = ActivityLog()
    let watcher = Task {
      for await change in listener.activityChanges { await activity.record(change) }
    }
    defer { watcher.cancel() }

    let first = Task {
      try await listener.listen(target: .app("Music"), seconds: 5, requestedBy: "An agent")
    }
    try await eventually { await listener.current() != nil }
    let current = try #require(await listener.current())
    #expect(current.targetDescription == "Music")
    #expect(current.requestedBy == "An agent")
    #expect(current.seconds == 5)

    await #expect(throws: SystemAudioCaptureError.busy("Music")) {
      try await listener.listen(target: .system, seconds: 1)
    }

    capturer.finish()
    let captured = try await first.value
    #expect(captured.samples == [0.25, -0.25])
    #expect(await listener.current() == nil)
    try await eventually { await activity.changes.count == 2 }
    #expect(await activity.changes.first??.targetDescription == "Music")
    #expect(await activity.changes.last == .some(nil))
  }

  @Test("Stop ends the capture, returns no audio and frees the listener")
  func stopDiscardsTheCapture() async throws {
    let capturer = GatedCapturer()
    let listener = SystemAudioListener(capturer: capturer)
    let running = Task { try await listener.listen(target: .system, seconds: 30) }
    try await eventually { await listener.current() != nil }

    await listener.stop()

    await #expect(throws: SystemAudioCaptureError.stoppedByPerson) { try await running.value }
    #expect(await listener.current() == nil)
    // The next capture is not blocked by the stopped one.
    let next = Task { try await listener.listen(target: .system, seconds: 1) }
    try await eventually { await listener.current() != nil }
    capturer.finish()
    _ = try await next.value
  }

  @Test("Clips are capped at thirty seconds")
  func durationIsCapped() async throws {
    let capturer = GatedCapturer()
    let listener = SystemAudioListener(capturer: capturer)
    let running = Task { try await listener.listen(target: .system, seconds: 600) }
    try await eventually { await listener.current() != nil }
    #expect(await listener.current()?.seconds == SystemAudioListener.maximumSeconds)
    capturer.finish()
    _ = try await running.value
    #expect(capturer.requestedSeconds == [30])
  }

  private func eventually(_ condition: () async -> Bool) async throws {
    for _ in 0..<500 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Timed out waiting for the listener")
  }
}

private actor ActivityLog {
  private(set) var changes: [AudioListeningActivity?] = []
  func record(_ change: AudioListeningActivity?) { changes.append(change) }
}

/// Holds a capture open until the test releases it, and honours cancellation like the real one.
private final class GatedCapturer: SystemAudioCapturing, @unchecked Sendable {
  private let lock = NSLock()
  private var released = false
  private var seconds: [Double] = []
  var requestedSeconds: [Double] { lock.withLock { seconds } }

  func finish() { lock.withLock { released = true } }
  func hasPermission() -> Bool { true }
  func capture(target: AudioCaptureTarget, seconds: Double, includeOtto: Bool) async throws
    -> CapturedAudio
  {
    lock.withLock { self.seconds.append(seconds) }
    while !lock.withLock({ released }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    lock.withLock { released = false }
    return CapturedAudio(samples: [0.25, -0.25], sampleRate: 16_000, targetDescription: "Fixture")
  }
}
