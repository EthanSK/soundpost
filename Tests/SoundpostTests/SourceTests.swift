import SoundpostClient
import XCTest

@testable import SoundpostKit

final class SourceTests: XCTestCase {
  private func scratch() -> URL {
    URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
      .appendingPathComponent(".build/t-" + UUID().uuidString.prefix(8))
  }

  func testLiveStateOnlyTracksActualSignalsAndExpires() {
    var signals = PlaybackService.Signals()
    XCTAssertTrue(signals.receive(["ducking": ["state": "ready", "reason": "call"]], at: 0))
    XCTAssertEqual(signals.reply, .waitingForCall)
    XCTAssertTrue(signals.receive(["ducking": ["state": "ducking", "reductionDb": 9]], at: 0.1))
    XCTAssertEqual(signals.reply, .lowered)
    XCTAssertFalse(signals.receive(["ducking": ["state": "ducking", "reductionDb": 4]], at: 0.2))
    XCTAssertTrue(
      signals.receive(
        ["speaking": true, "health": ["repliesTap": false, "spotifyDelayActiveMs": 1580]], at: 1))
    XCTAssertFalse(signals.speaking)
    XCTAssertEqual(signals.delay, 1580)
    XCTAssertTrue(signals.receive(["speaking": true, "health": ["repliesTap": true]], at: 1.5))
    XCTAssertTrue(signals.speaking)
    XCTAssertNil(signals.delay)
    XCTAssertTrue(signals.receive([:], at: 4))
    XCTAssertFalse(signals.visible)
    XCTAssertTrue(CueNotification.isValid("example.chime.v1"))
    XCTAssertFalse(CueNotification.isValid("not an event"))
  }

  func testMetersAndAudioOnsets() {
    let levels = PlaybackMeters()
    levels.record("a", peak: 0.5, at: 0)
    levels.record("a", peak: 0.2, at: 0.05)
    levels.record("b", peak: .nan, at: 0)
    XCTAssertEqual(levels.level("a", now: 0.06), 0.5)
    XCTAssertNil(levels.level("b", now: 0))
    XCTAssertNil(levels.level("a", now: 0.5))
    var onset = SoundOnset()
    XCTAssertFalse(onset.began(peak: 0.0001, threshold: -30, now: 0))
    XCTAssertTrue(onset.began(peak: 0.1, threshold: -30, now: 0.2))
    XCTAssertFalse(onset.began(peak: 0.1, threshold: -30, now: 0.6))
    XCTAssertFalse(onset.began(peak: 0.1, threshold: -30, now: 1))
    XCTAssertTrue(onset.began(peak: 0.1, threshold: -30, now: 1.7))
  }

  func testPerLayerConfirmationAndOverlappingDips() {
    let board = PlaybackBoard()
    let buffer = PlaybackDelay(milliseconds: 0, rate: 48000)
    board.attach(.music, output: buffer, levels: Bands())
    let start: UInt64 = 1_000_000_000
    let timing = PlaybackDip()
    var audio = [Float](repeating: 0.1, count: 9600)
    XCTAssertEqual(board.dip(.music, timing, app: "one", now: start), .started)
    XCTAssertTrue(board.dipActivity(now: start).began.isEmpty)
    buffer.gain.render(&audio, frames: 4800, now: start)
    XCTAssertEqual(board.dipActivity(now: start).began, ["one"])
    XCTAssertEqual(board.dip(.music, timing, app: "two", now: start + 2), .started)
    XCTAssertEqual(board.dipActivity(now: start + 2).active, ["one"])
    buffer.gain.render(&audio, frames: 4800, now: start + 2)
    let both = board.dipActivity(now: start + 3)
    XCTAssertEqual(both.began, ["two"])
    XCTAssertEqual(both.active, ["one", "two"])
    XCTAssertTrue(board.dipActivity(now: start + 4).began.isEmpty)
    XCTAssertTrue(board.dipActivity(now: start + 3_000_000_000).active.isEmpty)
  }

  func testRuleValidationAndPersistence() throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let lease = try PlaybackHost(directory: root)
    XCTAssertNil(SourceRule(bundleID: "com.openai.codex"))
    XCTAssertNil(SourceRule(bundleID: "com.ethansk.Soundpost"))
    XCTAssertNil(SourceRule(bundleID: "invalid"))
    var rule = try XCTUnwrap(SourceRule(bundleID: "com.example.a"))
    rule.lowerSpotify = true
    let saved = try lease.save(enabled: true, amount: 7, apps: false, sources: [rule])
    XCTAssertEqual(saved.sources, [rule])
    let updated = try lease.save(enabled: nil, amount: 9)
    XCTAssertEqual(updated.sources, [rule])
    XCTAssertEqual(try PlaybackHost.read(at: root), updated)
    XCTAssertThrowsError(try lease.save(enabled: nil, amount: nil, sources: [rule, rule]))
    var spotify = try XCTUnwrap(SourceRule(bundleID: "com.spotify.client"))
    spotify.lowerSpotify = true
    XCTAssertThrowsError(try lease.save(enabled: nil, amount: nil, sources: [spotify]))
    rule.threshold = -75
    XCTAssertThrowsError(try lease.save(enabled: nil, amount: nil, sources: [rule]))
    XCTAssertEqual(try PlaybackHost.read(at: root), updated)
    XCTAssertTrue(try lease.save(enabled: nil, amount: nil, sources: []).sources.isEmpty)
  }

  func testLocalSourcesStayOutOfClientMixAndSettings() throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let lease = try PlaybackHost(directory: root)
    let peer = PlaybackPeer(rule: "rule", name: "Player", team: "T")
    let id = PlaybackPeer.key(peer.rule)
    let board = PlaybackBoard()
    var demand = PlaybackDemand()
    let service = PlaybackService(
      holding: lease, host: "Test", board: board, team: "T", identify: { _ in peer },
      serve: { demand = $0 })
    XCTAssertTrue(service.start())
    defer { service.stop() }
    let client = try PlaybackClient(
      socket: root.appendingPathComponent("playback.sock"), timeout: 2)
    var settings = ReplyPlaybackChoice(enabled: false, amount: 9, apps: true)
    settings.sources = [try XCTUnwrap(SourceRule(bundleID: "com.example.private"))]
    service.configure(settings)
    service.allow(true)
    XCTAssertEqual(
      try client.request("mix", ["id": "m", "players": ["com.spotify.client"]]).state, "approval")
    service.choose(id, .playbackMix, true)
    XCTAssertTrue(try client.request("mix", ["id": "m", "players": ["com.spotify.client"]]).ok)
    service.forward(["localCue": "example.event"])
    service.forward([
      "at": 1.0, "call": false, "speaking": false, "health": [:],
      "bands": ["com.spotify.client": [0.1, 0.5, 0.2, 0.0]],
    ])
    let message = try client.next()
    XCTAssertNil(message["localCue"])
    XCTAssertEqual((message["bands"] as? [String: [Double]])?.count, 1)
    XCTAssertEqual(demand.levels.map(\.bundle), ["com.example.private"])
    XCTAssertEqual(demand.mix.sources, [.music])
    settings.sources.append(try XCTUnwrap(SourceRule(bundleID: "com.spotify.client")))
    service.configure(settings)
    let done = expectation(description: "updated")
    // The observer also receives disconnection and shutdown. Capture only
    // its initial snapshot after the preceding configuration is serialized.
    var received = false
    service.observe { report in
      guard !received else { return }
      received = true
      XCTAssertTrue(report.enabled)
      XCTAssertEqual(report.routes.count, 2)
      XCTAssertEqual(report.subscriptions[id], [.playbackMix])
      XCTAssertEqual(demand.levels.map(\.bundle), ["com.example.private"])
      done.fulfill()
    }
    wait(for: [done], timeout: 2)
  }
}
