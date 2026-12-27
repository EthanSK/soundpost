import Foundation

/// Soundpost owns the tuning. Apps keep their own mic permission and feature switches.
/// These are built-in Swift plug-ins. No downloaded code, shared samples or audio IPC.
public protocol MicrophoneFilterPlugin {
  associatedtype Input
  associatedtype Output
  func process(_ input: Input, settings: MicrophoneFilterSettings) -> Output
}

public struct MicrophoneFilterSettings: Equatable, Sendable {
  public var reflections: Bool
  public var background: Bool
  public init(reflections: Bool = true, background: Bool = true) {
    self.reflections = reflections
    self.background = background
  }

  // Read the Soundpost domain directly. A client's own defaults must never override it.
  static let domain = "com.ethansk.Soundpost"
  static let reflectionsKey = "extraSpeakerReflections"
  static let backgroundKey = "steadyRoomNoise"
  static let changed = Notification.Name("com.ethansk.Soundpost.microphoneFiltersChanged")
  static func load(from domain: String) -> Self {
    let values = UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
    return Self(
      reflections: values[reflectionsKey] as? Bool ?? true,
      background: values[backgroundKey] as? Bool ?? true)
  }
  public static var current: Self { cache.value }
  private static let cache = Cache()
  private final class Cache: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = MicrophoneFilterSettings()
    var value: MicrophoneFilterSettings { lock.withLock { snapshot } }
    init() {
      DistributedNotificationCenter.default().addObserver(
        self, selector: #selector(refresh), name: changed, object: nil,
        suspensionBehavior: .coalesce)
      refresh()
    }
    @objc private func refresh() {
      // Notifications carry no trusted values. Re-read both switches as one snapshot.
      let updated = MicrophoneFilterSettings.load(from: domain)
      lock.withLock { snapshot = updated }
    }
  }
  @_spi(SoundpostHost) public func save() {
    let defaults = UserDefaults.standard
    guard Bundle.main.bundleIdentifier == Self.domain else { return }
    defaults.set(reflections, forKey: Self.reflectionsKey)
    defaults.set(background, forKey: Self.backgroundKey)
    defaults.synchronize()
    DistributedNotificationCenter.default().postNotificationName(
      Self.changed, object: nil, userInfo: nil, deliverImmediately: true)
  }
}

public enum MicrophoneFilters {
  public static func run<P: MicrophoneFilterPlugin>(
    _ plugin: P, _ input: P.Input, settings: MicrophoneFilterSettings = .current
  ) -> P.Output {
    plugin.process(input, settings: settings)
  }
}

/// The speech plug-in estimates a new path for each 80 ms window. Trust
/// a local delay only when it describes at least 90% of the captured energy.
public struct NearbySpeechFilter: MicrophoneFilterPlugin {
  public init() {}
  public struct Input {
    let mic: [Float], left: [Float], right: [Float]?
    let expected: Int, radius: Int
    public init(_ mic: [Float], left: [Float], right: [Float]?, expected: Int, radius: Int) {
      self.mic = mic
      self.left = left
      self.right = right
      self.expected = expected
      self.radius = radius
    }
  }
  public struct Result {
    public let rest: [Float], power: Float, index: Int
  }
  public func process(_ input: Input, settings: MicrophoneFilterSettings) -> Result? {
    let mic = input.mic
    let last = input.left.count - mic.count
    guard !mic.isEmpty, last >= 0, (0...last).contains(input.expected),
      (1...65536).contains(input.radius)
    else { return nil }
    let power = PlaybackProjection.energy(mic, mic.indices)
    func fit(_ range: ClosedRange<Int>, paths: Int) -> Result? {
      guard
        let match = PlaybackProjection.fit(
          mic, input.left, second: input.right, train: mic.count, search: range,
          back: input.radius, ahead: input.radius, paths: paths, minimum: 0.095, floor: 0.060
        )
      else { return nil }
      let remaining = PlaybackProjection.energy(match.rest, match.rest.indices)
      return Result(rest: match.rest, power: remaining, index: match.index)
    }
    let nearby = max(0, input.expected - input.radius)...min(last, input.expected + input.radius)
    var best = fit(nearby, paths: 6)
    if nearby.count < last + 1, (best?.power ?? power) > power * 0.10 {
      // Competing weak fits can describe two different talkers. Choosing
      // the smallest residual across both suppressed quiet interruptions.
      best = fit(0...last, paths: 6)
    }
    // Additional reflections must corroborate an already strong match. A weak
    // match could be a quiet talker. Do not fit it away with more degrees of freedom.
    if settings.reflections, let match = best, match.power > power * 0.10,
      match.power < power * 0.26, let deeper = fit(match.index...match.index, paths: 10),
      deeper.power < power * 0.10
    {
      return deeper
    }
    return best
  }
}

/// Only compare the specific speaker that could have issued the command.
/// The first syllable anchors the path. No relaxation of the independent
/// voice veto or whole-phrase threshold when checking reflected paths.
public struct CommandSourceFilter: MicrophoneFilterPlugin {
  public init() {}
  public struct Input {
    let mic: [Float], reference: [Float], alignedAt: Int
    /// Both windows use 8 kHz mono audio.
    public init(_ mic: [Float], reference: [Float], alignedAt: Int) {
      self.mic = mic
      self.reference = reference
      self.alignedAt = alignedAt
    }
  }
  public func process(_ request: Input, settings: MicrophoneFilterSettings) -> Bool {
    guard (0...request.reference.count).contains(request.alignedAt) else { return false }
    let input = request.mic
    let playback = request.reference
    let alignedAt = request.alignedAt
    let n = 640
    guard input.count >= n + n / 2, playback.count >= n else { return false }
    let step = max(n / 2, (input.count - n) / 12)
    let windows = stride(from: 0, through: input.count - n, by: step).map { index in
      (offset: index, power: PlaybackProjection.energy(input, index..<(index + n)))
    }.sorted { $0.power > $1.power }
    guard let peak = windows.first, peak.power > Float(n) * 0.000001 else { return false }
    var path: Int?
    var matched = 0
    var energy: Float = 0
    var residual: Float = 0
    for part in windows where part.power >= peak.power * 0.04 {
      let expected = (path ?? alignedAt) + part.offset
      let low = max(0, expected - (path == nil ? 24000 : 160))
      let high = min(playback.count - n, expected + (path == nil ? n : 160))
      guard low <= high else { return false }
      let sample = Array(input[part.offset..<(part.offset + n)])
      let fit = PlaybackProjection.fit(
        sample, playback, second: nil, train: n,
        search: low...high, back: 320, ahead: 320,
        paths: 5, minimum: 0.12, floor: 0.065)
      let remaining = fit.map { PlaybackProjection.energy($0.rest, $0.rest.indices) } ?? part.power
      if remaining > max(peak.power * 0.018, part.power * 0.26) { return false }
      if let fit, remaining < part.power * 0.48 {
        if path == nil { path = fit.index - part.offset }
        matched += 1
      }
      energy += part.power
      residual += remaining
    }
    return matched >= 2 && residual <= energy * 0.125
  }
}

/// Continuous lighting reserves the newest samples for a genuinely new voice.
/// A confirmed path can also look for reflections farther from the direct sound.
public struct LightLevelFilter: MicrophoneFilterPlugin {
  public init() {}
  public enum Path {
    case direct(known: Bool, onset: Bool)
    case reflected
  }
  public struct Input {
    let mic: [Float], left: [Float], right: [Float]?
    let train: Int, search: ClosedRange<Int>, path: Path
    public init(
      _ mic: [Float], left: [Float], right: [Float]?, train: Int,
      search: ClosedRange<Int>, path: Path
    ) {
      self.mic = mic
      self.left = left
      self.right = right
      self.train = train
      self.search = search
      self.path = path
    }
  }
  public func process(_ input: Input, settings: MicrophoneFilterSettings)
    -> (rest: [Float], index: Int)?
  {
    guard input.train < input.mic.count else { return nil }
    let back: Int
    let ahead: Int
    let paths: Int
    let minimum: Float
    let floor: Float
    switch input.path {
    case .direct(let known, let onset):
      back = 144
      ahead = 28
      paths = onset ? 7 : 18
      minimum = known ? 0.18 : (input.right == nil ? 0.27 : 0.24)
      floor = 0.028
    case .reflected:
      guard settings.reflections else { return nil }
      back = 500
      ahead = 500
      paths = 18
      minimum = 0.15
      floor = 0.04
    }
    return PlaybackProjection.fit(
      input.mic, input.left, second: input.right,
      train: input.train, search: input.search, back: back, ahead: ahead, paths: paths,
      minimum: minimum, floor: floor)
  }
}
