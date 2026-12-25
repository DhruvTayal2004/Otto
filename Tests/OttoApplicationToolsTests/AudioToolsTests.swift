import Foundation
import OttoMedia
import OttoTools
import Testing

@testable import OttoApplicationTools

/// Returns a fixed clip, so the tool's reporting and file handling are tested without the Mac's
/// audio or its permission.
private struct FixedCapturer: SystemAudioCapturing {
  var samples: [Float]
  var receivedAudio = true
  var permitted = true

  func hasPermission() -> Bool { permitted }

  func capture(target: AudioCaptureTarget, seconds: Double, includeOtto: Bool) async throws
    -> CapturedAudio
  {
    guard permitted else { throw SystemAudioCaptureError.permissionDenied }
    let name: String
    switch target {
    case .system: name = "Everything this Mac is playing"
    case .app(let app): name = app
    }
    return CapturedAudio(
      samples: samples, sampleRate: 16_000, targetDescription: name, receivedAudio: receivedAudio)
  }
}

/// What the transcriber saw: the clip's path and whether the file existed while it ran.
private actor ClipSightings {
  private(set) var paths: [URL] = []
  private(set) var existedDuringCall = false
  private(set) var permissions: Int?

  func saw(_ url: URL) {
    paths.append(url)
    existedDuringCall = FileManager.default.fileExists(atPath: url.path)
    permissions =
      (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?
      .intValue
  }
}

@Suite("Audio listening tools")
struct AudioToolsTests {
  private let context = ToolContext(
    actorID: "agent", scopes: [.canvasRead, .canvasWrite], source: .agent)

  private static func tone(seconds: Double = 1, amplitude: Float = 0.2) -> [Float] {
    (0..<Int(seconds * 16_000)).map { amplitude * Float(sin(Double($0) * 2 * .pi * 440 / 16_000)) }
  }

  private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(
      path: "otto-audio-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @Test("Every capture needs the person's approval and the status check does not")
  func consent() {
    #expect(AudioListenTool.definition.requiresConfirmation)
    #expect(AudioListenTool.definition.name == "audio.listen")
    #expect(!AudioStatusTool.definition.requiresConfirmation)
  }

  @Test("A silent clip is reported silent and never reaches the speech engine")
  func silentClip() async throws {
    let sightings = ClipSightings()
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let tool = AudioListenTool(
      listener: SystemAudioListener(
        capturer: FixedCapturer(samples: Array(repeating: 0, count: 16_000))),
      transcriber: { url in
        await sightings.saw(url)
        return .text("should not happen")
      }, temporaryDirectory: directory)

    let output = try await tool.call(AudioListenInput(seconds: 1), context: context)

    #expect(output.loudness.isSilent)
    #expect(output.speechStatus == "skipped_silent")
    #expect(output.speech == nil)
    #expect(!output.audioKept)
    #expect(await sightings.paths.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  @Test("Speech is returned, and the clip file is private and gone afterwards")
  func transcribesAndDeletes() async throws {
    let sightings = ClipSightings()
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let tool = AudioListenTool(
      listener: SystemAudioListener(capturer: FixedCapturer(samples: Self.tone())),
      transcriber: { url in
        await sightings.saw(url)
        return .text("the meeting has ended")
      }, temporaryDirectory: directory)

    let output = try await tool.call(
      AudioListenInput(seconds: 1, app: "Music"), context: context)

    #expect(output.target == "Music")
    #expect(!output.loudness.isSilent)
    #expect(output.speechStatus == "transcribed")
    #expect(output.speech == "the meeting has ended")
    #expect(output.message.contains("the meeting has ended"))
    #expect(!output.audioKept)
    let clip = try #require(await sightings.paths.first)
    #expect(await sightings.existedDuringCall)
    #expect(await sightings.permissions == 0o600)
    #expect(!FileManager.default.fileExists(atPath: clip.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    // The caller is told what was heard, never where it was.
    let json = String(decoding: try JSONEncoder().encode(output), as: UTF8.self)
    #expect(!json.contains("clip.wav"))
    #expect(!json.contains(directory.lastPathComponent))
  }

  @Test("Sound without speech, a missing engine and a declined transcript are told apart")
  func speechStatuses() async throws {
    let listener = SystemAudioListener(capturer: FixedCapturer(samples: Self.tone()))
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }

    let music = try await AudioListenTool(
      listener: listener, transcriber: { _ in .noSpeech }, temporaryDirectory: directory
    ).call(AudioListenInput(seconds: 1), context: context)
    #expect(music.speechStatus == "no_speech")

    let failed = try await AudioListenTool(
      listener: listener, transcriber: { _ in .unavailable("Speech recognition is off.") },
      temporaryDirectory: directory
    ).call(AudioListenInput(seconds: 1), context: context)
    #expect(failed.speechStatus == "unavailable")
    #expect(failed.speechNote == "Speech recognition is off.")

    let noEngine = try await AudioListenTool(
      listener: listener, transcriber: nil, temporaryDirectory: directory
    ).call(AudioListenInput(seconds: 1), context: context)
    #expect(noEngine.speechStatus == "unavailable")
    #expect(!noEngine.loudness.isSilent)

    let loudnessOnly = try await AudioListenTool(
      listener: listener, transcriber: { _ in .text("unused") }, temporaryDirectory: directory
    ).call(AudioListenInput(seconds: 1, transcribe: false), context: context)
    #expect(loudnessOnly.speechStatus == "not_requested")
    #expect(loudnessOnly.speech == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  @Test("No audio from macOS is reported as nothing playing")
  func nothingDelivered() async throws {
    let tool = AudioListenTool(
      listener: SystemAudioListener(
        capturer: FixedCapturer(samples: [], receivedAudio: false)), transcriber: nil)
    let output = try await tool.call(AudioListenInput(seconds: 2), context: context)
    #expect(!output.receivedAudio)
    #expect(output.loudness.isSilent)
    #expect(output.message.contains("no audio"))
  }

  @Test("Out-of-range lengths, thresholds and app names are refused before listening")
  func refusesBadInput() async throws {
    let tool = AudioListenTool(
      listener: SystemAudioListener(capturer: FixedCapturer(samples: Self.tone())),
      transcriber: nil)
    for input in [
      AudioListenInput(seconds: 0.5), AudioListenInput(seconds: 31),
      AudioListenInput(seconds: .nan), AudioListenInput(seconds: 2, silenceThresholdDb: 0),
      AudioListenInput(seconds: 2, app: "Mu\nsic"),
    ] {
      await #expect(throws: ToolRegistryError.self) {
        _ = try await tool.call(input, context: context)
      }
    }
  }

  @Test("A missing macOS permission is explained, not a crash")
  func permissionMissing() async throws {
    let listener = SystemAudioListener(
      capturer: FixedCapturer(samples: [], permitted: false))
    await #expect(throws: ToolRegistryError.self) {
      _ = try await AudioListenTool(listener: listener, transcriber: nil)
        .call(AudioListenInput(seconds: 1), context: context)
    }
    let status = try await AudioStatusTool(listener: listener, transcriptionConnected: false)
      .call(AudioStatusInput(), context: context)
    #expect(!status.permissionGranted)
    #expect(!status.listening)
    #expect(status.maximumSeconds == 30)
  }
}
