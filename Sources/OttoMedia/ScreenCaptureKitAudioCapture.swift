import Foundation

#if canImport(ScreenCaptureKit)
  import AVFoundation
  import CoreGraphics
  import ScreenCaptureKit

  public func defaultSystemAudioCapturer() -> any SystemAudioCapturing {
    ScreenCaptureKitAudioCapture()
  }

  /// Hears what the Mac or one app is playing through ScreenCaptureKit's audio stream. Only audio
  /// is taken: the video side of the stream is set as small and slow as the system allows and its
  /// frames are discarded. Samples are collected in memory and handed back; no file is written.
  public struct ScreenCaptureKitAudioCapture: SystemAudioCapturing {
    public init() {}

    public func hasPermission() -> Bool { CGPreflightScreenCaptureAccess() }

    public func capture(target: AudioCaptureTarget, seconds: Double, includeOtto: Bool)
      async throws -> CapturedAudio
    {
      let content: SCShareableContent
      do {
        content = try await SCShareableContent.excludingDesktopWindows(
          false, onScreenWindowsOnly: false)
      } catch {
        throw SystemAudioCaptureError.permissionDenied
      }
      guard let display = content.displays.first else { throw SystemAudioCaptureError.noDisplay }

      let filter: SCContentFilter
      let description: String
      switch target {
      case .system:
        let own = ProcessInfo.processInfo.processIdentifier
        filter = SCContentFilter(
          display: display,
          excludingApplications: includeOtto
            ? [] : content.applications.filter { $0.processID == own },
          exceptingWindows: [])
        description = "Everything this Mac is playing"
      case .app(let query):
        let matches = Self.applications(matching: query, in: content.applications)
        guard let first = matches.first else {
          let names = Set(content.applications.map(\.applicationName).filter { !$0.isEmpty })
          throw SystemAudioCaptureError.appNotFound(
            query, running: names.sorted().prefix(25).map { $0 })
        }
        filter = SCContentFilter(display: display, including: matches, exceptingWindows: [])
        description = first.applicationName.isEmpty ? query : first.applicationName
      }

      let configuration = SCStreamConfiguration()
      configuration.capturesAudio = true
      configuration.excludesCurrentProcessAudio = target == .system && !includeOtto
      configuration.sampleRate = 48_000
      configuration.channelCount = 2
      // The video side cannot be switched off; keep it negligible.
      configuration.width = 2
      configuration.height = 2
      configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
      configuration.showsCursor = false

      let sink = AudioSampleSink(maximumSamples: Int((seconds + 1) * 48_000))
      let stream = SCStream(filter: filter, configuration: configuration, delegate: sink)
      let queue = DispatchQueue(label: "otto.audio-listener")
      do {
        try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: queue)
        // Taking the video frames too stops the system logging each one as dropped.
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
      } catch {
        throw CGPreflightScreenCaptureAccess()
          ? SystemAudioCaptureError.captureFailed(error.localizedDescription)
          : SystemAudioCaptureError.permissionDenied
      }
      do {
        try await Task.sleep(for: .seconds(seconds))
      } catch {
        try? await stream.stopCapture()
        sink.discard()
        throw CancellationError()
      }
      try? await stream.stopCapture()
      if let failure = sink.failure, sink.sampleCount == 0 {
        throw SystemAudioCaptureError.captureFailed(failure)
      }
      let captured = sink.take()
      return CapturedAudio(
        samples: captured.samples, sampleRate: captured.sampleRate,
        targetDescription: description, receivedAudio: !captured.samples.isEmpty)
    }

    /// The app the caller named plus its helper processes, which is where browsers and many
    /// players actually make their sound. Matches a bundle identifier or a name, ignoring case.
    static func applications(matching query: String, in applications: [SCRunningApplication])
      -> [SCRunningApplication]
    {
      let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard !wanted.isEmpty else { return [] }
      let exact = applications.filter {
        $0.bundleIdentifier.lowercased() == wanted || $0.applicationName.lowercased() == wanted
      }
      guard !exact.isEmpty else { return [] }
      let bundles = Set(exact.map { $0.bundleIdentifier.lowercased() }.filter { !$0.isEmpty })
      let helpers = applications.filter { candidate in
        let bundle = candidate.bundleIdentifier.lowercased()
        return bundles.contains { bundle.hasPrefix($0 + ".") }
      }
      return exact
        + helpers.filter { helper in !exact.contains { $0.processID == helper.processID } }
    }
  }

  /// Collects the stream's audio as mono samples in memory.
  private final class AudioSampleSink: NSObject, SCStreamOutput, SCStreamDelegate,
    @unchecked Sendable
  {
    private let lock = NSLock()
    private let maximumSamples: Int
    private var samples: [Float] = []
    private var sampleRate = 48_000.0
    private var failureMessage: String?

    init(maximumSamples: Int) {
      self.maximumSamples = maximumSamples
      super.init()
      samples.reserveCapacity(maximumSamples)
    }

    var sampleCount: Int { lock.withLock { samples.count } }
    var failure: String? { lock.withLock { failureMessage } }

    func take() -> (samples: [Float], sampleRate: Double) {
      lock.withLock {
        defer { samples = [] }
        return (samples, sampleRate)
      }
    }

    func discard() { lock.withLock { samples = [] } }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
      lock.withLock { failureMessage = error.localizedDescription }
    }

    func stream(
      _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
      of type: SCStreamOutputType
    ) {
      guard type == .audio, sampleBuffer.isValid,
        let format = sampleBuffer.formatDescription,
        let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
      else { return }
      let mono = try? sampleBuffer.withAudioBufferList { buffers, _ in
        monoSamples(from: buffers, description: description)
      }
      guard let mono, !mono.isEmpty else { return }
      lock.withLock {
        sampleRate = description.mSampleRate
        let room = maximumSamples - samples.count
        if room > 0 { samples.append(contentsOf: mono.prefix(room)) }
      }
    }
  }

  /// Averages the channels of one buffer list into mono, for the 32-bit float and 16-bit integer
  /// layouts the system delivers, interleaved or not. Anything else is skipped.
  func monoSamples(
    from buffers: UnsafeMutableAudioBufferListPointer, description: AudioStreamBasicDescription
  ) -> [Float] {
    let isFloat = description.mFormatFlags & kAudioFormatFlagIsFloat != 0
    let bits = Int(description.mBitsPerChannel)
    guard (isFloat && bits == 32) || (!isFloat && bits == 16) else { return [] }
    let bytesPerSample = bits / 8
    let interleaved = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    let channels = max(1, Int(description.mChannelsPerFrame))

    func value(_ data: UnsafeMutableRawPointer, _ index: Int) -> Float {
      isFloat
        ? data.load(fromByteOffset: index * 4, as: Float.self)
        : Float(data.load(fromByteOffset: index * 2, as: Int16.self)) / Float(Int16.max)
    }

    if interleaved {
      guard let buffer = buffers.first, let data = buffer.mData else { return [] }
      let frames = Int(buffer.mDataByteSize) / (bytesPerSample * channels)
      return (0..<frames).map { frame in
        var sum: Float = 0
        for channel in 0..<channels { sum += value(data, frame * channels + channel) }
        return sum / Float(channels)
      }
    }
    let planes = buffers.compactMap { buffer in
      buffer.mData.map { (data: $0, frames: Int(buffer.mDataByteSize) / bytesPerSample) }
    }
    guard let frames = planes.map(\.frames).min(), frames > 0 else { return [] }
    return (0..<frames).map { frame in
      var sum: Float = 0
      for plane in planes { sum += value(plane.data, frame) }
      return sum / Float(planes.count)
    }
  }
#else
  public func defaultSystemAudioCapturer() -> any SystemAudioCapturing { UnavailableAudioCapture() }

  struct UnavailableAudioCapture: SystemAudioCapturing {
    func hasPermission() -> Bool { false }
    func capture(target: AudioCaptureTarget, seconds: Double, includeOtto: Bool) async throws
      -> CapturedAudio
    {
      throw SystemAudioCaptureError.captureFailed("Audio capture needs macOS")
    }
  }
#endif
