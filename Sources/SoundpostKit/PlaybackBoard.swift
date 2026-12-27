import Foundation

public struct PlaybackDemand: Equatable {
  public var dips = false
  var mix = Mix()
  var levels = Set<AudioSource>()
  public init() {}
  var isEmpty: Bool { !dips && levels.isEmpty && mix.sources.isEmpty }
}

public final class PlaybackBoard: @unchecked Sendable {
  enum State: Equatable {
    case idle
    case connecting
    case listening
    case ready
    case unavailable(String)
  }
  enum Outcome: Equatable {
    case started, full
    case waiting(State)
  }

  private final class Output {
    let buffer: PlaybackDelay
    var apps = [(id: String, until: UInt64, baseline: Int, seen: Bool)?](repeating: nil, count: PlaybackGain.appLimit)
    init(_ buffer: PlaybackDelay) { self.buffer = buffer }
  }
  private let lock = NSLock()
  private var outputs = [AudioSource: Output]()
  private var meters = [AudioSource: Bands]()
  private var states = [AudioSource: State]()
  private var earlier = 0
  private var observer: (() -> Void)?

  public init() {}

  private func locked<Value>(_ body: () -> Value) -> Value {
    lock.lock()
    defer { lock.unlock() }
    return body()
  }

  func observe(_ change: (() -> Void)?) { locked { observer = change } }

  func attach(_ source: AudioSource, output: PlaybackDelay?, levels: Bands) {
    locked {
      drop(source)
      outputs[source] = output.map(Output.init)
      meters[source] = levels
    }
    if output != nil { set(source, .ready) }
  }
  func detach(_ source: AudioSource) {
    locked {
      drop(source)
      meters[source] = nil
    }
  }
  private func drop(_ source: AudioSource) {
    earlier += outputs.removeValue(forKey: source)?.buffer.gain.appDips ?? 0
  }
  func set(_ source: AudioSource, _ state: State) {
    let notify: (() -> Void)? = locked {
      guard states[source] != state else { return nil }
      states[source] = state
      return observer
    }
    notify?()
  }
  func reset() {
    locked {
      for source in Array(outputs.keys) { drop(source) }
      meters = [:]
      states = [:]
    }
  }

  func state(_ source: AudioSource) -> State {
    locked {
      if let output = outputs[source] { return output.buffer.failed ? .connecting : .ready }
      let state = states[source] ?? .idle
      return state == .ready ? .connecting : state
    }
  }

  func dip(
    _ source: AudioSource, _ dip: PlaybackDip, app: String,
    now: UInt64 = DispatchTime.now().uptimeNanoseconds
  ) -> Outcome {
    let started: Outcome? = locked {
      guard let output = outputs[source], !output.buffer.failed else { return nil }
      guard
        let layer = output.apps.firstIndex(where: { $0?.id == app })
          ?? output.apps.firstIndex(where: { $0 == nil || $0!.until <= now })
      else { return .full }
      output.apps[layer] = (app, now + dip.length + 100_000_000, output.buffer.gain.applied(on: layer), false)
      output.buffer.gain.dip(dip, layer: layer, now: now)
      return .started
    }
    return started ?? .waiting(state(source))
  }
  func endDip(_ source: AudioSource, app: String, releaseMs: Int) {
    locked {
      guard let output = outputs[source],
        let layer = output.apps.firstIndex(where: { $0?.id == app })
      else { return }
      let previous = output.apps[layer]?.until ?? 0
      output.apps[layer]?.until = min(previous, DispatchTime.now().uptimeNanoseconds + UInt64(releaseMs) * 1_000_000)
      output.buffer.gain.endDip(layer: layer, releaseMs: releaseMs)
    }
  }
  // An accepted request might expire before rendering. Only report “lowered”
  // once the existing audio callback counter advanced for this specific layer.
  // The service is the sole reader. No work is added to the audio callback.
  func dipActivity(now: UInt64 = DispatchTime.now().uptimeNanoseconds)
    -> (began: Set<String>, active: Set<String>)
  {
    locked {
      var began = Set<String>(), active = Set<String>()
      guard let output = outputs[.music] else { return (began, active) }
      let lowered = output.buffer.gain.appReduction > 0
      for index in output.apps.indices {
        guard let app = output.apps[index],
          output.buffer.gain.applied(on: index) > app.baseline else { continue }
        if !app.seen {
          began.insert(app.id)
          output.apps[index]?.seen = true
        }
        if lowered && now < app.until { active.insert(app.id) }
      }
      return (began, active)
    }
  }

  func reduction(_ source: AudioSource) -> Int {
    locked { outputs[source]?.buffer.gain.appReduction ?? 0 }
  }
  var dips: Int { locked { outputs.values.reduce(earlier) { $0 + $1.buffer.gain.appDips } } }

  func levels(_ source: AudioSource) -> [Double]? { locked { meters[source] }?.take() }
}
