import Darwin
import Foundation
import XCTest

@_spi(SoundpostHost) @testable import SoundpostClient

/// Synthetic levels and temporary sockets only.
final class FilterReadingTests: XCTestCase {
  private var now: Double { ProcessInfo.processInfo.systemUptime }

  func testLoopbackCanFollowTheOutputAndKeepTheSavedChannels() throws {
    let old = Data(#"{"mode":"device","deviceUID":"a","channelNames":["L","R"],"left":2,"right":3}"#.utf8)
    var device = try JSONDecoder().decode(SpeakerSource.self, from: old)
    XCTAssertEqual(device.resolved(forOutputUID: "b").mode, .device)
    device.onlyWhenOutput = true
    XCTAssertEqual(device.resolved(forOutputUID: "a"), device)
    XCTAssertEqual(device.resolved(forOutputUID: "b").mode, .mac)
    XCTAssertEqual(device.resolved(forOutputUID: nil).mode, .mac)
    XCTAssertEqual(device.resolved(forOutputUID: "a").right, 3)
    device.mode = .external
    XCTAssertEqual(device.resolved(forOutputUID: "b"), device)
  }

  func testPlaybackSourceLevelIsSeparateFromRemovedSound() throws {
    var window = FilterWindow()
    var sample = reading(1, .clear, input: -18, after: -18, delay: nil)
    XCTAssertNil(try JSONDecoder().decode(FilterReading.self, from: JSONEncoder().encode(sample)).reference)
    sample.reference = -10
    sample.otherOutput = true
    XCTAssertNil(window.add(sample))
    sample.reference = -110
    sample.at = 1.21
    let result = try XCTUnwrap(window.add(sample))
    XCTAssertEqual(try XCTUnwrap(result.reference), -13, accuracy: 0.1)
    XCTAssertEqual(result.playbackReduction, 0)
    XCTAssertTrue(result.isValid)
    sample.reference = .nan
    XCTAssertFalse(sample.isValid)
    sample.reference = -60
    sample.source = .device
    XCTAssertFalse(sample.isValid)
    sample.otherOutput = nil
    sample.at = 1.43
    XCTAssertEqual(window.add(sample)?.reference, -60)
  }

  private func reading(
    _ at: Double, _ state: FilterReading.State = .playback, input: Double = -20,
    after: Double = -40, output: Double? = nil, delay: Int? = 46,
    source: SpeakerSource.Mode = .mac
  ) -> FilterReading {
    FilterReading(
      at: at, requested: .device, source: source, state: state, input: input,
      afterPlayback: after, output: output ?? after, delayMs: delay)
  }

  func testWindowAveragesPowerAtFiveReadingsPerSecond() {
    var window = FilterWindow()
    var results = [FilterReading]()
    for i in 0..<100 {
      let matched = i % 2 == 0
      let tick = reading(
        5 + Double(i) * 0.02, matched ? .playback : .clear, after: matched ? -40 : -20,
        output: matched ? -40 : -30, delay: matched ? 46 : nil)
      if let result = window.add(tick) { results.append(result) }
    }
    XCTAssertTrue((9...10).contains(results.count))
    for (first, second) in zip(results, results.dropFirst()) {
      XCTAssertGreaterThanOrEqual(second.at - first.at, FilterReading.interval)
    }
    for result in results {
      XCTAssertEqual(result.state, .mixed)
      XCTAssertEqual(result.delayMs, 46)
      XCTAssertEqual(result.input!, -20, accuracy: 0.01)
      // Half the sound at -20 dB leaves about -23 dB, not the midpoint of -30.
      XCTAssertEqual(result.afterPlayback!, -23, accuracy: 0.6)
      XCTAssertEqual(result.output!, -32.6, accuracy: 0.6)
      XCTAssertEqual(result.playbackReduction!, 3, accuracy: 0.6)
      XCTAssertTrue(result.isValid)
    }
  }

  func testWindowNeverMixesSourcesOrInventsLevels() throws {
    var window = FilterWindow()
    for i in 0..<9 { XCTAssertNil(window.add(reading(5 + Double(i) * 0.02))) }
    var result: FilterReading?
    for i in 9..<13 {
      let tick = reading(
        5 + Double(i) * 0.02, .clear, input: -30, after: -30, delay: nil, source: .device)
      result = result ?? window.add(tick)
    }
    let switched = try XCTUnwrap(result)
    XCTAssertEqual(switched.source, .device)
    XCTAssertEqual(switched.state, .clear)
    XCTAssertEqual(switched.input!, -30, accuracy: 0.01)
    XCTAssertNil(switched.delayMs)

    window = FilterWindow()
    let missing = FilterReading(at: 8, requested: .device, source: .mac, state: .unavailable)
    XCTAssertNil(window.add(missing))
    var later = missing
    later.at = 8.25
    XCTAssertEqual(window.add(later), later)
    XCTAssertNil(later.playbackReduction)

    var broken = reading(9)
    broken.input = .nan
    XCTAssertFalse(broken.isValid)
    broken = reading(9)
    broken.output = nil
    XCTAssertFalse(broken.isValid)
    window = FilterWindow()
    XCTAssertNil(window.add(broken))
    broken.at = 9.3
    XCTAssertNil(window.add(broken))
  }

  func testReceiverShowsAnAuthorizedAppUntilItStops() throws {
    let directory = try playbackFixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let socket = directory.appendingPathComponent("readings.sock")
    let shown = expectation(description: "Live reading")
    let removed = expectation(description: "Removed on disconnect")
    var live = false
    let receiver = try FilterReadingReceiver(
      socket: socket, authorize: { $0 >= 0 ? "test-app" : nil }
    ) { readings in
      if let reading = readings["test-app"], !live {
        live = true
        XCTAssertEqual(readings.count, 1)
        XCTAssertEqual(reading.requested, .device)
        XCTAssertEqual(reading.source, .mac)
        XCTAssertEqual(reading.state, .playback)
        XCTAssertEqual(reading.playbackReduction ?? 0, 20, accuracy: 0.2)
        shown.fulfill()
      } else if live, readings.isEmpty {
        removed.fulfill()
      }
    }
    let reporter = FilterReporter(socket: socket)
    let time = now
    reporter.record(reading(time - 0.25))
    reporter.record(reading(time))
    wait(for: [shown], timeout: 5)
    reporter.stop()
    wait(for: [removed], timeout: 5)
    receiver.stop()
    XCTAssertFalse(FileManager.default.fileExists(atPath: socket.path))
  }

  func testReceiverRefusesUnknownAppsAndBadReadings() throws {
    let directory = try playbackFixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let time = now
    let valid = try JSONEncoder().encode(reading(time)) + Data([10])
    for (index, allowed) in [false, true].enumerated() {
      let socket = directory.appendingPathComponent("refused-\(index).sock")
      let receiver = try FilterReadingReceiver(
        socket: socket, authorize: { _ in allowed ? "test-app" : nil }
      ) { _ in XCTFail("A refused reading was shown") }
      let fd = try XCTUnwrap(LocalSocket.connect(socket.path))
      defer { Darwin.close(fd) }
      let line = allowed ? Data("{\"input\":-20}\n".utf8) : valid
      _ = line.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
      var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      XCTAssertEqual(poll(&item, 1, 5000), 1)
      var byte: UInt8 = 0
      XCTAssertLessThanOrEqual(recv(fd, &byte, 1, 0), 0)
      receiver.stop()
    }
  }
}
