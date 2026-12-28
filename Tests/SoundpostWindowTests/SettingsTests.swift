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

  func testReportsAreSeparateAndDropOnDisconnect() {
    let levels = FilterLevels()
    let both = ["a": reading(1, reduction: 9, noise: 3), "b": reading(1.1, reduction: 0)]
    levels.receive(both, now: 1.1)
    levels.receive(both, now: 1.2)
    XCTAssertEqual(levels.history["a"]?.readings.count, 1)
    XCTAssertEqual(levels.history["a"]?.readings.first?.playbackReduction, 9)
    XCTAssertEqual(levels.history["a"]?.readings.first?.noiseReduction, 3)
    XCTAssertEqual(levels.history["b"]?.readings.first?.playbackReduction, 0)
    XCTAssertNil(levels.message(enabled: true))
    let offline = FilterReading(
      at: 1.2, requested: .mac, source: .mac, state: .unavailable,
      input: nil, afterPlayback: nil, output: nil, delayMs: nil)
    levels.receive(["a": offline], now: 1.2)
    XCTAssertNil(levels.history["b"])
    XCTAssertEqual(levels.history["a"]?.measured(at: 1.2).count, 1)
    levels.receive(["a": offline], now: 3)
    XCTAssertTrue(levels.history.isEmpty)
    XCTAssertNotNil(levels.message(enabled: true))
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
      for _ in 0..<4 {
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
    let now = ProcessInfo.processInfo.systemUptime
    for i in 0...148 {
      let time = now + Double(i - 148) / 5
      model.levels.receive(
        [
          "sample": reading(
            time, reduction: i % 18 < 3 ? 0 : 10 + 8 * sin(Double(i) / 6),
            noise: i % 18 < 3 ? 0 : 3)
        ], now: time)
    }
    for width in [380, 650] {
      try await show(
        FilterGraphWindow(model: model), width: CGFloat(width), height: 440, name: "graph-\(width)")
    }
  }
}
