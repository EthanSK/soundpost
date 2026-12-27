import SwiftUI
import XCTest

@testable import Soundpost
@testable import SoundpostKit

final class WindowTests: XCTestCase {
  @MainActor func testFilterCheckExpiresAndDoesNotRestart() throws {
    let key = "dev.soundpost.test." + UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: key))
    defer { prefs.removePersistentDomain(forName: key) }
    let now = Date()
    let check = FilterCheck(defaults: prefs, build: "1", start: true, now: now)
    check.record(connection: true)
    check.record(connection: false)
    XCTAssertEqual(check.changes, 1)
    XCTAssertEqual(check.connections, 1)
    let end = try XCTUnwrap(check.deadline)
    XCTAssertEqual(end.timeIntervalSince(now), 10800, accuracy: 0.01)
    let other = FilterCheck(defaults: prefs, build: "1", start: true, now: now.addingTimeInterval(1))
    XCTAssertEqual(other.deadline, end)
    check.expire(at: end)
    XCTAssertEqual(check.connections, 0)
    XCTAssertEqual(check.changes, 0)
    XCTAssertNil(check.deadline)
    other.stop()
    XCTAssertNil(FilterCheck(defaults: prefs, build: "1", start: true).deadline)
    XCTAssertNil(FilterCheck(defaults: prefs, build: "2", start: false).deadline)
  }

  @MainActor func testMouseAndKeyboardZoomEvents() throws {
    let key = "dev.soundpost.keys." + UUID().uuidString
    let suite = try XCTUnwrap(UserDefaults(suiteName: key))
    defer { suite.removePersistentDomain(forName: key) }
    func press(_ code: CGKeyCode, _ flags: CGEventFlags, _ handled: Bool, _ expected: Int) throws {
      let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
      cg.flags = flags
      let event = try XCTUnwrap(NSEvent(cgEvent: cg))
      XCTAssertEqual(Zoom.handle(event, defaults: suite), handled)
      XCTAssertEqual(suite.integer(forKey: Zoom.key), expected)
    }
    try press(24, [.maskCommand, .maskShift], true, 110)
    try press(27, .maskCommand, true, 100)
    try press(24, .maskCommand, true, 110)
    try press(29, .maskCommand, true, 100)
    try press(69, [.maskCommand, .maskNumericPad], true, 110)
    try press(78, .maskCommand, true, 100)
    try press(27, .maskCommand, true, 90)
    try press(82, .maskCommand, true, 100)
    try press(24, .maskShift, false, 100)
    try press(24, [.maskCommand, .maskAlternate], false, 100)
    try press(24, [.maskCommand, .maskControl], false, 100)
    try press(27, [.maskCommand, .maskShift], false, 100)
  }

  func testZoomBoundsAndReset() {
    XCTAssertEqual(Zoom.limit(Int.min), 75)
    XCTAssertEqual(Zoom.limit(Int.max), 175)
    XCTAssertEqual(Zoom.change(175, by: 1), 175)
    XCTAssertEqual(Zoom.change(75, by: -1), 75)
    XCTAssertEqual(Zoom.change(95, by: 1), 100)
    XCTAssertEqual(Zoom.change(105, by: -1), 100)
    XCTAssertEqual(Zoom.change(100, by: 1), 110)
    XCTAssertEqual(Zoom.change(100, by: -1), 90)
  }

  func testOnlyLatestPendingSnapshotSurvives() async {
    let worker = ControlWorker()
    for amount in 3...24 {
      worker.changes.continuation.yield(
        .init(
          choice: .init(enabled: true, amount: amount), report: .init(), issue: nil,
          settingsIssue: nil, running: true, editable: true))
    }
    worker.changes.continuation.finish()
    var values: [Int] = []
    for await state in worker.changes.stream { values.append(state.choice.amount) }
    XCTAssertEqual(values, [24])
  }

  // Exercise actual native content with no runtime, sockets, app activation or playback.
  @MainActor func testWindowReflowsWithoutMovingOrEnlargingItself() async throws {
    _ = NSApplication.shared
    let model = Coordinator()
    model.running = true
    model.editable = true
    model.trusted = false
    model.choice = .init(enabled: true, amount: 9, apps: true)
    model.report.apps = (0..<8).map { index in
      PlaybackApp(
        id: String(index), name: String(repeating: "Long Name ", count: 6),
        team: "EXAMPLE", sameDeveloper: false,
        access: [.playbackMix: .waiting, .soundLevels: .allowed])
    }
    model.report.activity = model.report.apps.map {
      ClientActivity(id: $0.id, name: $0.name, lastSeen: $0.id == "0" ? nil : Date())
    }
    let key = "dev.soundpost.preview." + UUID().uuidString
    let suite = try XCTUnwrap(UserDefaults(suiteName: key))
    defer { suite.removePersistentDomain(forName: key) }
    let window = NSWindow(
      contentRect: .init(x: 0, y: 0, width: 610, height: 520),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    let view = NSHostingView(rootView: ControlRoom(model: model).defaultAppStorage(suite))
    window.contentView = view
    for percent in [75, 100, 175, 100] {
      suite.set(percent, forKey: Zoom.key)
      for size in [NSSize(width: 360, height: 280), NSSize(width: 920, height: 780)] {
        window.setContentSize(size)
        await Task.yield()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.bounds.size, size)
        XCTAssertFalse(window.isVisible)
      }
    }
    XCTAssertEqual(model.choice.amount, 9)
    XCTAssertEqual(model.report.apps.count, 8)
  }
}
