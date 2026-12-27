import XCTest

@testable import SoundpostKit

final class ReplyMigrationTests: XCTestCase {
  private func fixture() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: dir) }
    return dir
  }

  func testHandoverKeepsOnlyTheReplyAmount() throws {
    let dir = try fixture()
    let legacy = dir.appendingPathComponent("timing.json")
    let original = Data(
      #"{"spotifyDuckingDb":9,"spotifyDucking":true,"appDucking":true,"leadMs":450}"#.utf8)
    try original.write(to: legacy)
    let waiting = try XCTUnwrap(PlaybackHost.previousReplyAmount(at: dir))
    XCTAssertEqual(waiting, 9)
    XCTAssertEqual(try Data(contentsOf: legacy), original)
    let file = dir.appendingPathComponent("soundpost.json")
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    // The client has already saved an unrelated change and retired the old keys.
    try Data(#"{"leadMs":420}"#.utf8).write(to: legacy)
    let host = try PlaybackHost(directory: dir)
    let restored = try host.initialChoice(waitingAmount: waiting)
    XCTAssertEqual(restored, ReplyPlaybackChoice(enabled: false, amount: 9))
    XCTAssertEqual(try PlaybackHost.read(at: dir), restored)
    let fields = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    XCTAssertEqual(Set(fields.keys), ["spotifyDucking", "spotifyDuckingDb", "appDucking"])
    XCTAssertEqual(try host.save(enabled: true, amount: nil).amount, 9)
    _ = try host.save(enabled: nil, amount: 6, apps: true)
    try original.write(to: legacy)
    XCTAssertNil(PlaybackHost.previousReplyAmount(at: dir))
    XCTAssertEqual(
      try host.initialChoice(waitingAmount: 9),
      ReplyPlaybackChoice(enabled: true, amount: 6, apps: true))
  }

  func testFinalSavedAmountWinsEvenAtDefault() throws {
    let dir = try fixture()
    let legacy = dir.appendingPathComponent("timing.json")
    let db = ReplyPlaybackChoice.initial.amount
    try Data("{\"spotifyDuckingDb\":\(db)}".utf8).write(to: legacy)
    let host = try PlaybackHost(directory: dir)
    XCTAssertEqual(try host.initialChoice(waitingAmount: 9), .initial)
    try Data(#"{"spotifyDuckingDb":7}"#.utf8).write(to: legacy)
    XCTAssertEqual(try host.initialChoice(), .initial)
  }

  func testInvalidOrMissingValuesDoNotChangeDefaultsOrReplaceBadSettings() throws {
    let dir = try fixture()
    let host = try PlaybackHost(directory: dir)
    XCTAssertEqual(try host.initialChoice(), .initial)
    for bad in ["true", "-1", "2", "25", "null", "\"9\"", "9.5", "{}", "["] {
      try Data("{\"spotifyDuckingDb\":\(bad)}".utf8).write(
        to: dir.appendingPathComponent("timing.json"))
      XCTAssertEqual(try host.initialChoice(), .initial)
    }
    let file = dir.appendingPathComponent("soundpost.json")
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    let invalid = Data("{".utf8)
    try invalid.write(to: file)
    XCTAssertThrowsError(try host.initialChoice(waitingAmount: 9))
    XCTAssertEqual(try Data(contentsOf: file), invalid)
  }
}

extension ReplyMigrationTests {
  func testEditWhileOldPlayerIsBusyThenRelaunchAndHandOver() throws {
    let dir = try fixture()
    let old = dir.appendingPathComponent("timing.json")
    let original = Data(#"{"spotifyDuckingDb":9,"spotifyDucking":true,"appDucking":true}"#.utf8)
    try original.write(to: old)
    let fd = open(dir.appendingPathComponent("reply-audio.lock").path, O_CREAT | O_RDWR, 0o600)
    XCTAssertGreaterThanOrEqual(fd, 0)
    defer { close(fd) }
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    do {
      let settings = try SoundpostPreferences(directory: dir)
      XCTAssertEqual(try settings.read(), ReplyPlaybackChoice(enabled: false, amount: 9))
      XCTAssertThrowsError(try PlaybackHost(preferences: settings))
      XCTAssertThrowsError(try SoundpostPreferences(directory: dir))
      XCTAssertEqual(try settings.save(replies: nil, amount: nil, clients: true).amount, 9)
      XCTAssertThrowsError(try settings.save(replies: nil, amount: 28, clients: nil))
      _ = try settings.save(replies: true, amount: 7, clients: nil)
      XCTAssertEqual(try Data(contentsOf: old), original)
      XCTAssertTrue(try settings.permissions().isEmpty)
      XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("playback.sock").path))
    }
    let reopened = try SoundpostPreferences(directory: dir)
    let choice = ReplyPlaybackChoice(enabled: true, amount: 7, apps: true)
    XCTAssertEqual(try reopened.read(), choice)
    XCTAssertThrowsError(try PlaybackHost(preferences: reopened))
    XCTAssertEqual(flock(fd, LOCK_UN), 0)
    let host = try PlaybackHost(preferences: reopened)
    XCTAssertEqual(try host.initialChoice(waitingAmount: 9), choice)
    XCTAssertThrowsError(try PlaybackHost(preferences: reopened))
    XCTAssertEqual(try host.save(enabled: false, amount: nil).amount, 7)
    XCTAssertEqual(try Data(contentsOf: old), original)
  }

  func testWaitingPermissionsOnlyApplyToPreviouslyRequestedActions() throws {
    let dir = try fixture()
    let settings = try SoundpostPreferences(directory: dir)
    let peer = PlaybackPeer(rule: "example", name: "Example", team: "demo")
    var access = PlaybackApps(directory: dir, team: "demo")
    XCTAssertTrue(access.note(peer, .soundLevels))
    let id = try XCTUnwrap(settings.permissions().first?.id)
    XCTAssertThrowsError(try settings.edit(id, permission: .lowerSpotify, allowed: true))
    try settings.edit(id, permission: .soundLevels, allowed: true)
    XCTAssertEqual(try settings.permissions().first?.access[.soundLevels], .allowed)
    try settings.edit(id, permission: .soundLevels, allowed: false)
    XCTAssertEqual(try settings.permissions().first?.access[.soundLevels], .denied)
    try settings.edit(id, permission: nil)
    XCTAssertTrue(try settings.permissions().isEmpty)
  }
}
