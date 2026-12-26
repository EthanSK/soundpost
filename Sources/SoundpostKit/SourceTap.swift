import AVFoundation
import CoreAudio
import Foundation
import Synchronization

final class SourceTap {
  let owners: [AudioOwner]
  let name: String
  let bands: Bands
  let levels = Bands()
  private let sound = FirstSound()
  var heard: Bool { sound.heard }
  private(set) var metering = true
  func meter(_ value: Bool) {
    metering = value
    bands.acceptSamples(value)
  }
  private let device = TapDevice()
  private(set) var output: DelayOutput?
  private(set) var reply: ReplyActivity?
  static func muteBehavior(
    _ source: AudioSource, spotifyCheck: Bool, delayMs: Int, boostDb: Int, ducking: Bool = false
  ) throws -> CATapMuteBehavior {
    guard !ducking || source == .music else { throw CaptureError.format }
    guard delayMs > 0 || boostDb > 0 || ducking else { return .unmuted }
    guard boostDb == 0 || (source == .replies && boostDb > 0),
      !spotifyCheck, source == .music || source == .replies
    else { throw CaptureError.format }
    return .mutedWhenTapped
  }
  init(
    _ source: AudioSource, _ selected: [AudioOwner], spotifyCheck: Bool = false, delayMs: Int = 0,
    boostDb: Int = 0, metering: Bool = true, ducking: Bool = false,
    beforeStart: () throws -> Void = {}
  ) throws {
    let mute = try Self.muteBehavior(
      source, spotifyCheck: spotifyCheck, delayMs: delayMs, boostDb: boostDb, ducking: ducking)
    self.owners = selected
    self.name = source.name
    bands = Bands()
    levels.acceptSamples(false)
    func matches() -> Bool {
      let owners = source.owners()
      if spotifyCheck && source == .music {
        return !selected.isEmpty && owners.map(\.id) == selected.map(\.id)
          && owners.map(\.pid) == selected.map(\.pid)
      }
      return !selected.isEmpty && owners.filter(\.running) == selected
        && (source != .replies || selected.count == 1)
    }
    guard matches() else { throw CaptureError.changed }
    if !metering { meter(false) }
    let stream = try mute == .mutedWhenTapped ? PlaybackStream.current() : nil
    let pair = stream?.pair ?? .stereo
    let desc =
      stream?.tap(selected.map(\.id))
      ?? CATapDescription(stereoMixdownOfProcesses: selected.map(\.id))
    desc.isPrivate = true
    desc.muteBehavior = mute
    desc.name =
      (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Soundpost")
      + " " + name
    desc.uuid = UUID()
    do {
      try device.start(desc, channels: pair.count, beforeStart: beforeStart) { rate in
        guard matches() else { throw CaptureError.changed }
        bands.configure(rate: rate)
        levels.configure(rate: rate)
        let activity = source == .replies ? ReplyActivity(rate: rate) : nil
        reply = activity
        if let stream {
          let route = try DelayOutput(
            owners: selected, milliseconds: delayMs, rate: rate, stream: stream, boostDb: boostDb,
            ducking: ducking, reply: activity)
          output = route
          guard matches(), route.stillMatches(selected) else { throw CaptureError.changed }
        }
        let meter = bands
        let shared = levels
        let first = sound
        let delay = output?.buffer
        return { _, input, time, _, _ in
          if let delay {
            delay.capture(input, pair: pair)
          } else if let activity, let (l, r, stride, n) = pair.view(input) {
            activity.measure(l, r, stride: stride, frames: n)
          }
          meter.consume(input, host: time.pointee.mHostTime, pair: pair)
          shared.consume(input, host: time.pointee.mHostTime, pair: pair)
          first.listen(input, pair: pair)
        }
      }
      output?.started()
    } catch {
      close()
      throw error
    }
  }
  func close() {
    device.stop { output?.buffer.fail() }
    output?.close()
    output = nil
    device.close()
  }
  deinit { close() }
  typealias CaptureError = DeviceFailure
}

final class FirstSound: @unchecked Sendable {
  private let found = Atomic<Bool>(false)
  var heard: Bool { found.load(ordering: .acquiring) }
  func listen(_ input: UnsafePointer<AudioBufferList>, pair: StereoPair = .stereo) {
    guard !found.load(ordering: .relaxed), let (l, r, stride, n) = pair.view(input) else { return }
    for i in 0..<n where abs(l[i * stride]) > 0.0001 || abs(r[i * stride]) > 0.0001 {
      found.store(true, ordering: .releasing)
      return
    }
  }
}

final class Bands: @unchecked Sendable {
  private var bass = SIMD2<Double>.zero, body = SIMD2<Double>.zero
  private var low = 0.0, high = 0.0
  private var sum = SIMD3<Double>.zero, frames = 0, stamp: UInt64 = 0
  private let lock = NSLock()
  private var accepting = true
  func acceptSamples(_ value: Bool) {
    lock.lock()
    defer { lock.unlock() }
    accepting = value
    bass = .zero
    body = .zero
    sum = .zero
    frames = 0
    stamp = 0
  }
  func configure(rate: Double) {
    low = 1 - exp(-2 * .pi * 165 / rate)
    high = 1 - exp(-2 * .pi * 2600 / rate)
  }
  func consume(_ input: UnsafePointer<AudioBufferList>, host: UInt64, pair: StereoPair = .stereo) {
    guard lock.try() else { return }
    defer { lock.unlock() }
    guard accepting else { return }
    guard let (a, b, stride, n) = pair.view(input) else { return }
    var energy = SIMD3<Double>.zero
    for i in 0..<n {
      let x = SIMD2(Double(a[i * stride]), Double(b[i * stride]))
      guard x.x.isFinite && x.y.isFinite else { continue }
      bass += (x - bass) * low
      body += (x - body) * high
      let m = body - bass
      let t = x - body
      energy += SIMD3((bass * bass).sum(), (m * m).sum(), (t * t).sum())
    }
    sum += energy
    frames += n
    stamp = host
  }
  func take() -> [Double]? {
    lock.lock()
    let e = sum
    let count = frames
    let host = stamp
    sum = .zero
    frames = 0
    lock.unlock()
    guard count > 0 else { return nil }
    let age =
      (Double(AudioGetCurrentHostTime()) - Double(host))
      * Double(AudioConvertHostTimeToNanos(1_000_000)) / 1e12
    guard age.isFinite, age >= -100, age < 500 else { return nil }
    return [
      sqrt(e.x / Double(2 * count)), sqrt(e.y / Double(2 * count)), sqrt(e.z / Double(2 * count)),
      max(0, age),
    ]
  }
}
