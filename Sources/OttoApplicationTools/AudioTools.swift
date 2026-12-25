import Foundation
import OttoMedia
import OttoTools

/// What the on-device speech engine made of a clip.
public enum AudioTranscriptOutcome: Sendable, Equatable {
  case text(String)
  case noSpeech
  /// No engine is installed or allowed, or it failed; the reason is for the person.
  case unavailable(String)
}

/// Transcribes a clip file on this Mac. Injected because the speech engines live above this
/// module. It must not copy or keep the file: the caller deletes it as soon as this returns.
public typealias AudioClipTranscriber = @Sendable (URL) async -> AudioTranscriptOutcome

public struct AudioListenInput: Codable, Sendable {
  /// How long to listen, 1 to 30 seconds. Defaults to 5.
  public var seconds: Double?
  /// An app name or bundle identifier; omit to hear everything the Mac is playing.
  public var app: String?
  /// Whether to transcribe speech in the clip on this Mac. Defaults to true.
  public var transcribe: Bool?
  /// Whether Otto's own sound (its voice, media it plays) is part of a whole-Mac capture.
  /// Defaults to true.
  public var includeOtto: Bool?
  /// Level below which audio counts as silence, in dBFS. Defaults to -60.
  public var silenceThresholdDb: Double?
  /// Why the clip is needed, shown on the approval card.
  public var label: String?

  public init(
    seconds: Double? = nil, app: String? = nil, transcribe: Bool? = nil,
    includeOtto: Bool? = nil, silenceThresholdDb: Double? = nil, label: String? = nil
  ) {
    self.seconds = seconds
    self.app = app
    self.transcribe = transcribe
    self.includeOtto = includeOtto
    self.silenceThresholdDb = silenceThresholdDb
    self.label = label
  }
}

public struct AudioListenOutput: Codable, Sendable, Equatable {
  /// What was listened to.
  public var target: String
  public var loudness: AudioLoudnessReport
  /// The words heard, when there were any and an engine could transcribe them.
  public var speech: String?
  /// transcribed, no_speech, skipped_silent, not_requested or unavailable.
  public var speechStatus: String
  /// Why there is no transcript, when there is none.
  public var speechNote: String?
  /// False when macOS delivered no audio at all, which is what happens when nothing is playing.
  public var receivedAudio: Bool
  /// Always false: the clip is analysed in memory and discarded.
  public var audioKept: Bool
  public var message: String
}

/// Lets an agent hear a few seconds of what the Mac, or one app, is playing: whether it is
/// silent, how loud it is, and what is said. The person approves every capture, an indicator
/// shows while it runs, and the audio is never kept: it is analysed in memory, and the one
/// temporary file the speech engine needs is deleted before this returns.
public struct AudioListenTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "audio.listen",
    description:
      "Listens to a short clip (1-30 seconds) of what this Mac or one app is playing and reports whether it is silent, how loud it is (dBFS, overall and second by second), and the speech in it, transcribed on this Mac. Use it to check sound you cannot otherwise observe, e.g. that an app went quiet after a meeting ended or that a video is actually playing. The person approves each capture and sees an indicator while it runs. The audio is never saved or sent anywhere. Needs the one-time macOS Screen & System Audio Recording permission.",
    inputSchema: .objectSchema(
      properties: [
        "seconds": .numberSchema(description: "How long to listen, 1 to 30 seconds (default 5)"),
        "app": .stringSchema(
          description:
            "App name or bundle identifier to hear only that app, e.g. Otto, Music, Google Chrome. Omit to hear everything the Mac is playing."
        ),
        "transcribe": .booleanSchema(
          description: "Transcribe speech in the clip on this Mac (default true)"),
        "includeOtto": .booleanSchema(
          description:
            "For a whole-Mac capture, whether Otto's own sound is included (default true)"),
        "silenceThresholdDb": .numberSchema(
          description: "Level below which audio counts as silence, in dBFS (default -60)"),
        "label": .stringSchema(description: "Why the clip is needed, for the approval card"),
      ]),
    outputSchema: .objectSchema(),
    requiredScopes: [.canvasRead, .canvasWrite],
    riskLevel: .consequential,
    requiresConfirmation: true
  )

  private let listener: SystemAudioListener
  private let transcriber: AudioClipTranscriber?
  private let temporaryDirectory: URL

  public init(
    listener: SystemAudioListener, transcriber: AudioClipTranscriber?,
    temporaryDirectory: URL = FileManager.default.temporaryDirectory
  ) {
    self.listener = listener
    self.transcriber = transcriber
    self.temporaryDirectory = temporaryDirectory
  }

  public func call(_ input: AudioListenInput, context: ToolContext) async throws
    -> AudioListenOutput
  {
    let seconds = input.seconds ?? 5
    guard seconds.isFinite, seconds >= 1, seconds <= SystemAudioListener.maximumSeconds else {
      throw ToolRegistryError.invalidInput(
        "seconds must be between 1 and \(Int(SystemAudioListener.maximumSeconds))")
    }
    let threshold = input.silenceThresholdDb ?? AudioClipAnalyzer.defaultSilenceThresholdDBFS
    guard threshold.isFinite, threshold >= -100, threshold <= -10 else {
      throw ToolRegistryError.invalidInput("silenceThresholdDb must be between -100 and -10")
    }
    let target: AudioCaptureTarget
    if let app = input.app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
      guard app.count <= 200, !app.unicodeScalars.contains(where: { $0.value < 32 }) else {
        throw ToolRegistryError.invalidInput("app must be an app name or bundle identifier")
      }
      target = .app(app)
    } else {
      target = .system
    }

    let captured: CapturedAudio
    do {
      captured = try await listener.listen(
        target: target, seconds: seconds, includeOtto: input.includeOtto ?? true,
        requestedBy: context.source == .agent ? "An agent" : nil)
    } catch let error as SystemAudioCaptureError {
      throw ToolRegistryError.invalidInput(error.localizedDescription)
    }
    let loudness = AudioClipAnalyzer.analyze(
      samples: captured.samples, sampleRate: captured.sampleRate,
      silenceThresholdDBFS: threshold)

    var speech: String?
    var status = "not_requested"
    var note: String?
    if input.transcribe ?? true {
      if loudness.isSilent {
        status = "skipped_silent"
        note = "The clip was silent, so there was nothing to transcribe."
      } else if let transcriber {
        switch try await transcribe(captured, with: transcriber) {
        case .text(let text):
          speech = text
          status = "transcribed"
        case .noSpeech:
          status = "no_speech"
          note = "There was sound but no speech was recognised (music, tones or noise)."
        case .unavailable(let reason):
          status = "unavailable"
          note = reason
        }
      } else {
        status = "unavailable"
        note = "No on-device speech engine is connected."
      }
    }

    return AudioListenOutput(
      target: captured.targetDescription,
      loudness: loudness,
      speech: speech,
      speechStatus: status,
      speechNote: note,
      receivedAudio: captured.receivedAudio,
      audioKept: false,
      message: Self.summary(captured: captured, loudness: loudness, speech: speech)
    )
  }

  /// The speech engines read a file, so the clip exists on disk only for this call: in a folder
  /// only this user can open, removed on every way out.
  private func transcribe(_ captured: CapturedAudio, with transcriber: AudioClipTranscriber)
    async throws -> AudioTranscriptOutcome
  {
    let directory = temporaryDirectory.appending(
      path: "otto-listen-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let clip = directory.appending(path: "clip.wav")
    try PCMWaveWriter.data(samples: captured.samples, sampleRate: captured.sampleRate)
      .write(to: clip, options: [.atomic])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: clip.path)
    return await transcriber(clip)
  }

  static func summary(captured: CapturedAudio, loudness: AudioLoudnessReport, speech: String?)
    -> String
  {
    let length = String(format: "%.1f", loudness.durationSeconds)
    let target = captured.targetDescription
    guard captured.receivedAudio else {
      return
        "Listened to \(target) but macOS delivered no audio, which is what happens when nothing is playing. Treat it as silent. Nothing was kept."
    }
    if loudness.isSilent {
      return "\(target) was silent for the whole \(length)s clip. Nothing was kept."
    }
    let level = String(format: "%.0f", loudness.soundLevelDBFS ?? loudness.averageLevelDBFS)
    let sound = String(format: "%.1f", loudness.soundSeconds)
    let heard = speech.map { " Speech heard: \"\($0.prefix(240))\"" } ?? ""
    return
      "\(target) had sound for \(sound)s of \(length)s, at about \(level) dBFS.\(heard) Nothing was kept."
  }
}

public struct AudioStatusInput: Codable, Sendable {
  public init() {}
}

public struct AudioStatusOutput: Codable, Sendable, Equatable {
  public var listening: Bool
  /// What is being heard right now, when a capture is running.
  public var listeningTo: String?
  /// Whether macOS has granted Screen & System Audio Recording to Otto.
  public var permissionGranted: Bool
  public var transcriptionConnected: Bool
  public var maximumSeconds: Double
  public var message: String
}

public struct AudioStatusTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "audio.status",
    description:
      "Reports whether Otto can hear the Mac's audio (the macOS permission), whether a capture is running now, and the longest clip audio.listen takes. Captures nothing.",
    inputSchema: .objectSchema(properties: [:], required: []),
    outputSchema: .objectSchema(),
    requiredScopes: [.canvasRead],
    riskLevel: .read
  )

  private let listener: SystemAudioListener
  private let transcriptionConnected: Bool

  public init(listener: SystemAudioListener, transcriptionConnected: Bool) {
    self.listener = listener
    self.transcriptionConnected = transcriptionConnected
  }

  public func call(_ input: AudioStatusInput, context: ToolContext) async throws
    -> AudioStatusOutput
  {
    let current = await listener.current()
    let granted = listener.hasPermission()
    return AudioStatusOutput(
      listening: current != nil,
      listeningTo: current?.targetDescription,
      permissionGranted: granted,
      transcriptionConnected: transcriptionConnected,
      maximumSeconds: SystemAudioListener.maximumSeconds,
      message: granted
        ? "Otto can hear this Mac's audio. Each audio.listen capture still needs the person's approval."
        : "Otto cannot hear this Mac's audio yet. The person grants it once in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunches Otto."
    )
  }
}
