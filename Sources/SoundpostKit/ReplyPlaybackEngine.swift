import AVFoundation
import AppKit
import ApplicationServices
import CoreAudio

public class ReplyPlaybackEngine {
  public init() {}
  public var deliver: (([String: Any]) -> Void)?
  let queue = DispatchQueue(label: "dev.soundpost.meters", qos: .userInitiated)
  var taps = [AudioSource: SourceTap]()
  var delays = [AudioSource: Int]()
  var duck = SpotifyDucking()
  private var duckRecovery = DuckRouteRecovery()
  var handoffs = SpotifyHandoffs()
  private var duckState = "", duckReportAt = 0.0
  var voiceAccess = true
  func sampleChoices(_ key: AudioSource, _ tap: SourceTap) {
    let valid = tap.metering && (key != .replies || recheckingSince == nil)
    tap.bands.acceptSamples(valid && enabled.contains(key))
    tap.reply?.accept(valid && (duck.enabled || enabled.contains(.replies)) && !spotifyCheck)
  }
  var watchesReplies: Bool { enabled.contains(.replies) || duck.enabled }
  var boost = CodexBoost()
  private var lastBoostState = "", boostReportAt = 0.0
  private var ambiguousOutput = false
  var releasingUntil: Double?
  var outputKeys: Set<AudioSource> {
    var keys = Set(delays.keys)
    if boost.db > 0 { keys.insert(.replies) }
    if duck.zeroDelay || demand.dips { keys.insert(.music) }
    return keys
  }
  public let board = PlaybackBoard()
  private(set) var demand = PlaybackDemand()
  private var apps = AppPlayback()
  private var appFailures = Set<AudioSource>()
  private var playing = Set<AudioSource>()
  private var keepsSpotify: Bool { apps.keeps && !spotifyCheck }
  func demanded(_ key: AudioSource) -> Bool {
    (key == .music && demand.dips) || demand.levels.contains(key)
  }
  private func onlyForApps(_ key: AudioSource) -> Bool {
    key != .replies && !enabled.contains(key) && !(key == .music && duck.zeroDelay)
  }
  public func serve(_ next: PlaybackDemand) {
    queue.async { [self] in
      guard next != demand else { return }
      let before = demand
      demand = next
      if before.mix != next.mix { applyMix(next.mix) }
      if next.dips != before.dips {
        apps.want(next.dips, at: ProcessInfo.processInfo.systemUptime)
        appFailures.remove(.music)
        if !next.dips { taps[.music]?.output?.buffer.gain.endDips() }
      }
      for key in before.levels.symmetricDifference(next.levels) {
        appFailures.remove(key)
        taps[key]?.levels.acceptSamples(next.levels.contains(key))
      }
      for key in Array(taps.keys)
      where onlyForApps(key) && !demanded(key) && taps[key]?.output == nil { remove(key) }
      if outputKeys.isEmpty { starts.watch([]) }
      nextScan = 0
      scheduleSampling()
    }
  }
  private func finishRelease(_ now: Double) {
    guard apps.released(taps[.music]?.output?.buffer.gain, at: now), !duck.zeroDelay,
      delays[.music] == nil
    else { return }
    remove(.music)
    nextScan = 0
  }
  private func reportDemand() {
    for key in demand.levels where key != .music || !demand.dips {
      board.set(
        key,
        taps[key] != nil
          ? .ready
          : appFailures.contains(key) || failures.contains(key)
            ? .unavailable("access") : playing.contains(key) ? .connecting : .idle)
    }
    guard demand.dips else { return }
    let fault = apps.fault ?? (delays[.music] == nil ? nil : bypass[.music])
    if taps[.music]?.output != nil {
      board.set(.music, .ready)
    } else if let fault {
      board.set(.music, .unavailable(fault))
    } else if failures.contains(.music) || appFailures.contains(.music) {
      board.set(.music, .unavailable("access"))
    } else if !playing.contains(.music) {
      board.set(.music, .idle)
    } else {
      board.set(.music, apps.heard ? .connecting : .listening)
    }
  }
  func volume(_ config: [String: Any]) {
    queue.async { [self] in
      let next = CodexBoost(enabled.contains(.replies) ? config : [:])
      guard next != boost else { return }
      if (next.db == 0 || boost.db == 0) && delays[.replies] == nil {
        bypass[.replies] = nil
        failures.remove(.replies)
      }
      boost = next
      lastBoostState = ""
      nextScan = 0
      let now = ProcessInfo.processInfo.systemUptime
      let call = enabled.contains(.replies) && now < callUntil && recheckingSince == nil
      let db = boost.gain(for: .replies, call: call)
      releasingUntil = nil
      if let buffer = taps[.replies]?.output?.buffer {
        buffer.gain.set(db)
        if db == 0 && buffer.milliseconds == 0 { releasingUntil = now + 0.055 }
      }
      if releasingUntil == nil && !watchesReplies && !boost.always { remove(.replies) }
      if outputKeys.isEmpty { starts.watch([]) }
      scheduleSampling()
    }
  }
  private var hints: CueHints?
  private var cueAt: UInt64 = 0
  private func markCue(_ name: String) {
    let now = DispatchTime.now().uptimeNanoseconds
    queue.async { [weak self] in
      guard let self, self.watchesReplies, now > self.cueAt + 500_000_000 else { return }
      self.cueAt = now
      self.deliver?(["localCue":name])
      self.taps[.replies]?.reply?.cue(at: now)
    }
  }
  func refreshHints() { queue.async { [weak self] in self?.installHints() } }
  private func installHints() {
    let names = UserDefaults.standard.stringArray(forKey: "CueNotifications") ?? []
    hints = watchesReplies && !names.isEmpty ? CueHints(names: names) { [weak self] in self?.markCue($0) } : nil
  }
  func updateWatching(_ wasWatching: Bool) {
    let watching = watchesReplies
    guard watching != wasWatching else { return }
    installHints()
    cueAt = 0
    session = Voice.Session()
    nextVoice = 0
  }
  public func ducking(_ config: [String: Any]) {
    queue.async { [self] in
      let wasWatching = watchesReplies
      let wasEnabled = duck.enabled
      duck.watch(config, now: DispatchTime.now().uptimeNanoseconds)
      duckState = ""
      if duck.enabled != wasEnabled {
        duckRecovery = DuckRouteRecovery()
        if duck.enabled && delays[.music] == nil { handoffs = SpotifyHandoffs() }
        updateWatching(wasWatching)
        if !watchesReplies { invalidate() }
        if delays[.music] == nil { bypass[.music] = nil }
        if let tap = taps[.replies] {
          tap.reply?.accept(
            (duck.enabled || enabled.contains(.replies)) && tap.metering && recheckingSince == nil
              && !spotifyCheck)
        }
        if !enabled.contains(.replies) { failures.remove(.replies) }
        if !enabled.contains(.music) { failures.remove(.music) }
        nextScan = 0
      }
      if !duck.enabled { taps[.music]?.output?.buffer.gain.duck(by: 0, until: 0) }
      scheduleSampling()
    }
  }
  private func updateDucking(_ now: Double, call: Bool) {
    guard duck.enabled || duck.zeroDelay else { return }
    let stamp = DispatchTime.now().uptimeNanoseconds
    let reply = taps[.replies]
    let spotify = taps[.music]?.output?.buffer
    let live =
      call && voiceAccess && !spotifyCheck && reply?.metering == true && !ambiguousOutput
      && !handoffs.blocked
    let end = duck.deadline(reply?.reply, call: live, now: stamp)
    let level = spotify?.gain.reduction ?? 0
    spotify?.gain.duck(by: duck.db, until: end)
    let eligible =
      call && voiceAccess && !ambiguousOutput && !handoffs.blocked && (reply == nil || duck.routeOK)
    let retaining =
      !call && voiceAccess && !ambiguousOutput && !handoffs.blocked
      && session.keepConnection(at: now)
    let relay = duck.relay(
      call: eligible, rechecking: retaining, probe: spotifyCheck,
      delayed: delays[.music] != nil, reply: live, restoring: spotify?.gain.atUnity == false)
    if relay != duck.zeroDelay {
      duck.zeroDelay = relay
      if delays[.music] == nil {
        if !relay && !keepsSpotify && (spotify != nil || !enabled.contains(.music)) {
          remove(.music)
        }
        nextScan = 0
      }
    }
    if relay && eligible && live && taps[.music]?.heard == true && spotify == nil
      && bypass[.music] == nil
    {
      promote(.music, "reply relay")
    }
    guard duck.enabled else { return }
    let state: String
    let reason: String
    if !voiceAccess {
      state = "unavailable"
      reason = "accessibility"
    } else if spotifyCheck {
      state = "unavailable"
      reason = "checking"
    } else if handoffs.blocked {
      state = "unavailable"
      reason = "unstable"
    } else if !call && level == 0 {
      state = "ready"
      reason = retaining ? "confirming" : "call"
    } else if ambiguousOutput || failures.contains(.replies) {
      state = "unavailable"
      reason = ambiguousOutput ? "owner" : "access"
    } else if let fault = bypass[.music] {
      state = "unavailable"
      reason = fault
    } else if failures.contains(.music) {
      state = "unavailable"
      reason = "access"
    } else if reply != nil && !duck.routeOK {
      state = "unavailable"
      reason = "route"
    } else if level > 0 {
      state = "ducking"
      reason = ""
    } else {
      state = "ready"
      reason = reply == nil || spotify != nil ? "reply" : "spotify"
    }
    let key = state + reason + (call ? "1" : "0") + (spotify == nil ? "0" : "1")
    guard key != duckState || now >= duckReportAt else { return }
    duckReportAt = now + (state == "ducking" ? 0.10 : 0.5)
    duckState = key
    deliver?([
      "ducking": [
        "revision": duck.revision, "state": state, "reason": reason, "reductionDb": level,
        "callConfirmed": call,
        "handoffs": handoffs.attempts, "playingThroughApp": spotify != nil,
      ]
    ])
  }
  private func reportVolume(_ now: Double, call: Bool) {
    guard boost.db > 0 else { return }
    let frames = taps[.replies]?.output?.buffer.progress.played ?? 0
    let state: String
    if !boost.always && !call {
      state = "waiting"
    } else if ambiguousOutput || bypass[.replies] != nil || failures.contains(.replies) {
      state = "unavailable"
    } else if frames > 0 {
      state = "active"
    } else {
      state = "ready"
    }
    guard lastBoostState != state || (state == "active" && now >= boostReportAt) else { return }
    boostReportAt = now + 1
    lastBoostState = state
    deliver?([
      "volume": [
        "db": boost.db, "always": boost.always, "state": state, "frames": frames,
        "reason": state == "unavailable"
          ? (bypass[.replies] ?? (ambiguousOutput ? "owner" : "access")) : "",
      ]
    ])
  }
  lazy var starts = PlaybackStarts(queue: queue) { [weak self] in self?.nextScan = 0 }
  var bypass = [AudioSource: String]()
  var enabled = Set<AudioSource>()
  var failures = Set<AudioSource>()
  private var timer: DispatchSourceTimer?
  private var waitingForVoice = false

  var spotifyCheck = false
  var hasOtherInputs: Bool { false }
  func resetInputReference() {}
  func scanSongs(at now: Double) {}
  func publishReadings(at now: Double, call: Bool, continuing: Bool) {
    broadcast(at: now, call: call)
  }
  var nextScan = 0.0, nextVoice = 0.0, callUntil = 0.0
  private var confirmation: Voice.Check?
  var continuedReads = 0
  private var session = Voice.Session()
  private var checking = false, generation = 0
  var replyOpenings = 0
  var lastRemoval: String?
  var removedAt: Double?
  var reopenMS: Int?
  var recheckingSince: Double?
  var reverified = 0
  var recheckMS: Int?
  var latestCheck: Voice.Evidence?
  var checkMS = 0, retries = 0, unreadable = 0
  var began = [AudioSource: Double](), recent = [AudioSource: Double]()
  func scheduleSampling() {
    if enabled.isEmpty && !hasOtherInputs && !boost.always && releasingUntil == nil && !duck.enabled
      && !duck.zeroDelay && demand.isEmpty && apps.releaseAt == nil
    {
      reportVolume(ProcessInfo.processInfo.systemUptime, call: false)
      timer?.cancel()
      timer = nil
      starts.watch([])
      return
    }
    if timer == nil {
      let source = DispatchSource.makeTimerSource(queue: queue)
      waitingForVoice = false
      source.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
      source.setEventHandler { [weak self] in self?.sample() }
      timer = source
      source.resume()
    }
    if waitingForVoice { idleCadence(false) }
  }
  private func idleCadence(_ waiting: Bool) {
    guard waitingForVoice != waiting, let timer else { return }
    waitingForVoice = waiting
    timer.schedule(
      deadline: waiting ? .now() + 0.25 : .now(),
      repeating: .milliseconds(waiting ? 250 : 20), leeway: .milliseconds(2))
  }
  private func refreshVoice(_ boundary: Bool) {
    queue.async { [weak self] in
      guard let self, self.watchesReplies else { return }
      self.nextVoice = 0
      self.checkVoice(ProcessInfo.processInfo.systemUptime)
    }
  }
  func hint(_ active: Bool) {
    queue.async { [self] in
      guard watchesReplies else { return }
      let now = ProcessInfo.processInfo.systemUptime
      if !active {
        if let tap = taps[.replies], tap.output == nil, now < callUntil {
          generation += 1
          recheckingSince = now
          sampleChoices(.replies, tap)
        } else {
          invalidate()
        }
      }
      nextVoice = 0
      checkVoice(now)
    }
  }
  public func yieldPlayback(_ released: @escaping () -> Void) {
    queue.async { [self] in
      let wasWatching = watchesReplies
      enabled.removeAll()
      duck = SpotifyDucking()
      demand = PlaybackDemand()
      boost = CodexBoost()
      delays.removeAll()
      apps.yield()
      updateWatching(wasWatching)
      invalidate()
      starts.watch([])
      timer?.cancel()
      timer = nil
      let gain = taps[.music]?.output?.buffer.gain
      gain?.duck(by: 0, until: 0)
      gain?.endDips()
      func finish() {
        for key in Array(taps.keys) { remove(key) }
        board.reset()
        released()
      }
      if gain?.atUnity == false {
        queue.asyncAfter(deadline: .now() + PlaybackGain.recoverySeconds + 0.04) { finish() }
      } else {
        finish()
      }
    }
  }

  public func routeChanged() {
    queue.async { [self] in
      resetInputReference()
      if duck.enabled {
        duck.routeOK = false
        _ = duck.deadline(nil, call: false, now: DispatchTime.now().uptimeNanoseconds)
        invalidate()
        nextVoice = 0
        duckRecovery = DuckRouteRecovery()
        bypass[.music] = nil
        failures.remove(.music)
        failures.remove(.replies)
      }
      apps.newRoute()
      appFailures = []
      for key in outputKeys {
        remove(key, "speaker changed")
        bypass[key] = nil
        failures.remove(key)
      }
      duck.zeroDelay = false
      nextScan = 0
    }
  }
  private func recoverDuckRoute(_ owners: [AudioOwner], call: Bool, now: Double) {
    guard bypass[.music] == "route", delays[.music] == nil, !duckRecovery.attempted,
      duck.canStartRelay(call: call, probe: spotifyCheck),
      let reply = taps[.replies], reply.metering,
      confirmation?.permitsOpening(for: AudioSource.replies.app?.processIdentifier, at: now) == true
    else { return }
    let live = AudioSource.replies.owners().filter(\.running)
    let route =
      live == reply.owners ? DuckRouteRecovery.Route.current(music: owners, reply: live) : nil
    guard ProcessInfo.processInfo.systemUptime < callUntil else { return }
    if duckRecovery.ready(route, now: now) {
      bypass[.music] = nil
      if taps[.music]?.output == nil { remove(.music) }
    }
  }
  private func restoreDirect(_ key: AudioSource, _ reason: String) {
    if key == .music { apps.fail(reason) }
    if key != .music || delays[key] != nil || duck.zeroDelay { bypass[key] = reason }
    remove(key, "delay bypassed")
    nextScan = 0
  }
  private func currentCall() -> Bool {
    guard watchesReplies, recheckingSince == nil, let proof = confirmation else { return false }
    let clock = { ProcessInfo.processInfo.systemUptime }
    guard
      let fresh = proof.revalidated(
        for: AudioSource.replies.app?.processIdentifier, clock: clock, read: Voice.check)
    else {
      generation += 1
      nextVoice = 0
      confirmation = nil
      callUntil = 0
      return false
    }
    if fresh.at != proof.at {
      generation += 1
      confirmation = fresh
      latestCheck = fresh.evidence
      callUntil = fresh.validUntil(clock())
      nextVoice = 0
    }
    return callUntil > clock()
  }
  // A passive tap must prove that this exact source is audible before any
  // muted tap replaces it. Never reuse evidence across a process or route change.
  private var verified = [AudioSource: [AudioOwner]]()
  private func promote(_ key: AudioSource, _ reason: String) {
    guard let tap = taps[key], tap.output == nil, tap.heard else { return }
    if key == .music, keepsSpotify, delays[key] == nil,
       !duck.zeroDelay, let started = began[key],
       !apps.canPromote(tapAge: ProcessInfo.processInfo.systemUptime - started,
                        scanPeriod: Self.scanPeriod) { return }
    verified[key] = tap.owners
    remove(key, reason)
    nextScan = 0
  }
  private func open(_ key: AudioSource, _ owners: [AudioOwner], probe: Bool, call: Bool) throws
    -> SourceTap?
  {
    let gain = boost.gain(for: key, call: call)
    let ms = key == .replies && !call ? 0 : delays[key] ?? 0
    let ducks = key == .music && duck.canStartRelay(call: call, probe: probe)
    let switching = ms > 0 || gain > 0 || ducks || (key == .music && keepsSpotify)
    if switching && bypass[key] == nil && verified.removeValue(forKey: key) != owners {
      return try SourceTap(key, owners, spotifyCheck: probe, metering: key != .replies || call)
    }
    if key == .music && ms == 0 && !probe && bypass[key] == nil
      && apps.begin(at: ProcessInfo.processInfo.systemUptime, launch: key.app?.launchDate) {
      do { return try SourceTap(key, owners, ducking: true) } catch SourceTap.CaptureError.changed {
        throw SourceTap.CaptureError.changed
      } catch DelayOutput.Fault.route { apps.fail("route") } catch DelayOutput.Fault.format {
        apps.fail("format")
      } catch { apps.fail("start") }
    }
    if key == .music && (ms > 0 || ducks) && bypass[key] == nil {
      if !handoffs.begin(at: ProcessInfo.processInfo.systemUptime) { bypass[key] = "unstable" }
    }
    func beforeStart() throws {
      if ducks && ms == 0 {
        guard let reply = taps[.replies], reply.metering,
          reply.owners == AudioSource.replies.owners().filter(\.running),
          DelayOutput.routed(
            reply.owners,
            to: audioNumber(
              AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)),
          currentCall()
        else { throw SourceTap.CaptureError.changed }
      }
      if key == .replies && call && !currentCall() { throw SourceTap.CaptureError.changed }
    }
    if (ms > 0 || gain > 0 || ducks) && bypass[key] == nil {
      do {
        return try SourceTap(
          key, owners, delayMs: ms, boostDb: gain, metering: key != .replies || call,
          ducking: ducks, beforeStart: beforeStart)
      } catch SourceTap.CaptureError.changed {
        throw SourceTap.CaptureError.changed
      } catch DelayOutput.Fault.route { bypass[key] = "route" } catch DelayOutput.Fault.format {
        bypass[key] = "format"
      } catch { bypass[key] = "start" }
    }
    let needsSound = key == .music && keepsSpotify && !apps.heard
    guard
      key == .replies ? call : enabled.contains(key) || demand.levels.contains(key) || needsSound
    else { return nil }
    return try SourceTap(
      key, owners, spotifyCheck: probe, beforeStart: key == .replies ? beforeStart : {})
  }
  func invalidate() {
    generation += 1
    callUntil = 0
    confirmation = nil
    endMeter(enabled.contains(.replies) ? "call ended" : "disabled")
  }
  private func endMeter(_ reason: String) {
    guard boost.always, let tap = taps[.replies], tap.output?.buffer.milliseconds == 0 else {
      remove(.replies, reason)
      return
    }
    if tap.metering {
      tap.meter(false)
      tap.reply?.accept(false)
      recent[.replies] = nil
    }
    recheckingSince = nil
  }
  func remove(_ key: AudioSource, _ reason: String = "disabled") {
    if key == .replies {
      recheckingSince = nil
      releasingUntil = nil
      if taps[key] != nil {
        lastRemoval = reason
        removedAt = ProcessInfo.processInfo.systemUptime
        reopenMS = nil
      }
    }
    board.detach(key)
    taps.removeValue(forKey: key)?.close()
    recent[key] = nil
    began[key] = nil
  }
  private func checkVoice(_ now: Double) {
    if watchesReplies, now >= nextVoice, !checking {
      checking = true
      nextVoice = now + (duck.enabled && session.active ? Self.scanPeriod : 0.25)
      let id = generation
      DispatchQueue.global(qos: .utility).async { [self] in
        let proof = Voice.check()
        let access = proof.evidence != .unavailable || AXIsProcessTrusted()
        queue.async { [self] in
          checking = false
          guard id == generation else {
            nextVoice = 0
            return
          }
          let checked = ProcessInfo.processInfo.systemUptime
          let ended = session.observe(proof, access: access)
          if session.readAgain { nextVoice = 0 }
          if session.active || session.readAgain { idleCadence(false) }
          if ended { endMeter("call ended") }
          latestCheck = proof.evidence
          voiceAccess = access
          checkMS = Int((proof.at - now) * 1000)
          retries += proof.retries
          if !ended && access
            && (proof.evidence == .unreadable || session.readAgain
              || (session.active && proof.evidence == .absent))
          {
            if proof.evidence == .unreadable { unreadable += 1 }
            if let tap = taps[.replies], tap.output == nil, checked < callUntil {
              if recheckingSince == nil {
                recheckingSince = checked
                sampleChoices(.replies, tap)
              }
              nextVoice = checked + 0.04
              return
            }
          }
          let expiry = session.active ? proof.validUntil(checked) : 0
          if let last = confirmation?.pid, let current = proof.pid, last != current {
            remove(.replies, "output changed")
          }
          confirmation = expiry > 0 ? proof : nil
          let ok = expiry > 0
          if let since = recheckingSince, ok, let tap = taps[.replies] {
            if checked < callUntil && tap.owners == AudioSource.replies.owners().filter(\.running) {
              reverified += 1
              recheckMS = Int((checked - since) * 1000)
              recheckingSince = nil
              sampleChoices(.replies, tap)
            } else {
              remove(.replies, "output changed")
            }
          }
          callUntil = expiry
          if !ok {
            endMeter(proof.evidence == .unreadable ? "call unreadable" : "call unconfirmed")
          } else if taps[.replies] == nil {
            nextScan = 0
          }
        }
      }
    }
  }
  private static let scanPeriod = 0.45
  private func sample() {
    var now = ProcessInfo.processInfo.systemUptime
    if duck.enabled && recheckingSince == nil && now >= callUntil && confirmation != nil
      && latestCheck?.live == true
    {
      _ = currentCall()
      now = ProcessInfo.processInfo.systemUptime
    }
    checkVoice(now)
    let ongoing = false
    if now >= callUntil && !ongoing && taps[.replies]?.metering == true {
      endMeter("confirmation expired")
    }
    var call = watchesReplies && (now < callUntil || ongoing) && recheckingSince == nil
    if let tap = taps[.replies] {
      let delay = call ? delays[.replies] ?? 0 : 0
      let replace =
        (boost.gain(for: .replies, call: call) > 0 || delay > 0) && bypass[.replies] == nil
      if replace && releasingUntil != nil {
        releasingUntil = nil
        tap.output?.buffer.gain.set(boost.gain(for: .replies, call: call))
      }
      if !replace && now < (releasingUntil ?? 0) {
      } else if (tap.output != nil) != replace
        || (replace && tap.output?.buffer.milliseconds != delay)
      {
        if tap.output == nil {
          promote(.replies, "playback changed")
        } else {
          remove(.replies, "playback changed")
          nextScan = 0
        }
      } else if call && !tap.metering {
        guard
          confirmation?.permitsOpening(for: AudioSource.replies.app?.processIdentifier, at: now)
            == true,
          tap.owners == AudioSource.replies.owners().filter(\.running)
        else {
          invalidate()
          nextScan = 0
          nextVoice = 0
          return
        }
        tap.meter(true)
        sampleChoices(.replies, tap)
        began[.replies] = now
      }
    }
    for key in outputKeys {
      if let route = taps[key]?.output, !route.healthy(now) { restoreDirect(key, "stream") }
    }
    finishRelease(now)
    if !apps.heard && taps[.music]?.heard == true { apps.sound() }
    if (keepsSpotify && apps.heard || delays[.music] != nil) && bypass[.music] == nil {
      promote(.music, "verified playback")
    }
    if now >= nextScan {
      defer { verified.removeAll(keepingCapacity: true) }
      nextScan = now + Self.scanPeriod
      var watch = Set<AudioObjectID>()
      var sources = enabled
      if duck.enabled && !handoffs.blocked { sources.insert(.replies) }
      if duck.zeroDelay || demand.dips { sources.insert(.music) }
      if boost.always { sources.insert(.replies) }
      sources.formUnion(demand.levels)
      playing.formIntersection(sources)
      var snapshot: AudioSource.Inventory?
      for key in sources where key != .replies || call || boost.always {
        let check = spotifyCheck && key == .music
        if snapshot == nil { snapshot = AudioSource.Inventory() }
        let candidates = key.owners(in: snapshot)
        let owners = candidates.filter { check || $0.running }
        if owners.isEmpty {
          playing.remove(key)
          appFailures.remove(key)
        } else {
          playing.insert(key)
        }
        if key == .music {
          recoverDuckRoute(owners, call: call, now: now)
          if delays[.music] == nil {
            apps.settle(DuckRouteRecovery.Route.current(music: owners), at: now)
            if !check && !duck.zeroDelay && bypass[key] == nil {
              apps.checkRestart(at: now, launch: key.app?.launchDate,
                                route: DuckRouteRecovery.Route.current(music: owners))
            }
          }
          apps.playing(!owners.isEmpty, at: now)
        }
        if key == .replies { ambiguousOutput = owners.count > 1 }
        if (outputKeys.contains(key) || (key == .replies && duck.enabled)) && bypass[key] == nil {
          watch.insert(AudioObjectID(kAudioObjectSystemObject))
          watch.formUnion(candidates.map(\.id))
        }
        if let old = taps[key], owners != old.owners {
          remove(key, owners.isEmpty ? "output idle" : "output changed")
        }
        if let route = taps[key]?.output, !route.stillMatches(owners) {
          restoreDirect(key, "route")
        }
        if taps[key] == nil, !owners.isEmpty, key != .replies || owners.count == 1,
          !failures.contains(key),
          !(onlyForApps(key) && appFailures.contains(key))
        {
          do {
            if key == .replies, call, !currentCall() {
              invalidate()
              nextVoice = 0
              continue
            }
            guard let tap = try open(key, owners, probe: check, call: call) else { continue }
            if key == .replies && cueAt != 0 { tap.reply?.cue(at: cueAt) }
            sampleChoices(key, tap)
            tap.levels.acceptSamples(demand.levels.contains(key))
            taps[key] = tap
            began[key] = ProcessInfo.processInfo.systemUptime
            board.attach(key, output: tap.output?.buffer, levels: tap.levels)
            if key == .replies && call {
              replyOpenings += 1
              if let removedAt {
                reopenMS = Int(1000 * (ProcessInfo.processInfo.systemUptime - removedAt))
              }
            }
          } catch SourceTap.CaptureError.changed { continue } catch {
            if onlyForApps(key) { appFailures.insert(key) } else { failures.insert(key) }
          }
        }
      }
      if duck.enabled, let reply = taps[.replies] {
        let device = audioNumber(
          AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        duck.routeOK = DelayOutput.routed(reply.owners, to: device)
      } else {
        duck.routeOK = false
      }
      starts.watch(watch)
      scanSongs(at: now)
    }
    let started = now
    now = ProcessInfo.processInfo.systemUptime
    if call && now >= callUntil && !(ongoing && now - started < 0.08) {
      call = currentCall()
      now = ProcessInfo.processInfo.systemUptime
      if !call { endMeter("confirmation expired") }
    }
    updateDucking(now, call: call)
    reportVolume(now, call: call)
    reportDemand()
    if enabled.isEmpty && !hasOtherInputs {
      idleCadence(
        (duck.enabled || !demand.isEmpty) && !call && !duck.zeroDelay && !boost.always
          && apps.releaseAt == nil && taps.keys.allSatisfy(demanded))
      if !boost.always && !duck.enabled && demand.isEmpty && apps.releaseAt == nil {
        scheduleSampling()
      }
      return
    }
    if enabled == [.replies] {
      idleCadence(
        !call && !boost.always && !duck.zeroDelay && apps.releaseAt == nil && !session.active)
    }
    publishReadings(at: now, call: call, continuing: ongoing)
  }
}
