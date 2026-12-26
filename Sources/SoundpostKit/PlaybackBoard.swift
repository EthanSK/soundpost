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
    var apps = [(id: String, until: UInt64)?](repeating: nil, count: PlaybackGain.appLimit)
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
      output.apps[layer] = (app, now + dip.length + 100_000_000)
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
      output.buffer.gain.endDip(layer: layer, releaseMs: releaseMs)
    }
  }
  func reduction(_ source: AudioSource) -> Int {
    locked { outputs[source]?.buffer.gain.appReduction ?? 0 }
  }
  var dips: Int { locked { outputs.values.reduce(earlier) { $0 + $1.buffer.gain.appDips } } }

  func levels(_ source: AudioSource) -> [Double]? { locked { meters[source] }?.take() }
}
