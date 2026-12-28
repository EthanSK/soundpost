import CoreAudio
@_spi(SoundpostHost) import SoundpostClient
import SoundpostKit
import SwiftUI

// Ethan calls this “removing the known output from my mic”. The comparisons
// belong to each app. The window receives three level estimates, never the mic.
@MainActor final class FilterLevels: ObservableObject {
  @Published private(set) var readings = [String: FilterReading]()
  @Published private(set) var failed = false
  private(set) var history = [String: FilterHistory]()
  init(initial: [String: FilterReading] = [:]) { receive(initial) }

  func receive(_ snapshot: [String: FilterReading], now: Double = ProcessInfo.processInfo.systemUptime) {
    let fresh = snapshot.filter { $0.value.isFresh(at: now) }
    history = history.filter { fresh[$0.key] != nil }
    for (id, reading) in fresh { history[id, default: FilterHistory()].append(reading, now: now) }
    readings = fresh
  }

  func message(enabled: Bool) -> String? {
    if !enabled { return "Allow app connections in App Access to see live levels." }
    if failed { return "Can’t receive live levels." }
    guard readings.isEmpty else { return nil }
    return "Waiting for an app to report microphone levels. In Lights Action, turn on Microphone and Filter Mac audio. If lighting is paused, click Resume."
  }

  private var receiver: FilterReadingReceiver?
  private var permitted = Set<String>()
  private var generation = 0

  func update(active: Bool, apps: [PlaybackApp]) {
    let allowed = active ? Set(apps.filter(\.canReportFilter).map(\.id)) : []
    guard permitted != allowed else { return }
    permitted = allowed
    generation &+= 1
    let current = generation
    receiver?.stop()
    receiver = nil
    failed = false
    receive([:])
    guard !allowed.isEmpty else { return }
    do {
      receiver = try FilterReadingReceiver(
        authorize: { PlaybackApp.filterSender($0, permitted: allowed) },
        changed: { [weak self] snapshot in
          DispatchQueue.main.async {
            guard let self, current == self.generation else { return }
            self.receive(snapshot)
          }
        })
    } catch { failed = true }
  }
}

struct ReferenceDevice: Identifiable, Equatable, Sendable {
  let id: String
  let name: String
  let channels: [String]
  func label(_ index: Int) -> String {
    let name = channels[index]
    return name.isEmpty ? "Input \(index + 1)" : "\(index + 1) · \(name)"
  }
  func matches(_ choice: SpeakerSource) -> Bool {
    id == choice.deviceUID && channels.indices.contains(choice.left)
      && channels.indices.contains(choice.right)
      && [channels[choice.left], channels[choice.right]] == choice.channelNames
  }
  static func scan() -> [Self] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var bytes: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &bytes) == noErr,
      bytes > 0, bytes <= 4096
    else { return [] }
    var devices = [AudioObjectID](repeating: 0, count: Int(bytes) / 4)
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &bytes, &devices) == noErr else {
      return []
    }
    func string(_ device: AudioObjectID, _ key: AudioObjectPropertySelector) -> String {
      address.mSelector = key
      var value: Unmanaged<CFString>?
      var size = UInt32(MemoryLayout.size(ofValue: value))
      guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else {
        return ""
      }
      return value?.takeRetainedValue() as String? ?? ""
    }
    return devices.compactMap { device -> Self? in
      let id = string(device, kAudioDevicePropertyDeviceUID)
      guard !id.isEmpty else { return nil }
      let names = SpeakerSource.inputChannelNames(deviceUID: id)
      guard (2...256).contains(names.count) else { return nil }
      let name = string(device, kAudioObjectPropertyName)
      return Self(id: id, name: name.isEmpty ? id : name, channels: names)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
}

extension SpeakerSource.Mode {
  var label: String {
    switch self {
    case .mac: "Mac playback"
    case .device: "Audio interface"
    case .external: "App or script"
    }
  }
}

struct ReferencePicker: View {
  @State private var saved = SpeakerSource.current
  @State private var draft = SpeakerSource.current
  @State private var devices = [ReferenceDevice]()
  @State private var scanning = false
  @State private var saveFailed = false
  private var device: ReferenceDevice? { devices.first { $0.id == draft.deviceUID } }
  private var valid: Bool {
    draft.isValid && (draft.mode != .device || device?.matches(draft) == true)
  }
  private func scan() {
    guard !scanning else { return }
    scanning = true
    Task {
      devices = await Task.detached(priority: .utility) { ReferenceDevice.scan() }.value
      scanning = false
    }
  }
  private func channel(
    _ name: String, _ key: WritableKeyPath<SpeakerSource, Int>,
    _ device: ReferenceDevice
  ) -> some View {
    Picker(
      name,
      selection: Binding(
        get: { draft[keyPath: key] },
        set: { value in
          draft[keyPath: key] = value
          let indices = [draft.left, draft.right]
          draft.channelNames = indices.compactMap {
            device.channels.indices.contains($0) ? device.channels[$0] : nil
          }
        })
    ) {
      Text("Choose a channel").tag(-1)
      ForEach(device.channels.indices, id: \.self) { i in Text(device.label(i)).tag(i) }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Sound to remove").font(.headline)
      Picker("Playback source", selection: $draft.mode) {
        ForEach([SpeakerSource.Mode.mac, .device, .external], id: \.self) { mode in
          Text(mode.label).tag(mode)
        }
      }
      if draft.mode == .device {
        Picker(
          "Device",
          selection: Binding(
            get: { draft.deviceUID },
            set: { uid in
              draft.deviceUID = uid
              draft.left = -1
              draft.right = -1
              draft.channelNames = []
            })
        ) {
          Text("Choose an audio interface").tag("")
          if device == nil && !draft.deviceUID.isEmpty { Text("Unavailable").tag(draft.deviceUID) }
          ForEach(devices) { item in Text(item.name).tag(item.id) }
        }
        if let device {
          channel("Left", \.left, device)
          channel("Right", \.right, device)
          if draft.left >= 0 && draft.left == draft.right {
            Text("Choose a different channel for each side.").foregroundStyle(.orange)
          } else if !draft.channelNames.isEmpty && !device.matches(draft) {
            Text("The channels changed. Choose the loopback pair again.").foregroundStyle(.orange)
          }
        }
        Text(
          "Choose the two loopback channels that carry your speakers. Leave your microphone out of that mix."
        )
        Toggle("Use loopback only when this device plays Mac audio", isOn: Binding(
          get: { draft.onlyWhenOutput == true },
          set: { draft.onlyWhenOutput = $0 ? true : nil }
        ))
        Text(draft.onlyWhenOutput == true
          ? "Switching to another output uses Mac playback until you switch back."
          : "Keep using this pair even if your Mac plays through another output.")
          .foregroundStyle(.secondary)
        Button(scanning ? "Looking for devices…" : "Refresh devices", action: scan).disabled(
          scanning)
      } else if draft.mode == .external {
        Text(
          "Start a trusted app or script that supplies speaker audio here. Other apps signed in as you can read this feed."
        )
        Text(SpeakerSource.socket.path).font(.caption.monospaced()).textSelection(.enabled)
        Link(
          "How to send speaker audio",
          destination: URL(
            string: "https://github.com/EthanSK/soundpost/blob/main/PROTOCOL.md#speaker-audio")!)
      } else {
        Text("Each app compares what its microphone hears with the sound playing on this Mac.")
      }
      if draft.mode != .mac {
        Text("If this source stops, the app tries Mac playback.").foregroundStyle(.secondary)
      }
      if draft != saved {
        HStack {
          Button("Apply source") {
            draft.save()
            saved = .current
            saveFailed = saved != draft
          }.disabled(!valid)
          Button("Cancel") {
            draft = saved
            saveFailed = false
          }
        }
      }
      if saveFailed { Text("Couldn’t save the source. Try again.").foregroundStyle(.orange) }
    }
    .font(.callout).fixedSize(horizontal: false, vertical: true)
    .onChange(of: draft.mode, initial: true) { _, mode in if mode == .device { scan() } }
  }
}

struct LiveFilter: View {
  @ObservedObject var levels: FilterLevels
  var apps: [PlaybackApp]
  var enabled: Bool
  private func level(_ title: String, _ value: Double?, reduction: Double? = nil) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 6) {
          Text(title)
          Spacer(minLength: 2)
          if let reduction {
            Text(String(format: "%.1f dB less", reduction)).foregroundStyle(.mint)
          }
          if let value { Text(String(format: "%.1f dBFS", value)).foregroundStyle(.secondary) }
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
          if let value { Text(String(format: "%.1f dBFS", value)).foregroundStyle(.secondary) }
          if let reduction {
            Text(String(format: "%.1f dB less", reduction)).foregroundStyle(.mint)
          }
        }
      }.font(.caption.monospacedDigit())
      let fraction = min(1, max(0, ((value ?? -72) + 72) / 72))
      GeometryReader { bounds in
        Capsule().fill(.white.opacity(0.12))
          .overlay(alignment: .leading) {
            Capsule().fill(reduction == nil ? Color.orange : .mint)
              .frame(width: bounds.size.width * fraction)
          }
      }.frame(height: 5).accessibilityHidden(true)
    }
  }
  static func status(_ state: FilterReading.State) -> String {
    switch state {
    case .unavailable: "Playback unavailable"
    case .waiting: "Waiting for playback"
    case .idle: "Quiet"
    case .clear: "No playback matched"
    case .mixed: "Other sound remains"
    case .playback: "Only playback matched"
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ViewThatFits(in: .horizontal) {
        HStack {
          Label("Live microphone levels", systemImage: "waveform").font(.headline).fixedSize()
          Spacer()
          GraphButton().fixedSize()
        }
        VStack(alignment: .leading, spacing: 6) {
          Label("Live microphone levels", systemImage: "waveform").font(.headline)
          GraphButton()
        }
      }
      if let message = levels.message(enabled: enabled) {
        Text(message).foregroundStyle(levels.failed ? Color.orange : Color.secondary)
          .fixedSize(horizontal: false, vertical: true)
      } else {
        ForEach(apps) { app in
          if let reading = levels.readings[app.id] {
            Text(app.name).bold()
            Text(Self.status(reading.state) + (reading.delayMs.map { " · \($0) ms delay" } ?? ""))
            if reading.state.isMeasured {
              if reading.otherOutput == true {
                Text("Using Mac playback. This interface isn’t the current output.")
                  .foregroundStyle(.secondary)
              } else if reading.requested != reading.source {
                Text(
                  "Using \(reading.source.label) while \(reading.requested.label) is unavailable."
                )
                .foregroundStyle(.orange)
              } else {
                Text(reading.source.label).foregroundStyle(.secondary)
              }
              if let reference = reading.reference {
                level("Playback source", reference)
              }
              level("Microphone", reading.input)
              level("After playback", reading.afterPlayback, reduction: reading.playbackReduction)
              level("After noise", reading.output, reduction: reading.noiseReduction)
            }
          }
        }
      }
      Text("These levels show what each app uses. Your microphone and calls stay the same.")
        .font(.caption).foregroundStyle(.secondary)
    }.font(.callout).fixedSize(horizontal: false, vertical: true)
  }
}
