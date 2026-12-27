import Darwin
import Foundation
import XCTest

@_spi(SoundpostHost) @testable import SoundpostClient

/// Synthetic samples and temporary sockets only. No device is opened.
final class SpeakerReferenceTests: XCTestCase {
  private var now: Double { ProcessInfo.processInfo.systemUptime }

  private func packet(
    _ samples: [Float], rate: Double = 48000, time: Double, frames: Int? = nil,
    magic: String = "SPR1"
  ) -> Data {
    var data = Data(magic.utf8)
    func add<Value: FixedWidthInteger>(_ value: Value) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    add(UInt32(frames ?? samples.count / 2))
    add(rate.bitPattern)
    add(time.bitPattern)
    for sample in samples { add(sample.bitPattern) }
    return data
  }

  private func feed(
    _ stream: SpeakerReferenceStream, _ data: Data, now: Double,
    _ receive: (SpeakerReferenceBlock) -> Void = { _ in }
  ) -> Bool {
    data.withUnsafeBytes { stream.append($0, now: now, receive: receive) }
  }

  func testStreamKeepsStereoOrderAcrossUnevenReads() {
    var samples = [Float]()
    for i in 0..<960 { samples += [Float(i) / 1000, -Float(i) / 2000] }
    var wire = packet(Array(samples[..<960]), time: 9.99)
    wire.append(packet(Array(samples[960...]), time: 10))
    for size in [1, 23, 1000, wire.count] {
      let stream = SpeakerReferenceStream()
      var received = [Float]()
      var times = [Double]()
      for start in stride(from: 0, to: wire.count, by: size) {
        let part = Data(wire[start..<min(wire.count, start + size)])
        let valid = feed(stream, part, now: 10) { block in
          times.append(block.time)
          for i in 0..<block.frames {
            received.append(block.left[i * block.stride])
            received.append(block.right[i * block.stride])
          }
        }
        XCTAssertTrue(valid)
      }
      XCTAssertEqual(received, samples)
      XCTAssertEqual(times, [9.99, 10])
    }
  }

  func testStreamRejectsMalformedBlocks() {
    let quiet = [Float](repeating: 0, count: 960)
    var broken = quiet
    broken[100] = .nan
    var loud = quiet
    loud[100] = 20
    let blocks: [Data] = [
      packet(quiet, time: 10, magic: "RIFF"),
      packet([], time: 10),
      packet(quiet, time: 10, frames: 4097),
      packet(quiet, rate: 7999, time: 10),
      packet(quiet, rate: .nan, time: 10),
      packet([Float](repeating: 0, count: 1700), rate: 8000, time: 10),
      packet(quiet, time: .nan),
      packet(quiet, time: 10.1),
      packet(broken, time: 10),
      packet(loud, time: 10),
    ]
    for (index, block) in blocks.enumerated() {
      let valid = feed(SpeakerReferenceStream(), block, now: 10) { _ in
        XCTFail("Block \(index) reached the comparison")
      }
      XCTAssertFalse(valid, "Block \(index)")
    }
    let stream = SpeakerReferenceStream()
    XCTAssertTrue(feed(stream, packet(quiet, time: 10), now: 10))
    XCTAssertFalse(feed(stream, packet(quiet, time: 10), now: 10.01))
  }

  func testStreamSkipsOldSoundAndStopsAFlood() {
    let quiet = [Float](repeating: 0, count: 960)
    var received = 0
    let late = SpeakerReferenceStream()
    XCTAssertTrue(feed(late, packet(quiet, time: 9), now: 10) { _ in received += 1 })
    XCTAssertEqual(received, 0)
    XCTAssertTrue(feed(late, packet(quiet, time: 10), now: 10) { _ in received += 1 })
    XCTAssertEqual(received, 1)

    // A clock that runs 1% fast must stay connected.
    let steady = SpeakerReferenceStream()
    for i in 1...3000 {
      let time = Double(i) * 0.0099
      guard feed(steady, packet(quiet, time: time), now: time) else {
        return XCTFail("Disconnected after \(i) live blocks")
      }
    }

    let flood = SpeakerReferenceStream()
    var accepted = 0
    while accepted < 500,
      feed(flood, packet(quiet, time: 9.9 + Double(accepted) * 1e-6), now: 10)
    { accepted += 1 }
    XCTAssertTrue((95...101).contains(accepted), "Accepted \(accepted) blocks at once")
  }

  func testExternalConnectionDeliversAndReportsItsEnd() throws {
    let directory = try playbackFixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let socket = directory.appendingPathComponent("reference.sock")
    var source = SpeakerSource()
    XCTAssertThrowsError(try SpeakerReferenceInput(source, socket: socket) { _ in }) {
      XCTAssertEqual($0 as? SpeakerReferenceInput.Fault, .notSelected)
    }
    source.mode = .external
    XCTAssertThrowsError(try SpeakerReferenceInput(source, socket: socket) { _ in }) {
      XCTAssertEqual($0 as? SpeakerReferenceInput.Fault, .missing)
    }
    let listener = try XCTUnwrap(LocalSocket.listen(socket.path))
    defer { Darwin.close(listener) }
    let arrived = expectation(description: "Stereo samples")
    let input = try SpeakerReferenceInput(source, socket: socket) { block in
      if block.frames == 480, block.left[0] == 0.25, block.right[0] == -0.5 {
        arrived.fulfill()
      }
    }
    let peer = try XCTUnwrap(LocalSocket.accept(listener))
    var samples = [Float]()
    for _ in 0..<480 { samples += [0.25, -0.5] }
    let data = packet(samples, time: now)
    let sent = data.withUnsafeBytes { Darwin.send(peer, $0.baseAddress, $0.count, 0) }
    XCTAssertEqual(sent, data.count)
    wait(for: [arrived], timeout: 5)
    XCTAssertFalse(input.failed)
    Darwin.close(peer)
    let deadline = now + 5
    while !input.failed, now < deadline { usleep(10_000) }
    XCTAssertTrue(input.failed)
    input.close()
  }

  func testSocketsRefuseASharedFolder() throws {
    let directory = try playbackFixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("private.sock").path
    let listener = try XCTUnwrap(LocalSocket.listen(path))
    defer { Darwin.close(listener) }
    var info = stat()
    XCTAssertEqual(lstat(path, &info), 0)
    XCTAssertEqual(info.st_mode & 0o777, 0o600)
    XCTAssertEqual(chmod(directory.path, 0o777), 0)
    XCTAssertNil(LocalSocket.connect(path))
    XCTAssertNil(LocalSocket.listen(directory.appendingPathComponent("other.sock").path))
  }

  func testFallbackIgnoresShortGapsAndReturns() {
    var route = SpeakerSourceFallback(.external)
    XCTAssertFalse(route.update(ready: false, failed: false, at: 1))
    XCTAssertFalse(route.update(ready: false, failed: false, at: 1.4))
    XCTAssertFalse(route.update(ready: true, failed: false, at: 1.45))
    XCTAssertFalse(route.update(ready: false, failed: false, at: 2))
    XCTAssertEqual(route.active, .external)
    XCTAssertTrue(route.update(ready: false, failed: false, at: 2.5))
    XCTAssertEqual(route.active, .mac)
    XCTAssertFalse(route.update(ready: true, failed: false, at: 3))
    XCTAssertFalse(route.update(ready: false, failed: false, at: 3.2))
    XCTAssertFalse(route.update(ready: true, failed: false, at: 4))
    XCTAssertFalse(route.update(ready: true, failed: false, at: 4.4))
    XCTAssertTrue(route.update(ready: true, failed: false, at: 4.6))
    XCTAssertEqual(route.active, .external)
    // A changed device must stop at once, even if its last samples look fresh.
    XCTAssertTrue(route.update(ready: true, failed: true, at: 4.7))
    XCTAssertEqual(route.active, .mac)
    XCTAssertFalse(route.update(ready: false, failed: true, at: 9))
    XCTAssertEqual(route.active, .mac)

    var normal = SpeakerSourceFallback()
    XCTAssertFalse(normal.update(ready: false, failed: true, at: 1))
    XCTAssertEqual(normal.active, .mac)
  }

  func testSettingsDefaultToMacAndRejectUnfinishedDevices() throws {
    let name = "soundpost.speaker-test." + UUID().uuidString
    let user = UserDefaults.standard
    defer { user.removePersistentDomain(forName: name) }
    XCTAssertEqual(SpeakerSource().mode, .mac)
    XCTAssertEqual(SpeakerSource.load(from: name), SpeakerSource())

    func saved(_ source: SpeakerSource) throws -> SpeakerSource {
      user.setPersistentDomain(
        [SpeakerSource.key: try JSONEncoder().encode(source)], forName: name)
      return SpeakerSource.load(from: name)
    }
    var source = SpeakerSource()
    source.mode = .device
    source.deviceUID = "test-interface"
    source.left = 4
    source.right = 5
    source.channelNames = ["Return 1", "Return 2"]
    XCTAssertEqual(try saved(source), source)
    source.mode = .mac
    XCTAssertEqual(try saved(source), source)
    source.mode = .device

    var same = source
    same.right = same.left
    var unnamed = source
    unnamed.channelNames = ["Return 1"]
    var missing = source
    missing.deviceUID = ""
    var negative = source
    negative.left = -1
    for invalid in [same, unnamed, missing, negative] {
      XCTAssertFalse(invalid.isValid)
      XCTAssertEqual(try saved(invalid), SpeakerSource())
      XCTAssertThrowsError(try SpeakerReferenceInput(invalid) { _ in })
    }
    user.setPersistentDomain([SpeakerSource.key: Data("{}".utf8)], forName: name)
    XCTAssertEqual(SpeakerSource.load(from: name), SpeakerSource())
    XCTAssertEqual(SpeakerSource.inputChannelNames(deviceUID: UUID().uuidString), [])
  }

  func testExampleScriptSendsLiveStereo() throws {
    let python = "/usr/bin/python3"
    guard FileManager.default.isExecutableFile(atPath: python) else {
      throw XCTSkip("Python is not installed")
    }
    let directory = try playbackFixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let socket = directory.appendingPathComponent("script.sock")
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: python)
    process.arguments = [
      root.appendingPathComponent("Integration/speaker-reference.py").path,
      "--socket", socket.path,
    ]
    let pipe = Pipe()
    let writer = pipe.fileHandleForWriting
    XCTAssertEqual(fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1), 0)
    process.standardInput = pipe
    try process.run()
    defer { if process.isRunning { process.terminate() } }

    let arrived = expectation(description: "Samples from the script")
    arrived.assertForOverFulfill = false
    var source = SpeakerSource()
    source.mode = .external
    var opened: SpeakerReferenceInput?
    let deadline = now + 10
    while opened == nil, process.isRunning, now < deadline {
      opened = try? SpeakerReferenceInput(source, socket: socket) { block in
        if block.rate == 48000, block.left[0] == 0.25, block.right[0] == -0.5 {
          arrived.fulfill()
        }
      }
      if opened == nil { usleep(10_000) }
    }
    let input = try XCTUnwrap(opened, "The script did not start listening")
    var samples = [Float]()
    for _ in 0..<480 { samples += [0.25, -0.5] }
    let sound = samples.withUnsafeBytes { Data($0) }
    for _ in 0..<20 {
      try writer.write(contentsOf: sound)
      usleep(10_000)
    }
    wait(for: [arrived], timeout: 5)
    XCTAssertFalse(input.failed)
    input.close()
    try writer.close()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: socket.path))
  }
}
