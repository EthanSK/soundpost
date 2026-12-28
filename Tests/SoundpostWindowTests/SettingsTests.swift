import SoundpostClient
import SwiftUI
import XCTest

@testable import Soundpost
@testable import SoundpostKit

@MainActor final class SettingsTests: XCTestCase {
  func testIndependentSectionsAreSessionOnly() {
    let model = Coordinator()
    let sections = model.sections
    XCTAssertTrue(sections.allOpen)
    model.choice = .init(enabled: true, amount: 11, apps: true)
    let settings = model.choice
    for section in SettingsSection.allCases {
      sections.setAll(open: false)
      XCTAssertTrue(sections.allClosed)
      sections.binding(section).wrappedValue = true
      XCTAssertEqual(SettingsSection.allCases.filter(sections.isOpen), [section])
      XCTAssertFalse(sections.allOpen)
      sections.setAll(open: true)
      XCTAssertTrue(sections.allOpen)
      sections.binding(section).wrappedValue = false
      XCTAssertEqual(SettingsSection.allCases.filter { !sections.isOpen($0) }, [section])
    }
    XCTAssertEqual(settings, model.choice)
    XCTAssertTrue(SettingsSections().allOpen)
  }

  private func reading(_ t: Double, reduction: Double, noise: Double = 0) -> FilterReading {
    FilterReading(
      at: t, requested: .mac, source: .mac, state: reduction == 0 ? .clear : .mixed,
      input: -21, afterPlayback: -21 - reduction, output: -21 - reduction - noise,
      delayMs: nil, reference: -11)
  }

  func testNoticePointsToTheActualBlocker() {
    let client = PlaybackApp(
      id: "meter", name: "Meter", team: "test", sameDeveloper: true,
      access: [.soundLevels: .allowed, .lowerSpotify: .waiting])
    let model = Coordinator()
    model.choice = .init(enabled: true, amount: 12, apps: false)
    func notice() -> FilterNotice? { FilterContext(model).notice(model.levels) }
    XCTAssertEqual(notice(), .connecting)
    model.issue = "Host unavailable"
    XCTAssertEqual(notice(), .setup)
    model.issue = nil
    model.running = true
    XCTAssertEqual(notice(), .connectionsOff)
    XCTAssertTrue(notice()?.needsAccess == true)
    model.choice = .init(enabled: true, amount: 12, apps: true)
    XCTAssertEqual(notice(), .noAccess)
    model.report.apps = [client]
    XCTAssertEqual(model.pendingRequests, 1)
    XCTAssertEqual(notice(), .silent)
    XCTAssertFalse(notice()?.needsAccess == true)
    model.levels.receive(["other": reading(1, reduction: 5)], now: 1)
    XCTAssertEqual(notice(), .silent)
    model.levels.receive([client.id: reading(2, reduction: 0)], now: 2)
    XCTAssertNil(notice())
    model.report.apps = []
    XCTAssertEqual(notice(), .noAccess)
    XCTAssertEqual(model.pendingRequests, 0)
    model.sections.setAll(open: false)
    model.sections.show(.access)
    XCTAssertEqual(model.sections.destination, .access)
    XCTAssertEqual(SettingsSection.allCases.filter(model.sections.isOpen), [.access])
  }

  func testMeasuredEffectComesBeforeMatchAndMissingIsNotZero() {
    var value = reading(1, reduction: 0)
    XCTAssertEqual(value.totalReduction, 0)
    XCTAssertEqual(value.outcome, "No speaker sound matched.")
    value.state = .idle
    XCTAssertEqual(value.outcome, "The mic is quiet.")
    value = reading(2, reduction: 0, noise: 4)
    XCTAssertEqual(value.totalReduction, 4)
    XCTAssertEqual(value.comparisonDetail, "No speaker sound matched")
    XCTAssertEqual(value.outcome, "Removing steady background noise.")
    value = reading(3, reduction: 7, noise: 2)
    XCTAssertEqual(value.totalReduction, 9)
    XCTAssertTrue(value.outcome.contains("Other sound"))
    value.state = .playback
    XCTAssertEqual(value.comparisonDetail, "Only speaker sound matched")
    XCTAssertFalse(value.outcome.contains("Other sound"))
    XCTAssertTrue(value.outcome.contains("speaker sound"))
    value.requested = .device
    XCTAssertTrue(value.sourceDescription.contains("unavailable"))
    value.otherOutput = true
    XCTAssertTrue(value.sourceDescription.contains("another output"))
    for state in [FilterReading.State.waiting, .unavailable] {
      let missing = FilterReading(at: 4, requested: .mac, source: .mac, state: state)
      XCTAssertNil(missing.totalReduction)
      XCTAssertTrue(missing.outcome.contains("unchanged"))
    }
    XCTAssertEqual(FilterReading.amount(0.01), "<0.1 dB")
  }

  func testGapAndResumeKeepOnlyMeasuredIntervals() {
    var history = FilterHistory()
    history.append(reading(1, reduction: 8), now: 1)
    history.append(FilterReading(at: 1.2, requested: .mac, source: .mac, state: .waiting), now: 1.2)
    history.append(reading(1.4, reduction: 0), now: 1.4)
    XCTAssertEqual(history.measured(at: 1.4).map(\.at), [1, 1.4])
    XCTAssertEqual(history.measured(at: 1.4).compactMap(\.totalReduction), [8, 0])
    XCTAssertTrue(history.measured(at: 32).isEmpty)
  }

  func testReportsAreSeparateAndDropOnDisconnect() {
    let levels = FilterLevels()
    let both = ["a": reading(1, reduction: 9, noise: 3), "b": reading(1.1, reduction: 0)]
    levels.receive(both, now: 1.1)
    levels.receive(both, now: 1.2)
    XCTAssertEqual(levels.history["a"]?.readings.count, 1)
    XCTAssertEqual(levels.history["a"]?.readings.first?.playbackReduction, 9)
    XCTAssertEqual(levels.history["a"]?.readings.first?.noiseReduction, 3)
    XCTAssertEqual(levels.history["b"]?.readings.first?.playbackReduction, 0)
    XCTAssertEqual(levels.readings, both)
    let offline = FilterReading(
      at: 1.2, requested: .mac, source: .mac, state: .unavailable,
      input: nil, afterPlayback: nil, output: nil, delayMs: nil)
    levels.receive(["a": offline], now: 1.2)
    XCTAssertNil(levels.history["b"])
    XCTAssertEqual(levels.history["a"]?.measured(at: 1.2).count, 1)
    levels.receive(["a": offline], now: 3)
    XCTAssertTrue(levels.history.isEmpty)
    XCTAssertTrue(levels.readings.isEmpty)
    levels.receive(both, now: 1.1)
    levels.receive([:], now: 1.3)
    XCTAssertTrue(levels.history.isEmpty)
  }

  func testTimeLimitAndPlaybackSourceChange() {
    var history = FilterHistory()
    for i in 0...400 {
      let time = Double(i) / 5
      history.append(reading(time, reduction: Double(i % 30)), now: time)
    }
    XCTAssertEqual(history.readings.count, 151)
    XCTAssertEqual(history.readings.first?.at, 50)
    history.append(reading(79.8, reduction: 0), now: 80)
    XCTAssertEqual(history.readings.last?.at, 80)
    var newSource = reading(81, reduction: 4)
    newSource.source = .device
    newSource.requested = .device
    history.append(newSource, now: 81)
    XCTAssertEqual(history.readings, [newSource])
  }

  // Capture the actual hosting views in an isolated non-activating panel.
  // A fixture supplies the measurements, no playback or new audio input. — GPT-6.3 Astra
  func testGraphAndSidebarLayouts() async throws {
    _ = NSApplication.shared
    let app = PlaybackApp(
      id: "sample", name: "Lights Action", team: "test",
      sameDeveloper: true, access: [.playbackMix: .allowed])
    let model = Coordinator()
    model.choice = .init(enabled: true, amount: 12, apps: true)
    model.running = true
    model.editable = true
    model.report.apps = [app]
    func show<V: View>(_ root: V, width: CGFloat, height: CGFloat, name: String) async throws {
      let window = NSPanel(
        contentRect: NSRect(x: -20000, y: -20000, width: width, height: height),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      let view = NSHostingView(rootView: root)
      window.contentView = view
      window.orderBack(nil)
      for _ in 0..<(name == "mic" ? 16 : 4) {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
      }
      XCTAssertEqual(view.bounds.width, width, accuracy: 1)
      XCTAssertFalse(window.isKeyWindow)
      if let directory = ProcessInfo.processInfo.environment["SOUNDPOST_LAYOUT_PREVIEW"] {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(
          to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
      }
    }
    try await show(FilterGraphWindow(model: model), width: 380, height: 420, name: "idle")
    model.sections.setAll(open: false)
    try await show(ControlRoom(model: model), width: 360, height: 480, name: "compact")
    try await show(ControlRoom(model: model), width: 740, height: 580, name: "folded")
    model.sections.set(.mic, open: true)
    try await show(ControlRoom(model: model), width: 1050, height: 720, name: "mic")
    model.sections.reference.selection.mode =
      model.sections.reference.saved.mode == .mac ? .external : .mac
    model.sections.setAll(open: false)
    try await show(ControlRoom(model: model), width: 740, height: 520, name: "draft")
    XCTAssertTrue(model.sections.reference.edited)
    model.sections.reference.cancel()
    XCTAssertFalse(model.sections.reference.edited)
    model.running = false
    try await show(FilterGraphWindow(model: model), width: 380, height: 300, name: "connecting")
    model.running = true
    model.report.apps = []
    try await show(FilterGraphWindow(model: model), width: 380, height: 300, name: "access")
    model.report.apps = [app]
    let now = ProcessInfo.processInfo.systemUptime
    for i in 0...148 {
      let time = now + Double(i - 148) / 5
      var value = reading(
        time, reduction: i % 18 < 3 ? 0 : 10 + 8 * sin(Double(i) / 6),
        noise: i % 18 < 3 ? 0 : 3)
      let level = 4 * sin(Double(i) / 4) + (i == 119 ? 14 : 0)
      value.input? += level
      value.afterPlayback? += level
      value.output? += level
      if (49...55).contains(i) {
        value = FilterReading(at: time, requested: .mac, source: .mac, state: .waiting)
      }
      model.levels.receive(["sample": value], now: time)
    }
    for width in [380, 650] {
      try await show(
        FilterGraphWindow(model: model), width: CGFloat(width), height: 660, name: "graph-\(width)")
    }
    let domain = "Soundpost-GraphTests-" + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    defaults.set(175, forKey: Zoom.key)
    try await show(
      FilterGraphWindow(model: model).defaultAppStorage(defaults), width: 380,
      height: 1360, name: "zoom")
    let fixtures: [(String, FilterReading)] = [
      ("zero", reading(now + 0.2, reduction: 0)),
      ("noise", reading(now + 0.4, reduction: 0, noise: 3)),
      ("waiting", FilterReading(at: now + 0.6, requested: .mac, source: .mac, state: .waiting)),
      (
        "missing",
        FilterReading(at: now + 0.8, requested: .device, source: .mac, state: .unavailable)
      ),
      (
        "fallback",
        FilterReading(
          at: now + 1, requested: .device, source: .mac, state: .playback,
          input: -19, afterPlayback: -33, output: -33, delayMs: 30, otherOutput: true)
      ),
    ]
    for (name, value) in fixtures {
      model.levels.receive(["sample": value], now: value.at)
      try await show(FilterGraphWindow(model: model), width: 380, height: 660, name: name)
    }
  }
}
