import XCTest
@testable import SoundpostKit

final class ClientActivityTests: XCTestCase {
  private func app(_ id: Int) -> PlaybackApp {
    PlaybackApp(id: String(id), name: "Light", team: "test", sameDeveloper: false,
                access: [.soundLevels: .allowed])
  }

  func testGrantsAreNotContactsAndOnlyTheLastSubscriptionEndingStartsExpiry() {
    let start = Date(timeIntervalSinceReferenceDate: 1_000)
    let clients = [app(1), app(2)]
    var log = ClientActivityLog()
    XCTAssertTrue(log.snapshot(apps: clients, live: [], at: start).isEmpty)
    log.request("2", at: start)
    let rows = log.snapshot(apps: clients, live: ["1"], at: start)
    XCTAssertEqual(rows.map(\.id), ["1", "2"])
    XCTAssertTrue(rows[0].connected)
    XCTAssertEqual(rows[1].lastSeen, start)
    let later = start.addingTimeInterval(1200)
    XCTAssertEqual(log.snapshot(apps: clients, live: ["1"], at: later).map(\.id), ["1"])
    XCTAssertEqual(log.snapshot(apps: clients, live: [], at: later).first?.lastSeen, later)
    XCTAssertEqual(log.snapshot(apps: clients, live: [], at: later.addingTimeInterval(899)).count, 1)
    XCTAssertTrue(log.snapshot(apps: clients, live: [], at: later.addingTimeInterval(900)).isEmpty)
  }

  func testRecentIsBoundedSortedAndForgettingDropsAllHistory() {
    let start = Date(timeIntervalSinceReferenceDate: 1_000)
    let apps = (0..<32).map(app)
    var log = ClientActivityLog()
    for (index, app) in apps.enumerated() {
      log.request(app.id, at: start.addingTimeInterval(Double(index)))
    }
    let now = start.addingTimeInterval(32)
    let rows = log.snapshot(apps: apps, live: [], at: now)
    XCTAssertEqual(rows.map(\.id), apps.suffix(ClientActivityLog.limit).reversed().map(\.id))
    XCTAssertTrue(log.snapshot(apps: [], live: [], at: now).isEmpty)
    XCTAssertTrue(log.snapshot(apps: apps, live: [], at: now).isEmpty)
  }
}
