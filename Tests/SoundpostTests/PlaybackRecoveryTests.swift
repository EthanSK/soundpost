import Foundation
import SoundpostClient
import XCTest

@testable import SoundpostKit

final class PlaybackRecoveryTests: XCTestCase {
  func testShortLivedReplacementTapsDoNotSpendTheGongBudget() {
    var apps = AppPlayback()
    apps.want(true, at: 0)
    apps.sound()
    XCTAssertTrue(apps.canPromote(tapAge: 0, scanPeriod: 0.45))
    XCTAssertTrue(apps.begin(at: 1))
    for age in [0.12, 0.4, 0.6, 0.89] {
      XCTAssertFalse(apps.canPromote(tapAge: age, scanPeriod: 0.45))
    }
    XCTAssertTrue(apps.canPromote(tapAge: 0.91, scanPeriod: 0.45))
    XCTAssertTrue(apps.begin(at: 2))
    XCTAssertTrue(apps.begin(at: 3))
    XCTAssertFalse(apps.begin(at: 4))
    XCTAssertFalse(apps.canPromote(tapAge: 100, scanPeriod: 0.45))
  }

  func testOnlyANewSpotifySessionOnAStableRouteCanRecoverGongDips() {
    let launch = Date(timeIntervalSince1970: 1000)
    let next = launch.addingTimeInterval(1)
    let route = DuckRouteRecovery.Route(
      stream: PlaybackStream(device: 1, uid: "output", stream: 2, pair: .stereo), rate: 48000,
      music: [AudioOwner(id: 3, pid: 4, name: "Player", running: true)], reply: nil)
    var apps = AppPlayback()
    apps.want(true, at: 0)
    apps.sound()
    for time in 1...4 { XCTAssertEqual(apps.begin(at: Double(time), launch: launch), time < 4) }
    apps.checkRestart(at: 30, launch: next, route: route)
    apps.checkRestart(at: 31, launch: next, route: route)
    XCTAssertEqual(apps.fault, "unstable")
    apps.playing(false, at: 32)
    apps.playing(true, at: 90)
    for n in 0...200 {
      let now = 90 + 0.5 * Double(n)
      apps.newRoute()
      apps.checkRestart(at: now, launch: n % 2 == 0 ? nil : launch, route: route)
      XCTAssertFalse(apps.begin(at: now))
    }
    apps.checkRestart(at: 200, launch: next, route: route)
    apps.checkRestart(at: 200.4, launch: next, route: nil)
    apps.checkRestart(at: 200.8, launch: next, route: route)
    XCTAssertFalse(apps.keeps)
    apps.checkRestart(at: 201.2, launch: next, route: route)
    XCTAssertTrue(apps.keeps)
    XCTAssertFalse(apps.begin(at: 202), "Old audio must not prove the new session is audible")
    apps.sound()
    for time in 203...206 { XCTAssertEqual(apps.begin(at: Double(time), launch: next), time < 206) }
    apps.checkRestart(at: 300, launch: next, route: route)
    apps.checkRestart(at: 300.4, launch: next, route: route)
    XCTAssertEqual(apps.fault, "unstable")
    apps.want(false, at: 301)
    apps.checkRestart(at: 400, launch: next.addingTimeInterval(1), route: route)
    XCTAssertFalse(apps.keeps)
  }

  func testDelayResizeKeepsDirectPlaybackAfterFailure() throws {
    let engine = ReplyPlaybackEngine()
    let player = try XCTUnwrap(AudioSource(player: "org.example.test"))
    // Run the whole sequence on the meter queue, including teardown, so
    // no timer can start real device discovery between these updates.
    engine.queue.sync {
      defer { engine.applyMix(Mix()) }
      var mix = Mix()
      mix.sources = [.music, player]
      mix.delays = [.music: 1580]
      engine.applyMix(mix)
      engine.failures = [player]
      for (offset, reason) in ["stream", "format", "route", "start", "unstable"].enumerated() {
        engine.bypass[.music] = reason
        mix.delays[.music] = 1581 + offset
        engine.applyMix(mix)
        XCTAssertEqual(engine.bypass[.music], reason)
        XCTAssertEqual(engine.failures, [player])
      }
      // An explicit off/on is a fresh attempt. Only a removed player
      // should lose its previous capture failure.
      mix.delays.removeAll()
      engine.applyMix(mix)
      XCTAssertNil(engine.bypass[.music])
      XCTAssertEqual(engine.failures, [player])
      mix.sources.remove(player)
      mix.delays[.music] = 1580
      engine.applyMix(mix)
      XCTAssertNil(engine.bypass[.music])
      XCTAssertTrue(engine.failures.isEmpty)
      mix.sources.insert(player)
      engine.applyMix(mix)
      XCTAssertFalse(engine.failures.contains(player))
    }
  }

  func testSlowMeterScanDoesNotDropDelayedMusic() throws {
    let directory = try playbackFixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let peer = PlaybackPeer(rule: "fixture", name: "Meter", team: "same")
    var changes = [Int?]()
    let service = PlaybackService(
      holding: try PlaybackHost(directory: directory), host: "Test", board: PlaybackBoard(),
      team: peer.team, identify: { fd in
        var size: Int32 = 4096
        XCTAssertEqual(setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout.size(ofValue: size))), 0)
        return peer
      },
      serve: { changes.append($0.mix.delays[.music]) })
    XCTAssertTrue(service.start())
    defer { service.stop() }
    service.allow(true)
    let client = try PlaybackClient(
      socket: directory.appendingPathComponent("playback.sock"), timeout: PlaybackLink.feedTimeout)
    let request: [String: Any] = [
      "id": "lights", "players": ["com.spotify.client"],
      "spotifyDelay": true, "spotifyDelayMs": 1580,
    ]
    XCTAssertEqual(try client.request("mix", request).state, "approval")
    let id = PlaybackPeer.key(peer.rule)
    service.choose(id, .playbackMix, true)
    XCTAssertTrue(try client.request("mix", request).ok)
    // The renderer can be busy discovering devices for longer than a feed read.
    // A live connection must survive without inventing level or call evidence.
    let clock = ProcessInfo.processInfo
    let start = clock.systemUptime
    repeat {
      let event = try client.next()
      XCTAssertEqual(event["event"] as? String, "mix")
      XCTAssertEqual(event["id"] as? String, "lights")
      XCTAssertEqual(event["heartbeat"] as? Bool, true)
      XCTAssertEqual(Set(event.keys), ["id", "v", "event", "heartbeat"])
    } while clock.systemUptime - start <= PlaybackLink.feedTimeout
    service.forward(["at": clock.systemUptime, "health": ["spotifyDelayActiveMs": 1580]])
    let resumed = try client.next()
    XCTAssertEqual((resumed["health"] as? [String: Int])?["spotifyDelayActiveMs"], 1580)
    // Fill the socket without reading. A separate request on the service
    // queue proves the burst finished before this client starts reading.
    let control = try PlaybackClient(socket: directory.appendingPathComponent("playback.sock"), timeout: 2)
    for _ in 0..<300 { service.forward(["bands": ["com.spotify.client": [0.1, 0.2, 0.3, 1.0]]]) }
    _ = try control.status()
    var delivered = 0
    while try client.next()["heartbeat"] == nil { delivered += 1 }
    XCTAssertGreaterThan(delivered, 0)
    XCTAssertLessThan(delivered, 300)
    service.choose(id, .playbackMix, false)
    XCTAssertEqual(try client.next()["event"] as? String, "ended")
    service.stop()
    XCTAssertEqual(changes, [1580, nil])
  }

  func testStalledDeviceResumesAtUnity() {
    for rate in [44100, 48000, 96000] {
      let gain = PlaybackGain(rate: Double(rate))
      let start: UInt64 = 10_000_000_000
      let frames = rate / 20
      let stereo = Array(repeating: Float(0.25), count: frames * 2)
      var samples = stereo
      gain.dip(PlaybackDip(), layer: 0, now: start)
      gain.render(&samples, frames: frames, now: start)
      XCTAssertEqual(gain.appReduction, 5)
      XCTAssertEqual(gain.reduction, 0)
      XCTAssertLessThan(samples.last!, stereo.last!)
      samples = stereo
      gain.render(&samples, frames: frames, now: start + 4_000_000_000)
      XCTAssertEqual(samples, stereo)
      XCTAssertTrue(gain.atUnity)
      XCTAssertEqual(gain.appReduction, 0)
    }
  }

  func testInvalidAccessFileNeverResetsAChoice() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("soundpost-access.json")
    let peer = PlaybackPeer(rule: "fixture", name: "Example", team: "EXAMPLETEAM")
    let invalid =
      #"{"version":1,"apps":[{"name":"Example","rule":"fixture","team":"EXAMPLETEAM","asked":["lowerSpotify","lowerSpotify"],"choices":{"lowerSpotify":false}}]}"#
    for raw in [invalid, "{", #"{"version":2,"apps":[]}"#] {
      try Data(raw.utf8).write(to: file)
      var apps = PlaybackApps(directory: directory, team: peer.team)
      XCTAssertTrue(apps.unreadable)
      XCTAssertFalse(apps.note(peer, .lowerSpotify))
      XCTAssertTrue(apps.rows.isEmpty)
      XCTAssertFalse(apps.anyAllowed(.lowerSpotify))
      XCTAssertEqual(try Data(contentsOf: file), Data(raw.utf8))
    }
  }

  func testSendControlsFollowTheHostsActualProfile() throws {
    let settings = PlaybackDip.controls
    let defaults = try PlaybackRequest(Data(#"{"v":1,"op":"dip"}"#.utf8)).dip
    XCTAssertEqual(settings["db"]?["default"], defaults.db)
    XCTAssertEqual(settings["attackMs"]?["default"], defaults.attackMs)
    XCTAssertEqual(settings["holdMs"]?["default"], defaults.holdMs)
    XCTAssertEqual(settings["releaseMs"]?["default"], defaults.releaseMs)
    for (key, spec) in settings {
      let minimum = try XCTUnwrap(spec["min"])
      let maximum = try XCTUnwrap(spec["max"])
      for value in [minimum - 1, minimum, maximum, maximum + 1] {
        let line = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "dip", key: value])
        XCTAssertEqual((try? PlaybackRequest(line)) != nil, (minimum...maximum).contains(value))
      }
    }
    for timeout in [Double.nan, .infinity, -.infinity, 0, -5] {
      XCTAssertThrowsError(try PlaybackClient(socket: directoryForMissingHost, timeout: timeout))
    }
  }

  private var directoryForMissingHost: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }
}
