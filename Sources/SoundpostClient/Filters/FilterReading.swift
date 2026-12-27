import Foundation

/// What one app's microphone filter measured over about 200 ms. Levels only.
/// There are no samples, words or app-specific gates in this value.
public struct FilterReading: Codable, Equatable, Sendable {
  public enum State: String, Codable, Sendable {
    /// No playback signal is available. The microphone level passes unchanged.
    case unavailable
    /// The playback signal is opening. The microphone level passes unchanged.
    case waiting
    /// The microphone is too quiet to compare.
    case idle
    /// Compared with playback. No match.
    case clear
    /// Playback matched, with other sound still present.
    case mixed
    /// Playback explained the sound in every compared window.
    case playback

    /// Only these states carry the three levels.
    public var isMeasured: Bool { self != .unavailable && self != .waiting }
  }

  /// `ProcessInfo.processInfo.systemUptime`, in seconds, at the end of the window.
  public var at: Double
  /// The source selected in Soundpost.
  public var requested: SpeakerSource.Mode
  /// The source being compared. It differs from `requested` during a fallback.
  public var source: SpeakerSource.Mode
  public var state: State
  /// Mean microphone power in dBFS, where 0 is digital full scale.
  public var input: Double?
  /// dBFS left after matching playback was removed. This is the measured
  /// remainder. An app may hold its own light or gate lower than this.
  public var afterPlayback: Double?
  /// dBFS left after steady room noise was also removed.
  public var output: Double?
  /// Milliseconds from the playback signal to the microphone. Nil without a match.
  public var delayMs: Int?
  /// Level of the louder playback channel, independent of any microphone match.
  public var reference: Double?
  /// The selected interface isn't the current Mac output.
  public var otherOutput: Bool?

  public init(
    at: Double, requested: SpeakerSource.Mode, source: SpeakerSource.Mode, state: State,
    input: Double? = nil, afterPlayback: Double? = nil, output: Double? = nil, delayMs: Int? = nil,
    reference: Double? = nil, otherOutput: Bool? = nil
  ) {
    self.at = at
    self.requested = requested
    self.source = source
    self.state = state
    self.input = input
    self.afterPlayback = afterPlayback
    self.output = output
    self.delayMs = delayMs
    self.reference = reference
    self.otherOutput = otherOutput
  }

  /// Measured dB removed by the playback comparison. Never negative.
  public var playbackReduction: Double? {
    guard let input, let afterPlayback else { return nil }
    return max(0, input - afterPlayback)
  }
  /// Measured dB removed as steady room noise. Never negative.
  public var noiseReduction: Double? {
    guard let afterPlayback, let output else { return nil }
    return max(0, afterPlayback - output)
  }
  /// Do not show an older reading as live.
  public func isFresh(at now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
    (-0.05...1).contains(now - at)
  }

  /// Soundpost listens here while it is running.
  public static var socket: URL { LocalSocket.url("filter-readings.sock") }
  /// Seconds per reading. At most five each second.
  public static let interval = 0.2
  static let lineLimit = 1024

  /// The receiving side checks every value again.
  var isValid: Bool {
    let levels = [input, afterPlayback, output]
    guard at.isFinite, (0...4000).contains(delayMs ?? 0) else { return false }
    if otherOutput == true && (requested != .device || source != .mac) { return false }
    if let reference, !(-300.0...30.0).contains(reference) { return false }
    guard state.isMeasured else {
      return levels.allSatisfy { $0 == nil } && delayMs == nil && reference == nil
    }
    return levels.allSatisfy { level in
      guard let level else { return false }
      return (-300.0...30.0).contains(level)
    }
  }
}

/// Combine ticks by mean power. Averaging decibels would overstate a short drop.
struct FilterWindow {
  private var start: Double?
  private var latest: FilterReading?
  private var count = 0
  private var input = 0.0
  private var remaining = 0.0
  private var output = 0.0
  private var reference = 0.0
  private var referenceCount = 0
  private var delays = [Int]()
  private var playback = 0
  private var mixed = 0
  private var clear = 0

  mutating func add(_ reading: FilterReading) -> FilterReading? {
    guard reading.at.isFinite else { return nil }
    if let latest,
      reading.at < latest.at || reading.at - latest.at > 1 || reading.source != latest.source
        || reading.requested != latest.requested || reading.otherOutput != latest.otherOutput
    {
      // Never average two sources. Keep the start so a switch cannot send faster.
      let previous = reading.at < latest.at ? nil : start
      self = Self()
      start = previous
    }
    let begin = start ?? reading.at
    start = begin
    latest = reading
    if reading.isValid, reading.state.isMeasured, let before = reading.input,
      let left = reading.afterPlayback, let after = reading.output
    {
      count += 1
      input += pow(10, before / 10)
      remaining += pow(10, left / 10)
      output += pow(10, after / 10)
      if let value = reading.reference {
        reference += pow(10, value / 10)
        referenceCount += 1
      }
      if let delay = reading.delayMs { delays.append(delay) }
      switch reading.state {
      case .playback: playback += 1
      case .mixed: mixed += 1
      case .clear: clear += 1
      case .idle, .waiting, .unavailable: break
      }
    }
    guard reading.at - begin >= FilterReading.interval else { return nil }
    let result = average(reading)
    self = Self()
    start = reading.at
    latest = reading
    return result
  }

  private func average(_ reading: FilterReading) -> FilterReading? {
    guard count > 0 else { return reading.isValid ? reading : nil }
    func level(_ sum: Double) -> Double {
      (100 * log10(max(1e-30, sum / Double(count)))).rounded() / 10
    }
    let state: FilterReading.State
    if playback + mixed == 0 {
      state = clear > 0 ? .clear : .idle
    } else {
      state = mixed + clear == 0 ? .playback : .mixed
    }
    return FilterReading(
      at: reading.at, requested: reading.requested, source: reading.source, state: state,
      input: level(input), afterPlayback: level(remaining), output: level(output),
      delayMs: delays.isEmpty ? nil : delays.sorted()[delays.count / 2],
      reference: referenceCount == count ? level(reference) : nil,
      otherOutput: reading.otherOutput)
  }
}
