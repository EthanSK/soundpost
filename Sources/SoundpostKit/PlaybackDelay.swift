import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

final class PlaybackStarts {
  private let queue: DispatchQueue
  private let changed: AudioObjectPropertyListenerBlock
  private var listening = Set<AudioObjectID>()
  init(queue: DispatchQueue, wake: @escaping () -> Void) {
    self.queue = queue
    changed = { _, _ in wake() }
  }
  func watch(_ ids: Set<AudioObjectID>) {
    for id in listening.symmetricDifference(ids) {
      let selector =
        id == kAudioObjectSystemObject
        ? kAudioHardwarePropertyProcessObjectList : kAudioProcessPropertyIsRunning
      var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
      if ids.contains(id) {
        if AudioObjectAddPropertyListenerBlock(id, &address, queue, changed) == noErr {
          listening.insert(id)
        }
      } else {
        AudioObjectRemovePropertyListenerBlock(id, &address, queue, changed)
        listening.remove(id)
      }
    }
  }
  deinit { watch([]) }
}

struct PlaybackStream: Equatable {
  let device: AudioObjectID, uid: String, stream: AudioObjectID, pair: StereoPair
  static func current() throws -> Self {
    let id = audioNumber(
      AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
    let streams = audioIDs(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
    guard streams.count == 1, let stream = streams.first,
      audioNumber(stream, kAudioStreamPropertyStartingChannel) == 1
    else { throw DelayOutput.Fault.route }
    let hw = AudioHardwareDevice(id: id)
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var addr = AudioObjectPropertyAddress(
      mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: 0)
    guard AudioObjectGetPropertyData(stream, &addr, 0, nil, &size, &format) == noErr else {
      throw DelayOutput.Fault.format
    }
    let channels = Int(format.mChannelsPerFrame)
    let preferred = try channels == 2 ? [UInt32(1), 2] : hw.preferredOutputChannelsForStereo
    return try Self(device: id, uid: hw.uid, stream: stream, pair: StereoPair(channels, preferred))
  }
  func tap(_ processes: [AudioObjectID]) -> CATapDescription {
    CATapDescription(processes: processes, deviceUID: uid, stream: 0)
  }
}

struct CodexBoost: Equatable {
  let db: Int
  let always: Bool
  init(_ values: [String: Any] = [:]) {
    db = max(0, values["codexBoostDb"] as? Int ?? 0)
    always = db > 0 && values["codexBoostAlways"] as? Bool == true
  }
  func gain(for source: AudioSource, call: Bool) -> Int {
    source == .replies && (always || call) ? db : 0
  }
}

final class ReplyActivity: @unchecked Sendable {
  static let quietHoldNS: UInt64 = 1_200_000_000
  static let speechNS: UInt64 = 100_000_000
  static let undecidedNS: UInt64 = 200_000_000
  private let window: Int, windowNS: UInt64 = 5_000_000
  private let frameNS: Double
  private let enough: Int
  private var sum: Float = 0, framesLeft: Int
  private var evidence = 0, measured = 0, expected: UInt64 = 0
  private let session = Atomic<Int>(0)
  private let last = Atomic<UInt64>(0)
  private let spokeIn = Atomic<Int>(-1)
  private let cueUntil = Atomic<UInt64>(0)
  func cue(at now: UInt64) {
    if !isSpeaking(at: now) { cueUntil.store(now &+ 320_000_000, ordering: .releasing) }
  }
  private let undecided = Atomic<Bool>(false)
  func accept(_ value: Bool) {
    let current = session.load(ordering: .relaxed)
    if (current % 2 == 0) != value { session.store(current + 1, ordering: .releasing) }
  }
  init(rate: Double) {
    window = max(1, Int(rate * 0.005))
    framesLeft = window
    frameNS = 1_000_000_000 / rate
    enough = 2 * Int(Self.speechNS / windowNS)
  }
  func measure(
    _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, stride: Int, frames: Int,
    now: UInt64 = DispatchTime.now().uptimeNanoseconds
  ) {
    let listening = session.load(ordering: .acquiring)
    guard listening % 2 == 0 else { return }
    if listening != measured {
      measured = listening
      evidence = 0
      framesLeft = window
      sum = 0
    }
    if now > expected {
      evidence = max(0, evidence - Int(min((now - expected) / windowNS, UInt64(enough))))
    }
    expected = now + UInt64(Double(frames) * frameNS)
    var sound = false
    var speech = false
    // A known short cue can only extend the onset test (100 to 180 ms).
    // Sustained speech still qualifies, including speech over the cue.
    let required = now < cueUntil.load(ordering: .acquiring) ? enough * 9 / 5 : enough
    for i in 0..<frames {
      let l = left[i * stride]
      let r = right[i * stride]
      sum += l * l + r * r
      framesLeft -= 1
      if framesLeft == 0 {
        if sum.isFinite && sum > Float(window) * 0.00001 {
          sound = true
          evidence = min(required, evidence + 2)
          if evidence == required { speech = true }
        } else if evidence > 0 {
          evidence -= 1
        }
        sum = 0
        framesLeft = window
      }
    }
    if speech {
      undecided.store(false, ordering: .releasing)
      last.store(now, ordering: .releasing)
      spokeIn.store(listening, ordering: .releasing)
    } else if evidence == 0 {
      undecided.store(false, ordering: .releasing)
    } else if sound && spokeIn.load(ordering: .relaxed) == listening
      && now <= last.load(ordering: .relaxed) + Self.quietHoldNS
    {
      undecided.store(true, ordering: .releasing)
    }
  }
  // The music recovery hold is too long for command filtering. Report recent
  // qualifying sound independently so a pause is available to the listener.
  func isSpeaking(at now: UInt64) -> Bool {
    let t = last.load(ordering: .acquiring)
    return t > 0 && now >= t && now - t < 120_000_000
      && spokeIn.load(ordering: .acquiring) == session.load(ordering: .acquiring)
  }
  func deadline(since start: UInt64) -> UInt64 {
    guard spokeIn.load(ordering: .acquiring) == session.load(ordering: .acquiring) else { return 0 }
    let t = last.load(ordering: .acquiring)
    guard t >= start else { return 0 }
    return t + Self.quietHoldNS + (undecided.load(ordering: .acquiring) ? Self.undecidedNS : 0)
  }
}

struct DuckRouteRecovery {
  struct Route: Equatable {
    let stream: PlaybackStream
    let rate: Double
    let music: [AudioOwner]
    let reply: AudioOwner?

    static func current(music: [AudioOwner], reply: [AudioOwner]) -> Self? {
      guard reply.count == 1 else { return nil }
      return verified(music, reply)
    }
    static func current(music: [AudioOwner]) -> Self? { verified(music, []) }
    private static func verified(_ music: [AudioOwner], _ reply: [AudioOwner]) -> Self? {
      guard !music.isEmpty, let stream = try? PlaybackStream.current(),
        let rate = try? AudioHardwareDevice(id: stream.device).nominalSampleRate,
        (16000...192000).contains(rate),
        DelayOutput.routed(music + reply, to: stream.device)
      else { return nil }
      return Self(stream: stream, rate: rate, music: music, reply: reply.first)
    }
  }
  private var candidate: Route?
  private var since = 0.0
  private(set) var attempted = false
  mutating func ready(_ route: Route?, now: Double) -> Bool {
    guard !attempted else { return false }
    guard let route else {
      candidate = nil
      return false
    }
    guard candidate == route, now >= since, now - since <= 1 else {
      candidate = route
      since = now
      return false
    }
    guard now - since >= 0.25 else { return false }
    attempted = true
    return true
  }
}

struct SpotifyHandoffs {
  static let window: Double = 30
  private var recent = [Double]()
  private(set) var blocked = false
  private(set) var attempts = 0
  mutating func begin(at time: Double) -> Bool {
    guard !blocked else { return false }
    recent.removeAll { time - $0 >= Self.window }
    guard recent.count < 3 else {
      blocked = true
      return false
    }
    recent.append(time)
    attempts += 1
    return true
  }
}

struct SpotifyDucking {
  var db = 0, revision = 0
  var enabled: Bool { db > 0 }
  private var since: UInt64 = 0
  var zeroDelay = false
  var routeOK = false
  mutating func watch(_ config: [String: Any], now: UInt64) {
    revision = config["revision"] as? Int ?? 0
    let amount = config["spotifyDuckingDb"] as? Int ?? 0
    let requested = config["spotifyDucking"] as? Bool == true && amount > 0
    if !enabled || !requested { since = now }
    db = requested ? amount : 0
  }
  mutating func deadline(_ activity: ReplyActivity?, call: Bool, now: UInt64) -> UInt64 {
    guard enabled && call && routeOK, let activity else {
      since = now
      return 0
    }
    let end = activity.deadline(since: since)
    return end > now ? end + 40_000_000 : 0
  }
  func canStartRelay(call: Bool, probe: Bool) -> Bool {
    enabled && zeroDelay && routeOK && call && !probe
  }
  func relay(call: Bool, rechecking: Bool, probe: Bool, delayed: Bool, reply: Bool, restoring: Bool)
    -> Bool
  {
    guard !probe && !delayed else { return false }
    return (enabled && ((call && reply && routeOK) || (zeroDelay && (call || rechecking))))
      || (zeroDelay && restoring)
  }
}

struct AppPlayback {
  private(set) var wanted = false
  private(set) var fault: String?
  private(set) var heard = false
  private(set) var releaseAt: Double?
  private var handoffs = SpotifyHandoffs()
  private var recovery = DuckRouteRecovery()
  private var stopped: Double?
  private var blockedSession: (launch: Date, time: Double)?
  private var restartCheck = DuckRouteRecovery()
  var keeps: Bool { wanted && fault == nil }
  mutating func want(_ value: Bool, at now: Double) {
    guard value != wanted else { return }
    wanted = value
    handoffs = SpotifyHandoffs()
    blockedSession = nil
    stopped = nil
    newRoute()
    releaseAt = value ? nil : now + PlaybackGain.recoverySeconds + 0.04
  }
  mutating func newRoute() {
    // Changing speakers must not give an unstable player another attempt.
    fault = handoffs.blocked ? "unstable" : nil
    recovery = DuckRouteRecovery()
    restartCheck = DuckRouteRecovery()
  }
  mutating func fail(_ reason: String) { if wanted { fault = reason } }
  mutating func sound() { heard = true }
  // A quick pause, skip or output switch can replace the Spotify process
  // that supplies audio several times. Keep measuring the new tap without
  // moving playback until it survives two scans. The first start stays fast.
  func canPromote(tapAge: Double, scanPeriod: Double) -> Bool {
    !handoffs.blocked && (handoffs.attempts == 0 || tapAge >= 2 * scanPeriod)
  }
  mutating func begin(at now: Double, launch: @autoclosure () -> Date? = nil) -> Bool {
    guard keeps && heard else { return false }
    if handoffs.begin(at: now) { return true }
    fault = "unstable"
    if let date = launch() { blockedSession = (date, now) }
    return false
  }
  // Do not leave gong dips disabled across Spotify launches. Only a new
  // app instance, a full quiet period for handoffs and a verified stable
  // route can rearm the feature. Never retry or replay a missed gong.
  mutating func checkRestart(
    at now: Double, launch: @autoclosure () -> Date?,
    route: @autoclosure () -> DuckRouteRecovery.Route?
  ) {
    guard wanted, fault == "unstable", let blockedSession,
      now - blockedSession.time >= SpotifyHandoffs.window else { return }
    guard let date = launch(), date > blockedSession.launch else {
      restartCheck = DuckRouteRecovery()
      return
    }
    guard restartCheck.ready(route(), now: now) else { return }
    self.blockedSession = nil
    handoffs = SpotifyHandoffs()
    heard = false
    newRoute()
  }
  mutating func playing(_ running: Bool, at now: Double) {
    if !running {
      stopped = stopped ?? now
      return
    }
    if let since = stopped, now - since >= 2, !handoffs.blocked { handoffs = SpotifyHandoffs() }
    stopped = nil
  }
  mutating func settle(_ route: @autoclosure () -> DuckRouteRecovery.Route?, at now: Double) {
    guard wanted, fault == "route", !recovery.attempted else { return }
    if recovery.ready(route(), now: now) { fault = nil }
  }
  mutating func released(_ gain: PlaybackGain?, at now: Double) -> Bool {
    guard let until = releaseAt else { return false }
    guard gain == nil || gain!.atUnity || now >= until else { return false }
    releaseAt = nil
    return gain != nil
  }
  mutating func yield() {
    wanted = false
    releaseAt = nil
  }
}

final class PlaybackGain: @unchecked Sendable {
  static let recoverySeconds = 0.32
  private let target = Atomic<Float>(1)
  private let releaseAt = Atomic<UInt64>(0)
  private let current = Atomic<Float>(1)
  private let rampFrames: Int, recoveryFrames: Int
  private var scale: Float = 1, goal: Float = 1, step: Float = 0
  private var remaining = 0
  static let appLimit = 4
  private let dips: [DipLayer]
  private let dipped = Atomic<Float>(1)
  init(rate: Double) {
    rampFrames = max(1, Int(0.045 * rate))
    recoveryFrames = max(1, Int(Self.recoverySeconds * rate))
    dips = (0..<Self.appLimit).map { _ in DipLayer(rate: rate) }
  }
  var reduction: Int { Self.decibels(current.load(ordering: .acquiring)) }
  var appReduction: Int { Self.decibels(dipped.load(ordering: .acquiring)) }
  func applied(on layer: Int) -> Int { dips[layer].applied }
  var appDips: Int { dips.reduce(0) { $0 + $1.applied } }
  private static func decibels(_ level: Float) -> Int { Int(max(0, -20 * log10(level)).rounded()) }
  var atUnity: Bool {
    current.load(ordering: .acquiring) == 1 && dipped.load(ordering: .acquiring) == 1
  }
  func dip(_ dip: PlaybackDip, layer: Int, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
    dips[layer].start(dip, now: now)
  }
  func endDip(layer: Int, releaseMs: Int) { dips[layer].end(releaseMs: releaseMs) }
  func endDips() { for layer in dips { layer.end(releaseMs: Int(Self.recoverySeconds * 1000)) } }
  func duck(by db: Int, until time: UInt64) {
    releaseAt.store(time, ordering: .releasing)
    set(-max(0, db))
  }
  func set(_ db: Int) {
    target.store(Float(pow(10.0, Double(db) / 20)), ordering: .releasing)
  }
  func render(
    _ output: UnsafeMutablePointer<Float>, frames: Int,
    now: UInt64 = DispatchTime.now().uptimeNanoseconds
  ) {
    let requested = target.load(ordering: .acquiring)
    let next: Float = requested < 1 && now >= releaseAt.load(ordering: .acquiring) ? 1 : requested
    if next != goal {
      goal = next
      remaining = scale < 1 && next == 1 ? recoveryFrames : rampFrames
      step = (goal - scale) / Float(remaining)
    }
    var dipping = false
    for layer in dips { if layer.begin(now) { dipping = true } }
    guard remaining > 0 || goal != 1 || dipping else { return }
    var depth: Float = 1
    for i in 0..<frames {
      if remaining > 0 {
        remaining -= 1
        scale = remaining == 0 ? goal : scale + step
      }
      if dipping {
        depth = 1
        for layer in dips { depth = min(depth, layer.advance()) }
      }
      let level = min(scale, dipping ? depth : scale)
      let l = output[i * 2]
      let r = output[i * 2 + 1]
      guard l.isFinite && r.isFinite else {
        output[i * 2] = 0
        output[i * 2 + 1] = 0
        continue
      }
      let peak = max(abs(l), abs(r))
      let boosted = peak * level
      var gain = level
      if level > 1 && boosted > 0.85 {
        let excess = boosted - 0.85
        let limited = 1 - 0.15 / (1 + excess / 0.15)
        gain = min(1, max(peak, limited)) / peak
      }
      output[i * 2] = l * gain
      output[i * 2 + 1] = r * gain
    }
    current.store(scale, ordering: .releasing)
    dipped.store(depth, ordering: .releasing)
  }
}

final class PlaybackDelay: @unchecked Sendable {
  let milliseconds: Int
  let rate: Double
  let gain: PlaybackGain
  private let reply: ReplyActivity?
  private let delay: Int
  private let capacity: Int
  private let samples: UnsafeMutablePointer<SIMD2<Float>>
  private let produced = Atomic<Int>(0)
  private let consumed = Atomic<Int>(0)
  private let rendered = Atomic<Int>(0)
  private let broken = Atomic<Bool>(false)
  private var primed = false

  init(milliseconds: Int, rate: Double, reply: ReplyActivity? = nil) {
    self.reply = reply
    self.milliseconds = milliseconds
    self.rate = rate
    gain = PlaybackGain(rate: rate)
    delay = Int((Double(milliseconds) * rate / 1000).rounded())
    capacity = delay + Int(rate)
    samples = .allocate(capacity: capacity)
    samples.initialize(repeating: .zero, count: capacity)
  }
  deinit {
    samples.deinitialize(count: capacity)
    samples.deallocate()
  }

  func capture(_ input: UnsafePointer<AudioBufferList>, pair: StereoPair = .stereo) {
    guard !failed else { return }
    guard let (l, r, stride, n) = pair.view(input) else { return fail() }
    let end = produced.load(ordering: .relaxed)
    guard n <= capacity - (end - consumed.load(ordering: .acquiring)) else { return fail() }
    var cursor = end % capacity
    for i in 0..<n {
      samples[cursor] = SIMD2(l[stride * i], r[stride * i])
      cursor += 1
      if cursor == capacity { cursor = 0 }
    }
    produced.store(end + n, ordering: .releasing)
  }

  func render(
    _ output: UnsafeMutablePointer<Float>, frames: Int,
    now: UInt64 = DispatchTime.now().uptimeNanoseconds
  ) {
    rendered.wrappingAdd(frames, ordering: .relaxed)
    output.update(repeating: 0, count: 2 * frames)
    guard !failed else { return }
    let start = consumed.load(ordering: .relaxed)
    let available = produced.load(ordering: .acquiring) - start
    let reserve = milliseconds == 0 ? frames : delay
    let n = primed ? frames : min(frames, max(0, available - reserve))
    guard n > 0 else { return }
    guard available >= n else { return fail() }
    primed = true
    var cursor = start % capacity
    for i in (frames - n)..<frames {
      let pair = samples[cursor]
      output[2 * i] = pair.x
      output[2 * i + 1] = pair.y
      cursor += 1
      if cursor == capacity { cursor = 0 }
    }
    let played = output + (frames - n) * 2
    gain.render(played, frames: n, now: now)
    reply?.measure(played, played + 1, stride: 2, frames: n, now: now)
    consumed.store(start + n, ordering: .releasing)
  }
  func fail() { broken.store(true, ordering: .releasing) }
  var failed: Bool { broken.load(ordering: .acquiring) }
  var progress: (input: Int, output: Int, played: Int) {
    (
      produced.load(ordering: .acquiring), rendered.load(ordering: .acquiring),
      consumed.load(ordering: .acquiring)
    )
  }
}

final class DelayOutput {
  let buffer: PlaybackDelay
  let device: AudioObjectID
  private let stream: PlaybackStream
  private var unit: AudioUnit?
  private var lastInput = 0, lastOutput = 0
  private var inputAt = 0.0, outputAt = 0.0
  enum Fault: Error {
    case route, format
    case unit(OSStatus)
  }

  init(
    owners: [AudioOwner], milliseconds: Int, rate: Double, stream: PlaybackStream, boostDb: Int,
    ducking: Bool = false, reply: ReplyActivity? = nil
  ) throws {
    guard
      PlaybackSettings.spotifyRange.contains(milliseconds)
        || (milliseconds == 0 && (boostDb > 0 || ducking)), (16000...192000).contains(rate)
    else { throw Fault.format }
    let id = audioNumber(
      AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
    guard Self.matches(owners, id, rate), stream.device == id else { throw Fault.route }
    self.stream = stream
    device = id
    buffer = PlaybackDelay(milliseconds: milliseconds, rate: rate, reply: reply)
    buffer.gain.set(boostDb)
    var desc = AudioComponentDescription(
      componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
      componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    guard let component = AudioComponentFindNext(nil, &desc) else { throw Fault.format }
    var created: AudioUnit?
    try check(AudioComponentInstanceNew(component, &created))
    guard let created else { throw Fault.format }
    unit = created
    do {
      var current = id
      try check(
        AudioUnitSetProperty(
          created, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &current, 4))
      var format = AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
        mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
      try check(
        AudioUnitSetProperty(
          created, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format,
          UInt32(MemoryLayout.size(ofValue: format))))
      var hw = AudioStreamBasicDescription()
      var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
      try check(
        AudioUnitGetProperty(
          created, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &hw, &size))
      guard hw.mSampleRate == rate, hw.mChannelsPerFrame >= 2,
        Int(hw.mChannelsPerFrame) == stream.pair.count
      else { throw Fault.format }
      if hw.mChannelsPerFrame > 2 {
        let map = Self.channelMap(stream.pair)
        try map.withUnsafeBytes { bytes in
          try check(
            AudioUnitSetProperty(
              created, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0,
              bytes.baseAddress!, UInt32(bytes.count)))
        }
      }
      var callback = AURenderCallbackStruct(
        inputProc: { ref, _, _, _, count, data in
          let b = Unmanaged<PlaybackDelay>.fromOpaque(ref).takeUnretainedValue()
          guard let data, data.pointee.mNumberBuffers == 1,
            data.pointee.mBuffers.mNumberChannels == 2,
            data.pointee.mBuffers.mDataByteSize >= count * 8,
            let output = data.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self)
          else {
            b.fail()
            return kAudio_ParamError
          }
          b.render(output, frames: Int(count))
          return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(buffer).toOpaque())
      try check(
        AudioUnitSetProperty(
          created, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback,
          UInt32(MemoryLayout.size(ofValue: callback))))
      try check(AudioUnitInitialize(created))
      try check(AudioOutputUnitStart(created))
    } catch {
      close()
      throw error
    }
  }
  func started() {
    inputAt = ProcessInfo.processInfo.systemUptime
    outputAt = inputAt
  }

  func stillMatches(_ owners: [AudioOwner]) -> Bool {
    Self.matches(owners, device, buffer.rate) && (try? PlaybackStream.current()) == stream
  }
  static func matches(_ owners: [AudioOwner], _ id: AudioObjectID, _ rate: Double) -> Bool {
    guard id != 0, !owners.isEmpty,
      audioNumber(
        AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) == id,
      (try? AudioHardwareDevice(id: id).nominalSampleRate) == rate
    else { return false }
    return routed(owners, to: id)
  }
  static func routed(_ owners: [AudioOwner], to id: AudioObjectID) -> Bool {
    guard id != 0, !owners.isEmpty else { return false }
    for owner in owners {
      var addr = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyDevices, mScope: kAudioObjectPropertyScopeOutput,
        mElement: 0)
      var actual: AudioObjectID = 0
      var size: UInt32 = 0
      guard AudioObjectGetPropertyDataSize(owner.id, &addr, 0, nil, &size) == noErr, size == 4,
        AudioObjectGetPropertyData(owner.id, &addr, 0, nil, &size, &actual) == noErr, size == 4,
        actual == id
      else { return false }
    }
    return true
  }
  static func channelMap(_ count: Int, _ preferred: [UInt32]) throws -> [Int32] {
    try channelMap(StereoPair(count, preferred))
  }
  private static func channelMap(_ pair: StereoPair) -> [Int32] {
    var map = [Int32](repeating: -1, count: pair.count)
    map[pair.left] = 0
    map[pair.right] = 1
    return map
  }
  func healthy(_ now: Double) -> Bool {
    let p = buffer.progress
    if p.input != lastInput {
      lastInput = p.input
      inputAt = now
    }
    if p.output != lastOutput {
      lastOutput = p.output
      outputAt = now
    }
    return !buffer.failed && now - inputAt < 0.35 && now - outputAt < 0.35
  }
  private func check(_ status: OSStatus) throws { if status != noErr { throw Fault.unit(status) } }
  func close() {
    buffer.fail()
    if let unit {
      AudioOutputUnitStop(unit)
      AudioUnitUninitialize(unit)
      AudioComponentInstanceDispose(unit)
      self.unit = nil
    }
  }
  deinit { close() }
}

enum PlaybackSettings {
  static let spotifyRange = 1...2400
  static func delays(_ config: [String: Any], enabled: Set<AudioSource>, probe: Bool)
    -> [AudioSource: Int]
  {
    guard !probe else { return [:] }
    var result = [AudioSource: Int]()
    for (key, source) in [("spotifyDelay", AudioSource.music), ("codexDelay", AudioSource.replies)]
    {
      if enabled.contains(source), config[key] as? Bool == true,
        let ms = config[key + "Ms"] as? Int,
        (source == .music ? spotifyRange : 20...1000).contains(ms)
      {
        result[source] = ms
      }
    }
    return result
  }
}
