import Foundation

/// What a short audio clip sounds like, measured without keeping the clip.
/// Levels are dBFS: 0 is the loudest a digital signal can be, and quieter is more negative.
public struct AudioLoudnessReport: Codable, Sendable, Equatable {
  public var durationSeconds: Double
  /// True when no part of the clip rose above the silence threshold.
  public var isSilent: Bool
  /// Average level of the whole clip. `floorDBFS` for digital silence.
  public var averageLevelDBFS: Double
  /// Loudest single sample.
  public var peakLevelDBFS: Double
  /// Average level of only the parts that had sound; nil for a silent clip.
  public var soundLevelDBFS: Double?
  public var soundSeconds: Double
  public var silentSeconds: Double
  public var longestSilenceSeconds: Double
  public var firstSoundAtSeconds: Double?
  public var lastSoundAtSeconds: Double?
  /// Average level of each second of the clip, in order.
  public var levelPerSecondDBFS: [Double]
  public var silenceThresholdDBFS: Double
}

public enum AudioClipAnalyzer {
  /// Reported for digital silence, where the true level is minus infinity.
  public static let floorDBFS = -120.0
  public static let defaultSilenceThresholdDBFS = -60.0
  /// Sound is judged in windows this long, so a click does not count as "sound for a second".
  static let windowSeconds = 0.05

  public static func analyze(
    samples: [Float], sampleRate: Double,
    silenceThresholdDBFS: Double = defaultSilenceThresholdDBFS
  ) -> AudioLoudnessReport {
    let rate = max(1, sampleRate)
    let duration = Double(samples.count) / rate
    let window = max(1, Int((rate * windowSeconds).rounded()))
    var windowLevels: [Double] = []
    var totalSquares = 0.0
    var soundSquares = 0.0
    var soundSamples = 0
    var peak: Float = 0
    var index = 0
    while index < samples.count {
      let end = min(samples.count, index + window)
      var squares = 0.0
      for sample in samples[index..<end] {
        let value = sample.isFinite ? sample : 0
        squares += Double(value) * Double(value)
        peak = max(peak, abs(value))
      }
      totalSquares += squares
      let level = decibels(rms: (squares / Double(end - index)).squareRoot())
      windowLevels.append(level)
      if level > silenceThresholdDBFS {
        soundSquares += squares
        soundSamples += end - index
      }
      index = end
    }
    let windowDuration = Double(window) / rate
    let soundWindows = windowLevels.indices.filter { windowLevels[$0] > silenceThresholdDBFS }
    var longestSilence = 0
    var run = 0
    for level in windowLevels {
      run = level > silenceThresholdDBFS ? 0 : run + 1
      longestSilence = max(longestSilence, run)
    }
    let perSecond = stride(from: 0, to: samples.count, by: Int(rate.rounded())).map { start in
      let end = min(samples.count, start + Int(rate.rounded()))
      let squares = samples[start..<end].reduce(0.0) {
        $0 + Double($1.isFinite ? $1 : 0) * Double($1.isFinite ? $1 : 0)
      }
      return rounded(decibels(rms: (squares / Double(max(1, end - start))).squareRoot()))
    }
    let soundSeconds = min(duration, Double(soundSamples) / rate)
    return AudioLoudnessReport(
      durationSeconds: rounded(duration, places: 2),
      isSilent: soundWindows.isEmpty,
      averageLevelDBFS: rounded(
        decibels(rms: samples.isEmpty ? 0 : (totalSquares / Double(samples.count)).squareRoot())),
      peakLevelDBFS: rounded(decibels(rms: Double(peak))),
      soundLevelDBFS: soundSamples == 0
        ? nil : rounded(decibels(rms: (soundSquares / Double(soundSamples)).squareRoot())),
      soundSeconds: rounded(soundSeconds, places: 2),
      silentSeconds: rounded(max(0, duration - soundSeconds), places: 2),
      longestSilenceSeconds: rounded(
        min(duration, Double(longestSilence) * windowDuration), places: 2),
      firstSoundAtSeconds: soundWindows.first.map {
        rounded(Double($0) * windowDuration, places: 2)
      },
      lastSoundAtSeconds: soundWindows.last.map {
        rounded(min(duration, Double($0 + 1) * windowDuration), places: 2)
      },
      levelPerSecondDBFS: perSecond,
      silenceThresholdDBFS: silenceThresholdDBFS
    )
  }

  static func decibels(rms: Double) -> Double {
    guard rms > 0, rms.isFinite else { return floorDBFS }
    return max(floorDBFS, 20 * log10(rms))
  }

  private static func rounded(_ value: Double, places: Int = 1) -> Double {
    let scale = pow(10.0, Double(places))
    return (value * scale).rounded() / scale
  }
}

/// Writes mono samples as a 16-bit PCM WAV, the format the on-device speech engines read.
public enum PCMWaveWriter {
  public static func data(samples: [Float], sampleRate: Double) -> Data {
    let rate = UInt32(max(1, sampleRate.rounded()))
    let byteCount = UInt32(samples.count * 2)
    var data = Data(capacity: 44 + samples.count * 2)
    func append<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: Array("RIFF".utf8))
    append(UInt32(36) + byteCount)
    data.append(contentsOf: Array("WAVEfmt ".utf8))
    append(UInt32(16))
    append(UInt16(1))  // PCM
    append(UInt16(1))  // mono
    append(rate)
    append(rate * 2)  // bytes per second
    append(UInt16(2))  // bytes per frame
    append(UInt16(16))  // bits per sample
    data.append(contentsOf: Array("data".utf8))
    append(byteCount)
    for sample in samples {
      let clamped = max(-1, min(1, sample.isFinite ? sample : 0))
      append(Int16((clamped * Float(Int16.max)).rounded()))
    }
    return data
  }
}
