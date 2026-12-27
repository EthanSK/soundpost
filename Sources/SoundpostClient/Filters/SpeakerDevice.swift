import AVFoundation
import AudioToolbox
import CoreAudio
import Synchronization

extension SpeakerSource {
  /// The name of every input channel, in order, with "" for an unnamed one.
  /// Save the selected pair unchanged in `channelNames`. Reading names does not
  /// open the device. The result is empty if it is missing or has no inputs.
  public static func inputChannelNames(deviceUID: String) -> [String] {
    guard let device = SpeakerHAL.device(deviceUID) else { return [] }
    return (0..<SpeakerHAL.inputChannels(device)).map { SpeakerHAL.channelName(device, $0) }
  }
}

/// Records two channels of one input device through a private audio unit. It
/// does not change the device's format, the default device or any routing.
final class SpeakerDevice {
  typealias Fault = SpeakerReferenceInput.Fault
  private let source: SpeakerSource
  private let device: AudioObjectID
  private let rate: Double
  private let input: Input
  private let queue = DispatchQueue(label: "dev.soundpost.speaker-device", qos: .utility)
  private var unit: AudioUnit?
  private var listener: Int?
  var failed: Bool { input.stopped.load(ordering: .relaxed) }

  init(_ source: SpeakerSource, receive: @escaping (SpeakerReferenceBlock) -> Void) throws {
    // The app must already have access for its own microphone. Never prompt here.
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
      throw Fault.permission
    }
    guard let device = SpeakerHAL.device(source.deviceUID) else { throw Fault.missing }
    let rate = SpeakerHAL.rate(device)
    guard (8000.0...384000.0).contains(rate) else { throw Fault.changed }
    self.source = source
    self.device = device
    self.rate = rate
    input = Input(rate: rate, receive: receive)
    do { try open() } catch {
      close()
      throw error
    }
  }
  deinit { close() }

  /// Interfaces can renumber their channels after a rate, firmware or routing
  /// change. The wrong pair could be a microphone, so require the same names.
  private var matches: Bool {
    guard SpeakerHAL.device(source.deviceUID) == device, SpeakerHAL.rate(device) == rate,
      max(source.left, source.right) < SpeakerHAL.inputChannels(device)
    else { return false }
    let names = [source.left, source.right].map { SpeakerHAL.channelName(device, $0) }
    return names == source.channelNames
  }

  private func open() throws {
    // Listen before the first check, so a change cannot fall between them.
    listener = SpeakerListeners.add(device, channels: [source.left, source.right]) {
      [weak self] in
      guard let self else { return }
      self.queue.async { [weak self] in self?.verify() }
    }
    guard matches else { throw Fault.changed }

    var search = AudioComponentDescription(
      componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
      componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0,
      componentFlagsMask: 0)
    guard let component = AudioComponentFindNext(nil, &search) else { throw Fault.missing }
    var created: AudioUnit?
    try check(AudioComponentInstanceNew(component, &created))
    guard let unit = created else { throw Fault.missing }
    self.unit = unit

    // Element 1 is the input. Turn off element 0 so this can never play sound.
    try set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
    try set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0))
    try set(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device)
    let hardware = try get(
      unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
      AudioStreamBasicDescription())
    guard hardware.mSampleRate == rate,
      Int(hardware.mChannelsPerFrame) > max(source.left, source.right)
    else { throw Fault.changed }
    let stereo = AudioStreamBasicDescription(
      mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8,
      mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32,
      mReserved: 0)
    // Only the mapped pair leaves the audio unit. Other inputs never reach us.
    let map = ChannelMap(left: Int32(source.left), right: Int32(source.right))
    try set(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, stereo)
    try set(unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1, map)
    try set(
      unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
      UInt32(Input.frameLimit))
    try set(
      unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
      AURenderCallbackStruct(
        inputProc: speakerDeviceCallback,
        inputProcRefCon: Unmanaged.passUnretained(input).toOpaque()))
    try check(AudioUnitInitialize(unit))

    // Initialising can adjust settings. Confirm what will actually be recorded.
    let selected = try get(
      unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, AudioObjectID(0))
    let format = try get(
      unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
      AudioStreamBasicDescription())
    let mapped = try get(
      unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1,
      ChannelMap(left: -1, right: -1))
    guard selected == device, mapped == map, format.mSampleRate == rate,
      format.mFormatID == stereo.mFormatID, format.mFormatFlags == stereo.mFormatFlags,
      format.mBytesPerFrame == 8, format.mChannelsPerFrame == 2, matches
    else { throw Fault.changed }
    input.unit = unit
    try check(AudioOutputUnitStart(unit))
  }

  private func verify() {
    if !matches { input.stopped.store(true, ordering: .relaxed) }
  }

  func close() {
    input.stopped.store(true, ordering: .relaxed)
    if let listener { SpeakerListeners.remove(listener) }
    listener = nil
    guard let unit else { return }
    AudioOutputUnitStop(unit)
    AudioUnitUninitialize(unit)
    AudioComponentInstanceDispose(unit)
    input.unit = nil
    self.unit = nil
  }

  private struct ChannelMap: Equatable { var left: Int32, right: Int32 }

  private func check(_ status: OSStatus) throws {
    if status != noErr { throw Fault.audio(status) }
  }
  private func set<Value>(
    _ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
    _ element: AudioUnitElement, _ value: Value
  ) throws {
    let status = withUnsafePointer(to: value) {
      AudioUnitSetProperty(
        unit, property, scope, element, $0, UInt32(MemoryLayout<Value>.size))
    }
    try check(status)
  }
  private func get<Value>(
    _ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
    _ element: AudioUnitElement, _ initial: Value
  ) throws -> Value {
    var value = initial
    var size = UInt32(MemoryLayout<Value>.size)
    let status = withUnsafeMutablePointer(to: &value) {
      AudioUnitGetProperty(unit, property, scope, element, $0, &size)
    }
    try check(status)
    guard size == UInt32(MemoryLayout<Value>.size) else { throw Fault.changed }
    return value
  }

  /// State for the real-time callback. Preallocated and free of locks.
  fileprivate final class Input {
    static let frameLimit = 8192
    let rate: Double
    let stopped = Atomic<Bool>(false)
    var unit: AudioUnit?
    private var errors = 0
    private let samples: UnsafeMutablePointer<Float>
    private let receive: (SpeakerReferenceBlock) -> Void

    init(rate: Double, receive: @escaping (SpeakerReferenceBlock) -> Void) {
      self.rate = rate
      self.receive = receive
      samples = .allocate(capacity: Self.frameLimit * 2)
      samples.initialize(repeating: 0, count: Self.frameLimit * 2)
    }
    deinit { samples.deallocate() }

    func render(
      _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
      _ timestamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32
    ) -> OSStatus {
      guard !stopped.load(ordering: .relaxed), let unit, frames > 0 else { return noErr }
      guard Int(frames) <= Self.frameLimit else {
        stopped.store(true, ordering: .relaxed)
        return kAudioUnitErr_TooManyFramesToProcess
      }
      var list = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: frames * 8, mData: samples))
      let status = AudioUnitRender(unit, flags, timestamp, bus, frames, &list)
      guard status == noErr else {
        // One can fail as a device settles. Repeated errors need a new unit.
        errors += 1
        if errors > 3 { stopped.store(true, ordering: .relaxed) }
        return status
      }
      errors = 0
      let time = Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
      receive(
        SpeakerReferenceBlock(
          left: UnsafePointer(samples), right: UnsafePointer(samples + 1), stride: 2,
          frames: Int(frames), rate: rate, time: time))
      return noErr
    }
  }
}

private let speakerDeviceCallback: AURenderCallback = { context, flags, time, bus, frames, _ in
  Unmanaged<SpeakerDevice.Input>.fromOpaque(context).takeUnretainedValue()
    .render(flags, time, bus, frames)
}

/// Device facts from Core Audio. Nothing here starts capture.
enum SpeakerHAL {
  static func address(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
  ) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
  }

  static func device(_ uid: String) -> AudioObjectID? {
    guard !uid.isEmpty else { return nil }
    var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
    let name = uid as CFString
    var id = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = withUnsafePointer(to: name) {
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &property, UInt32(MemoryLayout<CFString>.size),
        $0, &size, &id)
    }
    guard status == noErr, id != AudioObjectID(kAudioObjectUnknown),
      text(id, address(kAudioDevicePropertyDeviceUID)) == uid
    else { return nil }
    return id
  }

  static func rate(_ device: AudioObjectID) -> Double {
    var property = address(kAudioDevicePropertyNominalSampleRate)
    var value = 0.0
    var size = UInt32(MemoryLayout<Double>.size)
    let status = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value)
    return status == noErr && value.isFinite ? value : 0
  }

  static func inputChannels(_ device: AudioObjectID) -> Int {
    var property = address(
      kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size) == noErr,
      (4...65536).contains(size)
    else { return 0 }
    let bytes = UnsafeMutableRawPointer.allocate(
      byteCount: max(Int(size), MemoryLayout<AudioBufferList>.size),
      alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { bytes.deallocate() }
    guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, bytes) == noErr else {
      return 0
    }
    let list = UnsafeMutableAudioBufferListPointer(
      bytes.assumingMemoryBound(to: AudioBufferList.self))
    return min(256, list.reduce(0) { $0 + Int($1.mNumberChannels) })
  }

  /// `channel` starts at zero. Core Audio numbers its elements from one.
  static func channelName(_ device: AudioObjectID, _ channel: Int) -> String {
    text(
      device,
      address(
        kAudioObjectPropertyElementName, kAudioObjectPropertyScopeInput, UInt32(channel + 1)))
      ?? ""
  }

  private static func text(_ object: AudioObjectID, _ selected: AudioObjectPropertyAddress)
    -> String?
  {
    var property = selected
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout.size(ofValue: value))
    guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr else {
      return nil
    }
    return value.map { $0.takeRetainedValue() as String }
  }
}

/// Core Audio can still be calling a listener while it is removed. It receives
/// only a number, so a late call finds no entry instead of a released object.
private enum SpeakerListeners {
  private struct Entry {
    let device: AudioObjectID
    let addresses: [AudioObjectPropertyAddress]
    let changed: () -> Void
  }
  private static let lock = NSLock()
  private static var entries = [Int: Entry]()
  private static var next = 1

  private static let callback: AudioObjectPropertyListenerProc = { _, _, _, context in
    SpeakerListeners.notify(Int(bitPattern: context))
    return noErr
  }

  static func add(
    _ device: AudioObjectID, channels: [Int], changed: @escaping () -> Void
  ) -> Int {
    let input = kAudioObjectPropertyScopeInput
    var addresses = [
      SpeakerHAL.address(kAudioDevicePropertyDeviceIsAlive),
      SpeakerHAL.address(kAudioDevicePropertyNominalSampleRate),
      SpeakerHAL.address(kAudioDevicePropertyStreamConfiguration, input),
    ]
    for channel in channels {
      addresses.append(
        SpeakerHAL.address(kAudioObjectPropertyElementName, input, UInt32(channel + 1)))
    }
    lock.lock()
    let id = next
    next += 1
    entries[id] = Entry(device: device, addresses: addresses, changed: changed)
    lock.unlock()
    for var address in addresses {
      AudioObjectAddPropertyListener(
        device, &address, callback, UnsafeMutableRawPointer(bitPattern: id))
    }
    return id
  }

  static func remove(_ id: Int) {
    lock.lock()
    let entry = entries.removeValue(forKey: id)
    lock.unlock()
    guard let entry else { return }
    for var address in entry.addresses {
      AudioObjectRemovePropertyListener(
        entry.device, &address, callback, UnsafeMutableRawPointer(bitPattern: id))
    }
  }

  private static func notify(_ id: Int) {
    lock.lock()
    let changed = entries[id]?.changed
    lock.unlock()
    changed?()
  }
}
