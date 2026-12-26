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
