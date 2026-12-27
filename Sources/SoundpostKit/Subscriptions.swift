import Foundation

// Integration hooks are declarative. Losing the last connection removes its demands.
// Never accept executable commands, device IDs, file names or arbitrary process IDs.
struct Mix: Equatable {
  var sources = Set<AudioSource>()
  var delays = [AudioSource: Int]()
  var boost = 0
  var always = false
  var probe = false

  init() {}
  init(_ fields: [String: Any]) throws {
    let invalid = PlaybackRequest.Fault(id: nil, reason: "mix")
    guard let names = fields["players"] as? [String], names.count <= 20 else { throw invalid }
    for name in names {
      guard let key = AudioSource(player: name),
        !name.lowercased().hasPrefix("com.ethansk.heychat"),
        !name.lowercased().hasPrefix("com.ethansk.soundpost")
      else { throw invalid }
      sources.insert(key)
    }
    if fields["replies"] as? Bool == true { sources.insert(.replies) }
    probe = fields["probe"] as? Bool == true
    delays = PlaybackSettings.delays(fields, enabled: sources, probe: probe)
    for (key, source) in [("spotifyDelay", AudioSource.music), ("codexDelay", .replies)] {
      if fields[key] as? Bool == true && delays[source] == nil { throw invalid }
    }
    if let value = fields["codexBoostDb"] {
      guard let db = value as? Int, (0...12).contains(db), db == 0 || sources.contains(.replies)
      else { throw invalid }
      boost = db
      always = db > 0 && fields["codexBoostAlways"] as? Bool == true
    }
  }
}

extension ReplyPlaybackEngine {
  // One tap per source, regardless of the number or order of subscribers.
  func applyMix(_ next: Mix) {
    let watching = watchesReplies
    let previous = enabled
    let probeChanged = spotifyCheck != next.probe
    enabled = next.sources
    failures.formIntersection(enabled)
    updateWatching(watching)
    spotifyCheck = next.probe
    for key in [AudioSource.music, .replies] where next.delays[key] != delays[key] {
      if key == .music && next.delays[key] != nil && delays[key] == nil && !duck.enabled
        && handoffs.blocked
      {
        handoffs = SpotifyHandoffs()
      }
      // Preserve direct playback after a failed route. Resizing an active Spotify
      // delay isn't a request to retry it. Found and fixed by GPT-6.3 Astra.
      if key != .music || delays[key] == nil || next.delays[key] == nil { bypass[key] = nil }
      failures.remove(key)
      remove(key, "delay changed")
    }
    delays = next.delays
    if !watchesReplies { invalidate() }
    for key in Array(taps.keys)
    where !enabled.contains(key) && !demanded(key)
      && !(key == .music && duck.zeroDelay) && !(key == .replies && watchesReplies)
    {
      remove(key)
    }
    for (key, tap) in taps where previous.contains(key) != enabled.contains(key)
      || (probeChanged && key == .replies) {
      sampleChoices(key, tap)
    }
    volume(["codexBoostDb": next.boost, "codexBoostAlways": next.always])
    scheduleSampling()
  }
  func broadcast(at now: Double, call: Bool) {
    var readings = [String: [Double]]()
    var health = [String: Any]()
    for source in enabled where source != .replies || call {
      if let bands = taps[source]?.bands.take(), bands.count >= 4, bands.allSatisfy({ $0.isFinite })
      {
        readings[source.bundle] = Array(bands.prefix(4))
      }
      let prefix = source == .music ? "spotify" : "codex"
      if let delay = delays[source], let buffer = taps[source]?.output?.buffer, !buffer.failed {
        health[prefix + "DelayActiveMs"] = delay
        health[prefix + "DelayFrames"] = buffer.progress.played
      }
      if let reason = bypass[source] { health[prefix + "DelayBypass"] = reason }
    }
    let reply = taps[.replies]
    let valid =
      call && reply?.heard == true && voiceAccess && recheckingSince == nil
      && reply?.metering == true
    let speaking =
      valid && reply?.reply?.isSpeaking(at: DispatchTime.now().uptimeNanoseconds) == true
    health["relayed"] = taps.compactMap { key, tap in
      enabled.contains(key) && tap.output != nil ? key.bundle : nil
    }
    health["repliesTap"] = valid
    health["musicTaps"] = taps.keys.filter { enabled.contains($0) && $0 != .replies }.map(\.bundle)
    if !voiceAccess && enabled.contains(.replies) {
      health["replyIssue"] = "Allow Accessibility in Soundpost"
    }
    if !failures.isDisjoint(with: enabled) {
      health["issue"] = "Check system audio access for Soundpost"
    }
    deliver?([
      "event": "mix", "at": now, "call": call, "speaking": speaking, "bands": readings,
      "health": health,
    ])
  }
}
