import Foundation

/// Explicit local monitoring is independent of app permissions. A sound starts
/// once, then needs half a second of quiet before another action can fire.
public struct SourceRule: Equatable, Identifiable, Codable, Sendable {
  public let id: String
  public var enabled = true
  public var lowerSpotify = false
  public var threshold = -36
  public var dip = PlaybackDip()
  public static let maximum = 16
  public static let thresholds = -60 ... -6

  public init?(bundleID: String) {
    guard let source = AudioSource(player: bundleID),
      !source.bundle.lowercased().hasPrefix("com.ethansk.soundpost"),
      !source.bundle.lowercased().hasPrefix("com.ethansk.heychat")
    else { return nil }
    id = source.bundle
  }
  public var canLower: Bool { id != AudioSource.music.bundle }
  static func valid(_ rules: [Self]) -> Bool {
    rules.count <= maximum && Set(rules.map { $0.id.lowercased() }).count == rules.count
      && rules.allSatisfy {
        Self(bundleID: $0.id)?.id == $0.id && thresholds.contains($0.threshold)
          && $0.dip.isValid && (!$0.lowerSpotify || $0.canLower)
      }
  }
}

public struct SourceRoute: Equatable, Identifiable, Sendable {
  public let id: String
  public let name: String
  public let requestedBy: [String]
  public let role: String
  public let delayMs: Int?
  public let boostDb: Int
  public let issue: Bool
  public let lowered: Bool
}

// Only a recent numeric level is retained. The UI reads it at its own cadence
// so audio samples never invalidate the settings window or build an event log.
public final class PlaybackMeters: @unchecked Sendable {
  private let lock = NSLock()
  private var samples = [String: (Double, Double)]()
  public init() {}
  public func level(_ id: String, now: Double = ProcessInfo.processInfo.systemUptime) -> Double? {
    guard lock.try() else { return nil }
    defer { lock.unlock() }
    guard let (level, at) = samples[id], (0..<0.5).contains(now - at) else { return nil }
    return level
  }
  func record(_ id: String, peak: Double, at time: Double) {
    guard peak.isFinite, (0...1).contains(peak) else { return }
    lock.lock()
    defer { lock.unlock() }
    if let (old, at) = samples[id], time - at < 0.1, old >= peak { return }
    if samples.count >= 80 && samples[id] == nil {
      samples = samples.filter { time - $0.value.1 < 0.5 }
      guard samples.count < 80 else { return }
    }
    samples[id] = (peak, time)
  }
  func clear() {
    lock.lock()
    samples.removeAll()
    lock.unlock()
  }
}

struct SoundOnset {
  private var lastSound = -Double.infinity
  mutating func began(peak: Double, threshold: Int, now: Double) -> Bool {
    guard peak.isFinite, peak > 0, 20 * log10(peak) >= Double(threshold) else { return false }
    defer { lastSound = now }
    return now - lastSound >= 0.5
  }
}
