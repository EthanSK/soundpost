import SoundpostClient
import XCTest

@testable import SoundpostKit

final class BridgeTests: XCTestCase {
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
    XCTAssertTrue(try client.request("mix", ["id": "m", "players": ["com.spotify.client"]]).ok)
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
}
