import Foundation

/// What to listen to: everything the Mac is playing, or one app.
public enum AudioCaptureTarget: Sendable, Equatable {
  case system
  /// An app's name ("Music") or bundle identifier ("com.apple.Music").
  case app(String)
}

/// A clip held in memory only. Nothing here is ever written to disk by the capture itself.
public struct CapturedAudio: Sendable, Equatable {
  /// Mono samples between -1 and 1.
  public var samples: [Float]
  public var sampleRate: Double
  /// What was actually listened to, for the person and the caller ("Music", "Everything this Mac
  /// is playing").
  public var targetDescription: String
  /// False when the system delivered no audio at all, which is what happens when nothing plays.
  public var receivedAudio: Bool

  public init(
    samples: [Float], sampleRate: Double, targetDescription: String, receivedAudio: Bool = true
  ) {
    self.samples = samples
    self.sampleRate = sampleRate
    self.targetDescription = targetDescription
    self.receivedAudio = receivedAudio
  }
}

public enum SystemAudioCaptureError: Error, LocalizedError, Equatable {
  case permissionDenied
  case appNotFound(String, running: [String])
  case noDisplay
  case busy(String)
  case stoppedByPerson
  case captureFailed(String)

  public var errorDescription: String? {
    switch self {
    case .permissionDenied:
      "Otto needs the Screen & System Audio Recording permission to hear what the Mac is playing. Grant it in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch Otto and try again."
    case .appNotFound(let name, let running):
      "No running app matches \"\(name)\"."
        + (running.isEmpty ? "" : " Running apps include: \(running.joined(separator: ", ")).")
    case .noDisplay:
      "No display is available, and macOS captures audio through a display."
    case .busy(let target):
      "Otto is already listening to \(target). Only one capture runs at a time; try again when it ends."
    case .stoppedByPerson:
      "The person stopped the audio capture, so nothing was heard or kept."
    case .captureFailed(let reason):
      "Listening failed: \(reason)"
    }
  }
}

/// The part that touches the system, behind a seam so tests can feed samples.
public protocol SystemAudioCapturing: Sendable {
  /// Whether macOS has already granted the capture permission. Never prompts.
  func hasPermission() -> Bool
  /// Listens for `seconds` and returns the samples. Cancelling the task ends the capture early
  /// and throws.
  func capture(target: AudioCaptureTarget, seconds: Double, includeOtto: Bool) async throws
    -> CapturedAudio
}

/// One capture in progress, for the on-screen indicator.
public struct AudioListeningActivity: Sendable, Equatable, Identifiable {
  public var id: UUID
  public var targetDescription: String
  /// Who asked: an agent's name, or nil for Otto itself.
  public var requestedBy: String?
  public var seconds: Double
  public var startedAt: Date
}

/// Runs short, consented audio captures one at a time and tells the app while one is running so
/// it can show the indicator. The audio never leaves memory here.
public actor SystemAudioListener {
  public static let maximumSeconds = 30.0

  private let capturer: any SystemAudioCapturing
  private var activity: AudioListeningActivity?
  private var task: Task<CapturedAudio, any Error>?
  private let continuation: AsyncStream<AudioListeningActivity?>.Continuation
  /// The capture in progress, or nil when none is. The app observes this for its indicator.
  public nonisolated let activityChanges: AsyncStream<AudioListeningActivity?>

  public init(capturer: any SystemAudioCapturing = defaultSystemAudioCapturer()) {
    self.capturer = capturer
    var continuation: AsyncStream<AudioListeningActivity?>.Continuation!
    activityChanges = AsyncStream { continuation = $0 }
    self.continuation = continuation
  }

  public func current() -> AudioListeningActivity? { activity }

  public nonisolated func hasPermission() -> Bool { capturer.hasPermission() }

  /// Ends the capture in progress, for the indicator's Stop button. The waiting caller gets
  /// `stoppedByPerson` and no audio.
  public func stop() { task?.cancel() }

  public func listen(
    target: AudioCaptureTarget, seconds: Double, includeOtto: Bool = true,
    requestedBy: String? = nil
  ) async throws -> CapturedAudio {
    if let activity { throw SystemAudioCaptureError.busy(activity.targetDescription) }
    let duration = min(Self.maximumSeconds, max(0.5, seconds))
    let description: String
    switch target {
    case .system: description = "everything this Mac is playing"
    case .app(let name): description = name
    }
    let started = AudioListeningActivity(
      id: UUID(), targetDescription: description, requestedBy: requestedBy, seconds: duration,
      startedAt: .now)
    activity = started
    continuation.yield(started)
    let capturer = capturer
    let task = Task {
      try await capturer.capture(target: target, seconds: duration, includeOtto: includeOtto)
    }
    self.task = task
    defer {
      self.task = nil
      activity = nil
      continuation.yield(nil)
    }
    do {
      return try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
    } catch is CancellationError {
      throw SystemAudioCaptureError.stoppedByPerson
    }
  }
}
