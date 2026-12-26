import AVFoundation
import CoreAudio
import Foundation

enum DeviceFailure: Error {
  case format, changed
  case hal(OSStatus)
}
struct StereoPair: Equatable, Sendable {
  let count: Int, left: Int, right: Int
  static let stereo = try! StereoPair(2, [1, 2])
  init(_ count: Int, _ preferred: [UInt32]) throws {
    guard count >= 2, preferred.count == 2, preferred[0] != preferred[1],
      preferred.allSatisfy({ $0 > 0 && $0 <= count })
    else { throw DeviceFailure.format }
    self.count = count
    left = Int(preferred[0]) - 1
    right = Int(preferred[1]) - 1
  }
  func view(_ input: UnsafePointer<AudioBufferList>) -> (
    l: UnsafePointer<Float>, r: UnsafePointer<Float>, stride: Int, n: Int
  )? {
    let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    guard list.count == 1 || list.count == count else { return nil }
    let interleaved = list.count == 1
    let stride = interleaved ? count : 1
    let a = list[interleaved ? 0 : left]
    let b = list[interleaved ? 0 : right]
    let bytes = Int(a.mDataByteSize)
    guard a.mNumberChannels == stride, b.mNumberChannels == stride, bytes > 0,
      b.mDataByteSize == bytes,
      bytes % (4 * stride) == 0, let l = a.mData, let r = b.mData
    else { return nil }
    return (
      UnsafePointer(l.assumingMemoryBound(to: Float.self)) + (interleaved ? left : 0),
      UnsafePointer(r.assumingMemoryBound(to: Float.self)) + (interleaved ? right : 0), stride,
      bytes / (4 * stride)
    )
  }
}

final class TapDevice {

  private var tap: AudioObjectID = 0, aggregate: AudioObjectID = 0
  private var io: AudioDeviceIOProcID?
  func start(
    _ desc: CATapDescription, channels: Int, beforeStart: () throws -> Void = {},
    prepare: (Double) throws -> AudioDeviceIOBlock
  ) throws {
    try check(AudioHardwareCreateProcessTap(desc, &tap))
    do {
      var format = AudioStreamBasicDescription()
      var addr = AudioObjectPropertyAddress(
        mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
      var size = UInt32(MemoryLayout.size(ofValue: format))
      try check(AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &format))
      guard format.mFormatID == kAudioFormatLinearPCM,
        format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
        format.mBitsPerChannel == 32, format.mSampleRate >= 16000,
        Int(format.mChannelsPerFrame) == channels
      else { throw DeviceFailure.format }
      let config: [String: Any] = [
        kAudioAggregateDeviceNameKey: desc.name, kAudioAggregateDeviceUIDKey: UUID().uuidString,
        kAudioAggregateDeviceIsPrivateKey: 1, kAudioAggregateDeviceTapAutoStartKey: 1,
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString]],
      ]
      try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate))
      guard aggregate != 0, tapMatches(aggregate, desc.uuid) else { throw DeviceFailure.changed }
      let callback = try prepare(format.mSampleRate)
      try check(AudioDeviceCreateIOProcIDWithBlock(&io, aggregate, nil, callback))
      try beforeStart()
      try check(AudioDeviceStart(aggregate, io))
    } catch {
      stop()
      throw error
    }
  }
  func stop(released: () -> Void = {}) {
    if let io {
      AudioDeviceStop(aggregate, io)
      released()
      AudioDeviceDestroyIOProcID(aggregate, io)
      self.io = nil
    }
  }
  func close() {
    stop()
    if aggregate != 0 {
      AudioHardwareDestroyAggregateDevice(aggregate)
      aggregate = 0
    }
    if tap != 0 {
      AudioHardwareDestroyProcessTap(tap)
      tap = 0
    }
  }
  deinit { close() }
  private func tapMatches(_ device: AudioObjectID, _ id: UUID) -> Bool {
    var key = AudioObjectPropertyAddress(
      mSelector: kAudioAggregateDevicePropertyTapList, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: 0)
    var values: Unmanaged<CFArray>?
    var size = UInt32(MemoryLayout.size(ofValue: values))
    guard AudioObjectGetPropertyData(device, &key, 0, nil, &size, &values) == noErr,
      let identifiers = values?.takeRetainedValue() as? [String], identifiers.count == 1
    else { return false }
    return UUID(uuidString: identifiers[0]) == id
  }
  private func check(_ status: OSStatus) throws {
    if status != noErr { throw DeviceFailure.hal(status) }
  }
}
