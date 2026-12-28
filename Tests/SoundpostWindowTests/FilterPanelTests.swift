import SoundpostClient
import SwiftUI
import XCTest

@testable import Soundpost
@testable import SoundpostKit

final class FilterPanelTests: XCTestCase {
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
