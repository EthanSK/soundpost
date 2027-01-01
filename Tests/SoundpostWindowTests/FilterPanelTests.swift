import SoundpostClient
import SwiftUI
import Combine
import XCTest

@testable import Soundpost
@testable import SoundpostKit

final class FilterPanelTests: XCTestCase {
  @MainActor func testTimelineBatchesKeepGapsDotsAndLevels() throws {
    _ = NSApplication.shared
    let readings: [FilterReading] = (0..<150).filter { $0 != 100 }.map { (i: Int) -> FilterReading in
      FilterReading(at: Double(i) / 5, requested: .mac, source: .mac, state: .mixed,
                    input: -16, afterPlayback: i == 105 ? -16.0 : -24.0, output: i == 105 ? -16.0 : -25.0)
    }
    for kind in [FilterTimeline.Kind.removed, .levels] {
      let plot = FilterTimeline(points: readings, end: 29.8, kind: kind)
      let data = plot.columns(base: -72)
      XCTAssertEqual(data.count, 149)
      XCTAssertEqual(data[100].start - data[99].finish, 0.2, accuracy: 0.0001)
      XCTAssertEqual(data.last?.finish, 0)
      XCTAssertEqual(data[0].base, kind == .removed ? 0 : -72)
      XCTAssertEqual(data[0].height, kind == .removed ? 8 : -25)
      XCTAssertEqual(data[0].top, kind == .removed ? 9 : -16)
      XCTAssertEqual(data.filter { $0.top == 0 }.count, kind == .removed ? 1 : 0)
      for width in [188.0, 460.0] {
        let view = plot.frame(width: width, height: 145).background(Color.black)
          .environment(\.colorScheme, .dark)
        let image = try XCTUnwrap(ImageRenderer(content: view).cgImage)
        XCTAssertEqual(image.width, Int(width))
        XCTAssertEqual(image.height, 145)
        if let path = ProcessInfo.processInfo.environment["SOUNDPOST_PREVIEW"] {
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
          try XCTUnwrap(png).write(to: URL(fileURLWithPath: path + "-\(kind)-\(Int(width)).png"))
        }
      }
    }
    let levels = FilterLevels()
    var updates = 0
    let observation = levels.objectWillChange.sink { updates += 1 }
    let value = ["light": readings.last!]
    levels.receive(value, now: 29.8)
    levels.receive(value, now: 29.9)
    XCTAssertEqual(updates, 1)
    levels.receive(value, now: 33)
    XCTAssertEqual(updates, 2)
    XCTAssertTrue(levels.history.isEmpty)
    observation.cancel()
  }

  func testRoutingChangesRequireChoosingChannelsAgain() {
    var choice = SpeakerSource()
    choice.mode = .device
    choice.deviceUID = "test"
    choice.left = 2
    choice.right = 3
    choice.channelNames = ["Loop L", "Loop R"]
    XCTAssertTrue(
      ReferenceDevice(id: "test", name: "USB", channels: ["", "", "Loop L", "Loop R"]).matches(
        choice))
    XCTAssertFalse(
      ReferenceDevice(id: "test", name: "USB", channels: ["", "", "Mic", "Loop R"]).matches(choice))
    XCTAssertFalse(ReferenceDevice(id: "test", name: "USB", channels: ["", ""]).matches(choice))
    XCTAssertFalse(
      ReferenceDevice(id: "other", name: "USB", channels: ["", "", "Loop L", "Loop R"]).matches(
        choice))
  }
  @MainActor func testAppGrantAndRendering() async throws {
    _ = NSApplication.shared
    func app(_ access: [PlaybackPermission: PlaybackAccess]) -> PlaybackApp {
      PlaybackApp(id: "1", name: "Test Meter", team: "test", sameDeveloper: true, access: access)
    }
    XCTAssertFalse(app([.lowerSpotify: .allowed, .replyActivity: .waiting]).canReportFilter)
    XCTAssertFalse(app([.soundLevels: .denied]).canReportFilter)
    let client = app([.playbackMix: .allowed])
    XCTAssertTrue(client.canReportFilter)
    let reading = FilterReading(
      at: ProcessInfo.processInfo.systemUptime, requested: .device,
      source: .mac, state: .mixed, input: -16, afterPlayback: -24, output: -25, delayMs: 26,
      reference: -17, otherOutput: true)
    XCTAssertEqual(reading.playbackReduction, 8)
    XCTAssertEqual(reading.noiseReduction, 1)
    for width in [188.0, 460.0] {
      for state in [0, 1, 2] {
        let metrics = FilterLevels(initial: state == 2 ? [client.id: reading] : [:])
        let root = LiveFilter(
          levels: metrics,
          context: FilterContext(apps: [client], running: true, connections: state > 0),
          sections: SettingsSections()
        )
        .frame(width: width).padding().background(Color.black).environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: root)
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertLessThan(image.height, 630)
        if let base = ProcessInfo.processInfo.environment["SOUNDPOST_PREVIEW"], state == 2 {
          let bitmap = NSBitmapImageRep(cgImage: image)
          try bitmap.representation(using: .png, properties: [:])?.write(
            to:
              URL(fileURLWithPath: base + "-\(Int(width)).png"))
        }
      }
    }
  }
}
