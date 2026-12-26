import SoundpostClient
import XCTest

@testable import SoundpostKit

final class BridgeTests: XCTestCase {
  func testCueDoesNotDuckAndSpeechStillWorks() {
    for rate in [44100, 48000] {
      let start: UInt64 = 5_000_000_000
      let samples = [Float](repeating: 0.06, count: rate)
      samples.withUnsafeBufferPointer { buf in
        let p = buf.baseAddress!
        for ms in [30, 70, 95, 110, 145, 165, 190, 220] {
          let a = ReplyActivity(rate: Double(rate))
          a.cue(at: start)
          a.measure(p, p, stride: 1, frames: rate * ms / 1000, now: start)
          XCTAssertEqual(a.isSpeaking(at: start), ms >= 180)
          if ms < 180 { XCTAssertEqual(a.deadline(since: start), 0) }
          a.measure(p, p, stride: 1, frames: rate / 8, now: start + 1_000_000_000)
          XCTAssertTrue(a.isSpeaking(at: start + 1_000_000_000))
          a.cue(at: start + 1_040_000_000)
          a.measure(p, p, stride: 1, frames: rate / 20, now: start + 1_120_000_000)
          XCTAssertTrue(a.isSpeaking(at: start + 1_140_000_000))
        }
      }
    }
  }
  func testShortTonesDoNotKeepMusicDown() {
    for rate in [44100, 48000] {
      let activity = ReplyActivity(rate: Double(rate))
      let now: UInt64 = 5_000_000_000
      let samples = [Float](repeating: 0.05, count: rate)
      samples.withUnsafeBufferPointer { buffer in
        let p = buffer.baseAddress!
        activity.measure(p, p, stride: 1, frames: rate / 25, now: now)
        XCTAssertFalse(activity.isSpeaking(at: now))
        activity.measure(p, p, stride: 1, frames: rate / 25, now: now + 500_000_000)
        XCTAssertFalse(activity.isSpeaking(at: now + 500_000_000))
        activity.measure(p, p, stride: 1, frames: rate / 6, now: now + 1_000_000_000)
        XCTAssertTrue(activity.isSpeaking(at: now + 1_000_000_000))
        XCTAssertFalse(activity.isSpeaking(at: now + 1_300_000_000))
        XCTAssertGreaterThan(activity.deadline(since: now), now + 1_300_000_000)
        activity.accept(false)
        XCTAssertEqual(activity.deadline(since: now), 0)
      }
    }
  }

  func testStrongerDipWinsAndRestores() {
    let gain = PlaybackGain(rate: 48000)
    gain.duck(by: 9, until: 2_000_000_000)
    gain.dip(PlaybackDip(db: 5), layer: 0, now: 1_000_000_000)
    var samples = [Float](repeating: 0.5, count: 9600)
    gain.render(&samples, frames: 4800, now: 1_000_000_000)
    XCTAssertEqual(samples.last!, 0.5 * pow(10, -9.0 / 20), accuracy: 0.001)
    samples = [Float](repeating: 0.5, count: 384000)
    gain.render(&samples, frames: 192000, now: 6_000_000_000)
    XCTAssertEqual(samples.last!, 0.5, accuracy: 0.001)
  }

  func testInvalidAndRestrictedSources() throws {
    XCTAssertNil(AudioSource(player: "com.openai.codex"))
    XCTAssertThrowsError(try Mix(["players": ["com.openai.codex"]]))
    XCTAssertThrowsError(try Mix(["players": ["com.ethansk.Soundpost"]]))
    XCTAssertThrowsError(try Mix(["players": [], "codexBoostDb": 42]))
    XCTAssertThrowsError(try PlaybackRequest(Data(#"{"v":1,"op":"dip","db":18}"#.utf8)))
    XCTAssertThrowsError(try PlaybackRequest(Data(#"{"v":1,"op":"dip","db":true}"#.utf8)))
    XCTAssertThrowsError(try PlaybackRequest(Data(#"{"v":2,"op":"dip"}"#.utf8)))
  }

  func testSocketAccessAndFanout() throws {
    let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
      .appendingPathComponent(".build/t-" + UUID().uuidString.prefix(8))
    defer { try? FileManager.default.removeItem(at: directory) }
    let lease = try PlaybackHost(directory: directory)
    XCTAssertThrowsError(try PlaybackHost(directory: directory))
    let peer = PlaybackPeer(rule: "test", name: "Meter", team: "same")
    let service = PlaybackService(
      holding: lease, host: "Test", board: PlaybackBoard(), team: "same",
      identify: { _ in peer }, serve: { _ in })
    XCTAssertTrue(service.start())
    defer { service.stop() }
    let socket = directory.appendingPathComponent("playback.sock")
    let client = try PlaybackClient(socket: socket, timeout: 1)
    let id = PlaybackPeer.key(peer.rule)
    XCTAssertEqual(try client.status().state, "off")
    service.allow(true)
    XCTAssertEqual(try client.dip().state, "approval")
    XCTAssertEqual(try client.request("activity", ["id": "a"]).state, "approval")
    service.choose(id, .replyActivity, true)
    XCTAssertTrue(try client.request("activity", ["id": "a"]).ok)
    XCTAssertEqual(
      try client.request("levels", ["app": "com.openai.codex", "id": "b"]).state, "unavailable")
    service.forward(["speaking": true, "call": true, "at": 1.5, "bands": ["private": [1, 2, 3]]])
    let event = try client.next()
    XCTAssertEqual(event["speaking"] as? Bool, true)
    XCTAssertNil(event["bands"])
    service.choose(id, .replyActivity, false)
    XCTAssertEqual(try client.next()["event"] as? String, "ended")
    XCTAssertEqual(try client.request("settings").state, "approval")
    service.choose(id, .replySettings, true)
    XCTAssertEqual(try client.exchange("settings", ["enabled": true, "db": 16])["db"] as? Int, 16)
    XCTAssertTrue(try PlaybackHost.read(at: directory).enabled)
    XCTAssertEqual(
      try client.request("mix", ["id": "m", "players": ["com.spotify.client"]]).state, "approval")
    service.choose(id, .playbackMix, true)
    XCTAssertEqual(
      try client.request("mix", ["id": "m", "players": [], "replies": true]).state, "denied")
    XCTAssertTrue(try client.request("mix", ["id": "m", "players": ["com.spotify.client"]]).ok)
    service.forward([
      "call": true, "speaking": true, "at": 2.0, "health": ["repliesTap": true],
      "bands": ["com.openai.codex": [0.2, 0.5, 0.4, 1.0]],
    ])
    let musicOnly = try client.next()
    XCTAssertNil(musicOnly["call"])
    XCTAssertNil((musicOnly["health"] as? [String: Any])?["repliesTap"])
    XCTAssertNil((musicOnly["bands"] as? [String: Any])?["com.openai.codex"])
    let other = try PlaybackClient(socket: socket, timeout: 1)
    XCTAssertEqual(
      try other.request("mix", ["id": "q", "players": ["com.apple.Music"]]).state, "busy")
    XCTAssertTrue(try client.request("stop", ["id": "m"]).ok)
    XCTAssertTrue(try other.request("mix", ["id": "q", "players": ["com.apple.Music"]]).ok)
    service.allow(false)
    XCTAssertEqual(try other.next()["state"] as? String, "off")
    service.stop()
    XCTAssertThrowsError(try PlaybackClient(socket: socket))
  }

  func testSlowCallChecks() {
    func proof(_ time: Double, _ evidence: Voice.Evidence = .confirmed, _ pid: pid_t = 17)
      -> Voice.Check
    {
      .init(evidence: evidence, at: time, retries: 0, pid: pid)
    }
    var session = Voice.Session()
    var gate = SpotifyHandoffs()
    var policy = SpotifyDucking()
    policy.watch(["spotifyDucking": true, "spotifyDuckingDb": 9], now: 0)
    policy.routeOK = true
    _ = session.observe(proof(0, .absent), access: true)
    precondition(!session.active && !session.keepConnection(at: 0))
    var checks = 0
    var now = 1.0
    for i in 0..<108 {
      let old = proof(now)
      _ = session.observe(old, access: true)
      precondition(session.active)
      now += i < 103 ? 0.76 + Double(i % 6) * 0.32 : 0.07
      let refreshed = old.revalidated(for: 17, clock: { now }) {
        checks += 1
        return proof(now)
      }
      precondition(refreshed?.validUntil(now) ?? 0 > now)
      let valid = refreshed?.permitsOpening(for: 17, at: now) == true && session.active
      let keep = policy.relay(
        call: valid, rechecking: false, probe: false, delayed: false, reply: valid, restoring: false
      )
      if !policy.zeroDelay && keep { precondition(gate.begin(at: now)) }
      policy.zeroDelay = keep
      _ = session.observe(proof(now), access: true)
      _ = session.observe(proof(now + 0.01, .unreadable), access: true)
      precondition(session.keepConnection(at: now + 0.02))
      policy.zeroDelay = policy.relay(
        call: false, rechecking: session.keepConnection(at: now + 0.02), probe: false,
        delayed: false, reply: false, restoring: false)
      precondition(policy.zeroDelay)
      precondition(!policy.canStartRelay(call: false, probe: false))
      now += 0.03
    }
    precondition(checks == 103 && gate.attempts == 1)
    precondition(session.observe(proof(now, .unavailable), access: false))
    precondition(!session.active && !session.keepConnection(at: now))
    precondition(
      !policy.relay(
        call: false, rechecking: false, probe: false, delayed: false, reply: false, restoring: false
      ))
    for evidence in [Voice.Evidence.absent, .unreadable, .unavailable] {
      precondition(proof(1).revalidated(for: 17, clock: { 2 }, read: { proof(2, evidence) }) == nil)
    }
    precondition(
      proof(1).revalidated(for: 17, clock: { 2 }, read: { proof(2, .confirmed, 18) }) == nil)
    precondition(proof(1).revalidated(for: 17, clock: { 2 }, read: { proof(1) }) == nil)
    session = Voice.Session()
    _ = session.observe(proof(0), access: true)
    precondition(session.active)
    _ = session.observe(proof(1, .absent), access: true)
    precondition(session.readAgain && session.keepConnection(at: 1))
    _ = session.observe(proof(1.1, .absent), access: true)
    precondition(!session.keepConnection(at: 1.1))
    _ = session.observe(proof(2), access: true)
    _ = session.observe(proof(2.1, .unreadable), access: true)
    precondition(!session.keepConnection(at: 2 + 3))
    _ = session.observe(proof(3, .unavailable), access: false)
    precondition(!session.keepConnection(at: 3))
    var attempts = SpotifyHandoffs()
    for i in 0..<146 {
      policy.routeOK = i % 2 == 0
      let start = attempts.begin(at: Double(i) * 2)
      precondition(start == (i < 3))
    }
    precondition(attempts.blocked && attempts.attempts == 3 && !attempts.begin(at: 10000))
    var distinct = SpotifyHandoffs()
    for i in 1...50 { precondition(distinct.begin(at: Double(i) * 60)) }
  }
}
