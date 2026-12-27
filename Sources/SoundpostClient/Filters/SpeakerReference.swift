import CoreAudio
import Darwin
import Foundation
import Synchronization

/// Stereo playback samples. The pointers are valid only during the callback.
public struct SpeakerReferenceBlock {
  public let left: UnsafePointer<Float>
  public let right: UnsafePointer<Float>
  /// Distance between consecutive samples of one channel.
  public let stride: Int
  public let frames: Int
  public let rate: Double
  /// `ProcessInfo.processInfo.systemUptime` for the last frame.
  public let time: Double
}

/// Opens the loopback or script chosen in Soundpost, inside the app that
/// already owns the microphone. Open it only while that app is filtering.
/// Samples stay in memory. It never asks for permission or runs a script.
///
/// ```swift
/// let input = try SpeakerReferenceInput(.current) { block in
///   // Copy the samples to your comparison window. This can be an audio thread.
/// }
/// ```
///
/// Pair it with `SpeakerSourceFallback` to return to Mac playback when needed.
public final class SpeakerReferenceInput {
  public enum Fault: Error, Equatable {
    /// `mac` is selected, so there is nothing to open.
    case notSelected
    /// The app does not already have microphone access.
    case permission
    /// The device or the script is not available.
    case missing
    /// The device no longer matches the saved channels.
    case changed
    case audio(OSStatus)
  }
  private let device: SpeakerDevice?
  private let link: SpeakerReferenceLink?

  /// Core Audio calls `receive` on its real-time thread. Do not block, allocate
  /// or call `close()` there.
  public init(
    _ source: SpeakerSource, socket: URL = SpeakerSource.socket,
    receive: @escaping (SpeakerReferenceBlock) -> Void
  ) throws {
    guard source.isValid else { throw Fault.changed }
    switch source.mode {
    case .mac: throw Fault.notSelected
    case .device:
      device = try SpeakerDevice(source, receive: receive)
      link = nil
    case .external:
      device = nil
      link = try SpeakerReferenceLink(socket.path, receive: receive)
    }
  }

  /// True after the device changes or the script disconnects or sends bad data.
  /// It does not recover. Close it, then open another.
  public var failed: Bool { device?.failed ?? link?.failed ?? true }

  /// No callback runs after this returns.
  public func close() {
    device?.close()
    link?.close()
  }
  deinit { close() }
}

/// Decides when to compare Mac playback instead of the selected source.
/// Reset the comparison on every switch. Each source has its own delay.
public struct SpeakerSourceFallback: Sendable {
  /// Samples must stop, or return, for this long. One late block is not enough.
  public static let settle = 0.5
  public let requested: SpeakerSource.Mode
  public private(set) var active: SpeakerSource.Mode
  private var since: Double?

  public init(_ requested: SpeakerSource.Mode = .mac) {
    self.requested = requested
    active = requested
  }

  /// - Parameters:
  ///   - ready: The selected source has a fresh, complete window.
  ///   - failed: It could not open, or its input reports `failed`.
  /// - Returns: True when `active` changed.
  public mutating func update(ready: Bool, failed: Bool, at now: Double) -> Bool {
    guard requested != .mac else { return false }
    let selected = active == requested
    if failed {
      since = nil
      active = .mac
      return selected
    }
    guard ready != selected else {
      since = nil
      return false
    }
    guard let began = since, now >= began else {
      since = now
      return false
    }
    guard now - began >= Self.settle else { return false }
    since = nil
    active = selected ? .mac : requested
    return true
  }
}

/// Reads blocks from a script or app that listens on a private socket. This end
/// never writes, so the connection cannot carry microphone data.
final class SpeakerReferenceLink: @unchecked Sendable {
  private let queue = DispatchQueue(label: "dev.soundpost.speaker-reference", qos: .userInitiated)
  private let source: DispatchSourceRead
  private let broken = Atomic<Bool>(false)
  private let stream = SpeakerReferenceStream()
  private var bytes = [UInt8](repeating: 0, count: 65536)
  var failed: Bool { broken.load(ordering: .relaxed) }

  init(_ path: String, receive: @escaping (SpeakerReferenceBlock) -> Void) throws {
    guard let fd = LocalSocket.connect(path) else { throw SpeakerReferenceInput.Fault.missing }
    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setCancelHandler { Darwin.close(fd) }
    source.setEventHandler { [weak self] in self?.read(fd, receive) }
    source.resume()
  }
  deinit { source.cancel() }

  func close() {
    broken.store(true, ordering: .relaxed)
    source.cancel()
    // Wait for a block that is already being copied.
    queue.sync {}
  }

  private func read(_ fd: Int32, _ receive: (SpeakerReferenceBlock) -> Void) {
    guard !failed else { return }
    let count = bytes.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
    if count < 0, errno == EAGAIN || errno == EINTR { return }
    let valid =
      count > 0
      && bytes.withUnsafeBytes {
        stream.append(
          UnsafeRawBufferPointer(rebasing: $0[..<count]),
          now: ProcessInfo.processInfo.systemUptime, receive: receive)
      }
    guard !valid else { return }
    broken.store(true, ordering: .relaxed)
    source.cancel()
  }
}

/// The script format. Send continuous blocks of about 10 ms, including silence.
/// All values are little-endian:
///
/// - 4 bytes: `SPR1`
/// - UInt32: frames in this block, from 1 to 4096 and at most 100 ms
/// - Float64: sample rate, from 8000 to 384000
/// - Float64: `CLOCK_UPTIME_RAW` in seconds when the last frame played
/// - Float32 pairs: left and right for each frame, finite and within ±16
///
/// See `Integration/speaker-reference.py` for a complete sender.
final class SpeakerReferenceStream {
  static let headerSize = 24
  static let frameLimit = 4096
  static let magic = Array("SPR1".utf8)
  private var held = [UInt8]()
  private var samples = [Float](repeating: 0, count: SpeakerReferenceStream.frameLimit * 2)
  private var last = -Double.infinity
  private var allowance = 1.0
  private var checked: Double?

  /// Returns false if the sender broke the format. Then disconnect.
  func append(
    _ bytes: UnsafeRawBufferPointer, now: Double, receive: (SpeakerReferenceBlock) -> Void
  ) -> Bool {
    held.append(contentsOf: bytes)
    var offset = 0
    defer { held.removeFirst(offset) }
    while held.count - offset >= Self.headerSize {
      let start = offset
      let marked = held[start..<(start + 4)].elementsEqual(Self.magic)
      let frames = Int(UInt32(littleEndian: load(start + 4)))
      let rate = Double(bitPattern: UInt64(littleEndian: load(start + 8)))
      let time = Double(bitPattern: UInt64(littleEndian: load(start + 16)))
      guard marked, (1...Self.frameLimit).contains(frames), (8000.0...384000).contains(rate),
        Double(frames) / rate <= 0.1, time.isFinite, time > last, time <= now + 0.02
      else { return false }
      let size = Self.headerSize + frames * 8
      guard held.count - start >= size else { return true }
      offset += size
      // Live sound cannot outrun the clock. Allow a short burst and clock
      // drift, then stop a sender that would keep this queue busy.
      if let checked { allowance = min(1, allowance + 1.25 * max(0, now - checked)) }
      checked = now
      allowance -= Double(frames) / rate
      guard allowance >= 0, copy(frames * 2, from: start + Self.headerSize) else { return false }
      last = time
      // A paused app can wake to old blocks. Skip them without disconnecting.
      guard now - time <= 0.5 else { continue }
      samples.withUnsafeBufferPointer { pointer in
        guard let first = pointer.baseAddress else { return }
        receive(
          SpeakerReferenceBlock(
            left: first, right: first + 1, stride: 2, frames: frames, rate: rate,
            time: min(time, now)))
      }
    }
    return true
  }

  private func load<Value: FixedWidthInteger & BitwiseCopyable>(_ offset: Int) -> Value {
    held.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Value.self) }
  }

  private func copy(_ count: Int, from offset: Int) -> Bool {
    held.withUnsafeBytes { bytes in
      for i in 0..<count {
        let bits = bytes.loadUnaligned(fromByteOffset: offset + i * 4, as: UInt32.self)
        let sample = Float(bitPattern: UInt32(littleEndian: bits))
        guard sample.isFinite, abs(sample) < 16 else { return false }
        samples[i] = sample
      }
      return true
    }
  }
}
