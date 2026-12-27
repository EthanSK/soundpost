import Foundation

/// Estimate stationary room noise for a *level*, never for speech recognition.
/// Learn from the quiet, steady part of the microphone, not from the speaker's
/// volume. The last few milliseconds protect the start of a word. No hold timer.
public struct RoomNoise {
  private var observations = [(time: Double, db: Double)]()
  private var last: Double?
  private var floorDB: Double?
  public init() {}

  public mutating func level(
    _ level: Double, power: [Float], time: Double, voice: Bool,
    settings: MicrophoneFilterSettings = .current
  ) -> Double {
    guard settings.background, time.isFinite, level.isFinite, power.count >= 80 else {
      self = Self()
      return level
    }
    if let last, !(0...0.12).contains(time - last) { self = Self() }
    // 4 kHz envelope of the original full-band samples. Only store scalar
    // observations. A voiced segment or a loud room must not raise the floor.
    let recent = power.suffix(80)
    let ms = Double(recent.reduce(0, +)) / 80
    guard ms.isFinite, ms > 0 else { return level }
    let raw = 10 * log10(ms)
    let tail = 10 * log10(max(1e-12, Double(recent.suffix(24).reduce(0, +)) / 24))
    let fresh = last != time
    last = time
    if fresh {
      observations.removeAll { time - $0.time > 2.5 }
      if !voice, raw < -37, abs(tail - raw) < 1.8 {
        observations.append((time, raw))
        if observations.count > 128 { observations.removeFirst() }
      }
      if observations.count >= 16 {
        let values = observations.map(\.db).sorted()
        let low = values[values.count / 5]
        let middle = values[values.count / 2]
        // Ignore changing signals. Work in power, with a soft transition
        // above the measured floor instead of an on/off threshold.
        if middle - low < 1.4 { floorDB = min(-38, low + 0.3) }
      } else if observations.isEmpty {
        floorDB = nil
      }
    }
    guard !voice, let floorDB, max(tail, raw) < floorDB + 6 else { return level }
    let excess = max(raw, tail, level) - floorDB
    let ratio = pow(10, -excess / 10)
    return level + 10 * log10(max(0.025, 1 - min(1.25 * ratio, 0.975)))
  }
}
