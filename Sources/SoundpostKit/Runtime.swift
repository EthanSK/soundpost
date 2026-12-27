import CoreAudio
import Foundation

/// The menu bar app owns the only runtime. Every integration, including one
/// that requested a playback effect, is free to exit without taking it over.
public final class SoundpostRuntime {
  private let callbackQueue: DispatchQueue
  private let lease: PlaybackHost
  private let engine = ReplyPlaybackEngine()
  private let service: PlaybackService
  private var listener: AudioObjectPropertyListenerBlock?
  private var address = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultOutputDevice,
    mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
  private let system = AudioObjectID(kAudioObjectSystemObject)
  public var meters: PlaybackMeters { service.meters }
  public var onChange: ((ReplyPlaybackChoice, PlaybackService.Report) -> Void)?
  public private(set) var choice: ReplyPlaybackChoice
  public private(set) var report = PlaybackService.Report()
  private var stopping = false

  public convenience init(directory: URL = PlaybackHost.directory, waitingAmount: Int? = nil) throws {
    try self.init(holding: PlaybackHost(directory: directory), waitingAmount: waitingAmount)
  }

  public init(holding lease: PlaybackHost, waitingAmount: Int? = nil,
              callbackQueue: DispatchQueue = .main) throws {
    self.callbackQueue = callbackQueue
    self.lease = lease
    choice = try lease.initialChoice(waitingAmount: waitingAmount)
    let renderer = engine
    service = PlaybackService(holding: lease, host: "Soundpost", board: renderer.board) {
      [weak renderer] in renderer?.serve($0)
    }
    engine.deliver = { [weak service] in service?.forward($0) }
    service.settingsChanged = { [weak self] value in callbackQueue.async { self?.apply(value) }
    }
    service.observe { [weak self] report in
      callbackQueue.async {
        guard let self, !self.stopping else { return }
        self.report = report
        self.onChange?(self.choice, report)
      }
    }
    guard service.start() else { throw PlaybackHost.Fault.storage }
    let update: AudioObjectPropertyListenerBlock = { [weak renderer] _, _ in
      renderer?.routeChanged()
    }
    if AudioObjectAddPropertyListenerBlock(system, &address, callbackQueue, update) == noErr {
      listener = update
    }
    apply(choice)
  }

  private func apply(_ value: ReplyPlaybackChoice) {
    guard !stopping else { return }
    choice = value
    service.configure(value)
    service.allow(value.apps)
    engine.ducking([
      "spotifyDucking": value.enabled, "spotifyDuckingDb": value.amount, "revision": 1,
    ])
    onChange?(value, report)
  }
  public func update(replies: Bool? = nil, amount: Int? = nil, clients: Bool? = nil) throws {
    guard !stopping else { throw PlaybackHost.Fault.busy }
    try service.save(replies: replies, amount: amount, clients: clients)
  }
  public func setTiming(_ id: String, timing: PlaybackDip?) {
    service.setTiming(id, timing)
  }
  public func updateSources(_ rules: [SourceRule]) throws { try service.saveSources(rules) }
  public func refreshHints() { engine.refreshHints() }
  public func choose(_ id: String, _ permission: PlaybackPermission, _ allow: Bool) {
    service.choose(id, permission, allow)
  }
  public func forget(_ id: String) { service.forget(id) }
  public func stop(_ done: @escaping () -> Void) {
    guard !stopping else { return }
    stopping = true
    if let listener { AudioObjectRemovePropertyListenerBlock(system, &address, callbackQueue, listener) }
    service.stop()
    engine.yieldPlayback { [self] in
      callbackQueue.async { withExtendedLifetime(self) { done() } }
    }
  }
}
