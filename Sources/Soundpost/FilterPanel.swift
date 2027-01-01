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

  func receive(
    _ snapshot: [String: FilterReading], now: Double = ProcessInfo.processInfo.systemUptime
  ) {
    let fresh = snapshot.filter { $0.value.isFresh(at: now) }
    guard fresh != readings else { return }
    history = history.filter { fresh[$0.key] != nil }
    for (id, reading) in fresh { history[id, default: FilterHistory()].append(reading, now: now) }
    readings = fresh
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

// A folded heading reads the same draft as the controls. A draft survives
// navigation but never starts a feed or changes the source until Apply. — GPT-6.3 Astra
@MainActor @Observable final class ReferenceDraft {
  private(set) var saved: SpeakerSource
  var selection: SpeakerSource
  var edited: Bool { selection != saved }
  init(source: SpeakerSource = .current) {
    saved = source
    selection = source
  }
  func apply() {
    selection.save()
    saved = .current
  }
  func cancel() { selection = saved }
}

struct ReferencePicker: View {
  @Bindable var editor: ReferenceDraft
  private var draft: SpeakerSource { editor.selection }
  @State private var devices = [ReferenceDevice]()
  @State private var scanning = false
  @State private var saveFailed = false
  @State private var expanded = false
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
      if draft.mode == .device && !valid { expanded = true }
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
          editor.selection[keyPath: key] = value
          let indices = [draft.left, draft.right]
          editor.selection.channelNames = indices.compactMap {
            device.channels.indices.contains($0) ? device.channels[$0] : nil
          }
        })
    ) {
      Text("Choose a channel").tag(-1)
      ForEach(device.channels.indices, id: \.self) { i in Text(device.label(i)).tag(i) }
    }
  }
  private var summary: String {
    if editor.edited { return "Source changes not applied" }
    guard editor.saved.mode == .device else { return editor.saved.mode.label }
    guard let device else {
      return scanning ? "Looking for devices…" : "Audio interface unavailable"
    }
    guard device.matches(editor.saved) else { return "Check the loopback channels" }
    return "\(device.name) · Channels \(editor.saved.left + 1) and \(editor.saved.right + 1)"
  }
  var body: some View {
    DisclosureGroup(isExpanded: $expanded) {
      controls
    } label: {
      VStack(alignment: .leading, spacing: 2) {
        Text("Sound to remove").font(.headline)
        Text(summary).font(.callout).fixedSize(horizontal: false, vertical: true)
          .foregroundStyle(editor.edited || (!scanning && !valid) ? Color.orange : Color.secondary)
      }
    }
    .onChange(of: draft.mode, initial: true) { _, mode in if mode == .device { scan() } }
    .onChange(of: expanded) { _, open in if open && draft.mode == .device { scan() } }
  }

  private var controls: some View {
    VStack(alignment: .leading, spacing: 8) {
      Picker("Playback source", selection: $editor.selection.mode) {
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
              editor.selection.deviceUID = uid
              editor.selection.left = -1
              editor.selection.right = -1
              editor.selection.channelNames = []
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
        Toggle(
          "Use loopback only when this device plays Mac audio",
          isOn: Binding(
            get: { draft.onlyWhenOutput == true },
            set: { editor.selection.onlyWhenOutput = $0 ? true : nil }
          ))
        Text(
          draft.onlyWhenOutput == true
            ? "Switching to another output uses Mac playback until you switch back."
            : "Keep using this pair even if your Mac plays through another output."
        )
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
      if editor.edited {
        HStack {
          Button("Apply source") {
            editor.apply()
            saveFailed = editor.edited
          }.disabled(!valid)
          Button("Cancel") {
            editor.cancel()
            saveFailed = false
          }
        }
      }
      if saveFailed { Text("Couldn’t save the source. Try again.").foregroundStyle(.orange) }
    }
    .font(.callout).fixedSize(horizontal: false, vertical: true)
  }
}

struct LiveFilter: View {
  @ObservedObject var levels: FilterLevels
  let context: FilterContext
  let sections: SettingsSections

  private func level(_ title: String, _ value: Double, before: Double? = nil, tint: Color = .clear)
    -> some View
  {
    VStack(alignment: .leading, spacing: 3) {
      ViewThatFits(in: .horizontal) {
        HStack {
          Text(title).fixedSize()
          Spacer(minLength: 4)
          Text(String(format: "%.1f dBFS", value)).fixedSize()
        }
        VStack(alignment: .leading, spacing: 1) {
          Text(title)
          Text(String(format: "%.1f dBFS", value))
        }
      }.font(.caption.monospacedDigit())
      // The grey part is the level at this stage. A coloured tail shows the
      // difference to the previous stage on the same dB scale. — GPT-6.3 Astra
      GeometryReader { bounds in
        let width = bounds.size.width
        let end = width * min(1, max(0, ((before ?? value) + 72) / 72))
        let left = width * min(1, max(0, (value + 72) / 72))
        ZStack(alignment: .leading) {
          Rectangle().fill(.white.opacity(0.1))
          Rectangle().fill(tint).frame(width: end)
          Rectangle().fill(FilterStyle.remaining).frame(width: left)
        }.clipShape(Capsule())
      }.frame(height: 6).accessibilityHidden(true)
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
      if let notice = context.notice(levels) {
        FilterNoticeView(notice: notice, sections: sections)
      } else {
        ForEach(context.apps.filter(\.canReportFilter)) { app in
          if let reading = levels.readings[app.id] {
            FilterSummary(name: app.name, reading: reading)
            if let input = reading.input, let after = reading.afterPlayback,
              let output = reading.output
            {
              level("Microphone", input)
              level("After removing speaker sound", after, before: input, tint: FilterStyle.speaker)
              level("After removing steady noise", output, before: after, tint: FilterStyle.noise)
              Text("Grey shows the level left at each step. Colour shows what was removed.")
                .font(.caption).foregroundStyle(.secondary)
            }
            FilterSource(reading: reading)
            if let reference = reading.reference { level("Playback source", reference) }
          }
        }
      }
      Text(FilterStyle.scope).font(.caption).foregroundStyle(.secondary)
    }.font(.callout).fixedSize(horizontal: false, vertical: true)
  }
}
