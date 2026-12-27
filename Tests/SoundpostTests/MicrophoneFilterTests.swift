import Foundation
import XCTest

@testable import SoundpostClient

final class MicrophoneFilterTests: XCTestCase {
  private func samples(_ seed: UInt32, _ count: Int) -> [Float] {
    var x = seed
    return (0..<count).map { _ in
      x = x &* 1_664_525 &+ 1_013_904_223
      return Float(Int32(bitPattern: x)) * 1e-10
    }
  }

  func testThreeClientsUseDifferentEvidence() throws {
    let ref = samples(5, 12000)
    let voice = samples(8, 3200)
    let speaker = ref[3000..<6200].map { 0.21 * $0 }
    let settings = MicrophoneFilterSettings()
    let command = CommandSourceFilter()
    XCTAssertTrue(
      MicrophoneFilters.run(
        command, .init(speaker, reference: ref, alignedAt: 3110), settings: settings))
    XCTAssertFalse(
      MicrophoneFilters.run(
        command, .init(zip(speaker, voice).map(+), reference: ref, alignedAt: 3110),
        settings: settings))
    XCTAssertFalse(
      MicrophoneFilters.run(command, .init(voice, reference: [], alignedAt: 0), settings: settings))
    let spoken = Array(speaker.prefix(640))
    let speech = try XCTUnwrap(
      MicrophoneFilters.run(
        NearbySpeechFilter(),
        .init(
          spoken, left: Array(repeating: 0, count: ref.count), right: ref, expected: 8000,
          radius: 1000), settings: settings))
    XCTAssertEqual(speech.index, 3000)
    XCTAssertLessThan(speech.power, 0.00001)
    var local = Array(speaker.prefix(384))
    for i in 352..<384 { local[i] += voice[i] }
    let input = LightLevelFilter.Input(
      local, left: ref, right: nil, train: 288, search: 0...8000, path: .reflected)
    XCTAssertNil(
      MicrophoneFilters.run(LightLevelFilter(), input, settings: .init(reflections: false)))
    let light = try XCTUnwrap(MicrophoneFilters.run(LightLevelFilter(), input, settings: settings))
    XCTAssertEqual(
      PlaybackProjection.energy(light.rest, 352..<384), PlaybackProjection.energy(voice, 352..<384),
      accuracy: 0.0001)
  }

  func testRoomFloorRequiresStationaryEvidenceAndResets() {
    let quiet = [Float](repeating: 0.000064, count: 80)
    var room = RoomNoise()
    func level(_ t: Double, _ db: Double, voice: Bool = false, enabled: Bool = true) -> Double {
      room.level(db, power: quiet, time: t, voice: voice, settings: .init(background: enabled))
    }
    for _ in 0..<30 { XCTAssertEqual(level(1, -42), -42) }
    for i in 1...25 { _ = level(1 + 0.02 * Double(i), -42) }
    XCTAssertLessThan(level(1.52, -42), -52)
    XCTAssertEqual(level(1.54, -42, voice: true), -42)
    XCTAssertEqual(level(1.56, -24), -24, accuracy: 0.2)
    XCTAssertEqual(level(1.58, -42, enabled: false), -42)
    XCTAssertEqual(level(1.6, -42), -42)
    for i in 1...25 { _ = level(1.6 + 0.02 * Double(i), -42) }
    XCTAssertEqual(level(4, -42), -42)
  }

  func testSoundpostSettingsRoundTrip() {
    let name = "soundpost.filter-test." + UUID().uuidString
    let user = UserDefaults.standard
    defer { user.removePersistentDomain(forName: name) }
    XCTAssertEqual(MicrophoneFilterSettings.load(from: name), .init())
    user.setPersistentDomain([MicrophoneFilterSettings.backgroundKey: false], forName: name)
    XCTAssertEqual(MicrophoneFilterSettings.load(from: name), .init(background: false))
    user.setPersistentDomain([MicrophoneFilterSettings.reflectionsKey: false], forName: name)
    XCTAssertEqual(MicrophoneFilterSettings.load(from: name), .init(reflections: false))
  }
}
