import Foundation
import SoundpostClient
import XCTest

@testable import SoundpostKit

final class PlaybackRecoveryTests: XCTestCase {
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
