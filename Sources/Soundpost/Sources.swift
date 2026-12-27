import AppKit
import SoundpostKit
import SwiftUI
import UniformTypeIdentifiers

// The engine already has per-app levels. Refresh the small AppKit view alone.
// A SwiftUI animation clock here used to lay out the entire settings window
// even when only one meter changed. — GPT-6.3 Astra
struct LevelStrip: NSViewRepresentable {
  let id: String
  let name: String
  let meters: PlaybackMeters
  var event = false

  func makeNSView(context: Context) -> Strip {
    let strip = Strip()
    strip.setAccessibilityElement(true)
    strip.setAccessibilityRole(.levelIndicator)
    strip.setAccessibilityMinValue(0)
    strip.setAccessibilityMaxValue(100)
    return strip
  }
  func updateNSView(_ strip: Strip, context: Context) {
    strip.source = id
    strip.meters = meters
    strip.setAccessibilityLabel(name + " level")
    strip.toolTip =
      event
      ? "The app can send the level of its first sound with a request."
      : "Recent sound level from this app. Idle means there are no fresh readings."
    strip.refresh()
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: Strip, context: Context) -> CGSize? {
    NSSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 150, height: 18)
  }
  static func dismantleNSView(_ nsView: Strip, coordinator: ()) { nsView.stop() }

  final class Strip: NSView {
    var source = ""
    weak var meters: PlaybackMeters?
    private var percent = -2
    private var timer: Timer?
    var label: String { percent < 0 ? "Idle" : percent == 0 ? "Quiet" : "Active" }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
      stop()
      super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard let window else { return }
      NotificationCenter.default.addObserver(
        self, selector: #selector(visibility),
        name: NSWindow.didChangeOcclusionStateNotification, object: window)
      visibility()
    }
    func stop() {
      NotificationCenter.default.removeObserver(
        self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
      timer?.invalidate()
      timer = nil
    }
    override func viewDidHide() {
      super.viewDidHide()
      visibility()
    }
    override func viewDidUnhide() {
      super.viewDidUnhide()
      visibility()
    }
    @objc private func visibility() {
      guard window?.occlusionState.contains(.visible) == true, !isHiddenOrHasHiddenAncestor else {
        timer?.invalidate()
        timer = nil
        return
      }
      guard timer == nil else { return }
      refresh()
      let tick = Timer(timeInterval: 0.125, repeats: true) { [weak self] timer in
        MainActor.assumeIsolated {
          guard let self else {
            timer.invalidate()
            return
          }
          self.refresh()
        }
      }
      tick.tolerance = 0.025
      timer = tick
      RunLoop.main.add(tick, forMode: .common)
    }
    func refresh() {
      var next = -1
      if let level = meters?.level(source) {
        let db = 20.0 * log10(max(0.001, level))
        next = Int((100.0 * max(0.0, min(1.0, 1.0 + db / 60.0))).rounded())
      }
      guard next != percent else { return }
      percent = next
      setAccessibilityValue(max(0, percent))
      setAccessibilityValueDescription(percent < 0 ? "Idle" : "\(percent) percent")
      needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
      let width = max(0, bounds.width - 54)
      let track = NSRect(x: 0, y: bounds.midY - 3, width: width, height: 6)
      NSColor.white.withAlphaComponent(0.12).setFill()
      NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
      if percent > 0 {
        var bar = track
        bar.size.width = width * CGFloat(percent) / 100
        NSColor.systemGreen.setFill()
        NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
      }
      let style: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11),
        .foregroundColor: NSColor.secondaryLabelColor,
      ]
      let size = label.size(withAttributes: style)
      label.draw(
        at: NSPoint(x: bounds.maxX - size.width, y: bounds.midY - size.height / 2),
        withAttributes: style)
    }
  }
}

struct SourceList: View {
  @ObservedObject var model: Coordinator
  @State private var picking = false
  @State private var problem: String?
  @State private var expanded = Set<String>()
  @AppStorage("ShowLiveMeters") private var showMeters = true

  private func add(_ id: String) {
    guard let added = SourceRule(bundleID: id) else {
      problem = "Choose a music or sound app. Voice and playback helpers are handled separately."
      return
    }
    guard
      !model.choice.sources.contains(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })
    else {
      problem = "This app is already in your list."
      return
    }
    guard model.choice.sources.count < SourceRule.maximum else {
      problem = "Remove an app before adding another. You can add up to \(SourceRule.maximum)."
      return
    }
    problem = nil
    expanded.insert(added.id)
    model.sources(model.choice.sources + [added])
  }

  private func edit(_ rule: SourceRule) {
    model.sources(model.choice.sources.map { $0.id == rule.id ? rule : $0 })
  }

  private func subtitle(_ route: SourceRoute) -> String {
    var notes = [String]()
    if route.issue { notes.append("Audio unavailable") }
    if !route.requestedBy.isEmpty { notes.append(route.requestedBy.joined(separator: ", ")) }
    if route.role == "voice" {
      notes.append(model.report.speaking ? "Codex is speaking" : "Voice calls only")
    }
    if let ms = route.delayMs, ms > 0 {
      let active = route.role == "music" && model.report.spotifyDelayMs == ms
      notes.append(active ? "Delayed by \(ms.formatted()) ms" : "Delay set to \(ms.formatted()) ms")
    }
    if route.boostDb > 0 { notes.append("Boost set to \(route.boostDb) dB") }
    if route.lowered { notes.append("Lowering Spotify now") }
    if let rule = model.choice.sources.first(where: { $0.id == route.id }) {
      notes.append(
        !rule.enabled
          ? "Local monitoring off"
          : rule.lowerSpotify ? "Lower Spotify when sound starts" : "Monitor levels")
    }
    if notes.isEmpty { notes.append("Spotify playback") }
    return notes.joined(separator: " · ")
  }

  @ViewBuilder private func row(_ route: SourceRoute) -> some View {
    let rule = model.choice.sources.first { $0.id == route.id }
    VStack(alignment: .leading, spacing: 6) {
      DisclosureGroup(
        isExpanded: Binding(
          get: { expanded.contains(route.id) },
          set: { on in
            if on { expanded.insert(route.id) } else { expanded.remove(route.id) }
          })
      ) {
        VStack(alignment: .leading, spacing: 8) {
          Text(route.id).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
          if route.role == "voice" {
            Text(
              "Change reply lowering in Spotify above. App Access controls which apps can detect replies."
            )
          } else if let rule {
            Toggle("Monitor sound levels", isOn: binding(rule, \.enabled))
              .help("Keep measuring this app even when no other app asks for its levels.")
            if rule.canLower {
              Toggle("Lower Spotify when sound starts", isOn: binding(rule, \.lowerSpotify))
                .disabled(!rule.enabled).help("Trigger once, then wait for half a second of quiet.")
              if rule.lowerSpotify {
                Stepper(
                  "Trigger above \(rule.threshold) dB", value: binding(rule, \.threshold),
                  in: SourceRule.thresholds
                )
                .help(
                  "Measured relative to full volume. A lower threshold picks up quieter sounds.")
                TimingControls(value: binding(rule, \.dip))
              }
            }
            Button("Remove from my sources") {
              model.sources(model.choice.sources.filter { $0.id != route.id })
              expanded.remove(route.id)
              problem = nil
            }.help("Remove this local rule. Other apps keep their own subscriptions.")
          } else {
            Button("Monitor independently") { add(route.id) }
              .help("Keep monitoring this app when the other apps disconnect.")
          }
          if !route.requestedBy.isEmpty {
            Text(
              "Change the request in \(route.requestedBy.joined(separator: ", ")) or turn off its permission in App Access."
            )
            .font(.caption).foregroundStyle(.secondary)
          }
        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
      } label: {
        Text(route.name).fontWeight(.semibold)
      }.help("Show source settings and the apps using this audio.")
      Text(subtitle(route)).font(.callout).foregroundStyle(
        route.issue ? Color.orange : Color.secondary
      )
      .fixedSize(horizontal: false, vertical: true)
      if showMeters && model.running {
        LevelStrip(id: route.id, name: route.name, meters: model.meters)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  private func binding<T>(_ rule: SourceRule, _ field: WritableKeyPath<SourceRule, T>) -> Binding<T>
  {
    Binding(
      get: { rule[keyPath: field] },
      set: { value in
        var updated = rule
        updated[keyPath: field] = value
        edit(updated)
      })
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack { controls }.fixedSize()
      VStack(alignment: .leading, spacing: 8) { controls }
    }
    .fileImporter(isPresented: $picking, allowedContentTypes: [.applicationBundle]) { result in
      guard let url = try? result.get(), let id = Bundle(url: url)?.bundleIdentifier else {
        problem = "Choose an installed Mac app with a bundle identifier."
        return
      }
      add(id)
    }
    Text("Adding an app measures its sound on this Mac. No audio is saved.")
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    if let problem { Text(problem).foregroundStyle(.orange) }
    if !model.running {
      Text("Live levels will appear when Soundpost connects.").foregroundStyle(.secondary)
    }
    ForEach(model.report.routes) { route in
      Divider()
      row(route)
    }
  }

  @ViewBuilder private var controls: some View {
    Button {
      picking = true
    } label: {
      Label("Add app…", systemImage: "plus")
    }
    .help("Choose a Mac app to monitor its playback. This doesn’t grant it access to Soundpost.")
    .disabled(!model.running)
    Spacer(minLength: 8)
    Toggle("Show live levels", isOn: $showMeters).help(
      "Show or hide the meters without changing playback.")
  }
}

struct TimingControls: View {
  @Binding var value: PlaybackDip
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Stepper("Lower by \(value.db) dB", value: $value.db, in: PlaybackDip.depths)
        .help("A higher number makes Spotify quieter.")
      Stepper(
        "Fade down · \(value.attackMs) ms", value: $value.attackMs, in: PlaybackDip.attacks, step: 5
      )
      .help("How quickly the volume falls.")
      Stepper("Hold · \(value.holdMs) ms", value: $value.holdMs, in: PlaybackDip.holds, step: 50)
        .help("How long to keep Spotify at the lower volume.")
      Stepper(
        "Fade back · \(value.releaseMs) ms", value: $value.releaseMs, in: PlaybackDip.releases,
        step: 50
      )
      .help("How long to take to restore the previous volume.")
      Button("Reset timing and volume") { value = PlaybackDip() }
        .help("Restore the default volume change and fade times.")
    }.font(.callout).fixedSize(horizontal: false, vertical: true)
  }
}

struct DipSettings: View {
  @ObservedObject var model: Coordinator
  let app: PlaybackApp
  var body: some View {
    DisclosureGroup("Volume and timing") {
      VStack(alignment: .leading, spacing: 8) {
        Toggle(
          "Set in Soundpost",
          isOn: Binding(
            get: { app.timing != nil },
            set: {
              model.setTiming(app.id, $0 ? PlaybackDip() : nil)
            })
        ).help("Turn off to use the timing requested by the app.")
        if let timing = app.timing {
          TimingControls(value: Binding(get: { timing }, set: { model.setTiming(app.id, $0) }))
        } else {
          Text("\(app.name) controls the volume change and fade times.").foregroundStyle(.secondary)
        }
      }.padding(.top, 6)
    }.font(.callout).help("Choose which app controls the volume change and fade times.")
  }
}

struct HintSettings: View {
  @ObservedObject var model: Coordinator
  @State private var names = UserDefaults.standard.stringArray(forKey: "CueNotifications") ?? []
  @State private var newName = ""
  @State private var labels =
    UserDefaults.standard.dictionary(forKey: "CueLabels") as? [String: String] ?? [:]
  private func label(for name: String) -> Binding<String> {
    Binding(
      get: { labels[name] ?? "" },
      set: { value in
        labels[name] = String(value.prefix(60))
        UserDefaults.standard.set(labels, forKey: "CueLabels")
      })
  }
  @State private var problem: String?
  private func save(_ list: [String]) {
    names = list
    labels = labels.filter { list.contains($0.key) }
    UserDefaults.standard.set(labels, forKey: "CueLabels")
    UserDefaults.standard.set(list, forKey: "CueNotifications")
    model.refreshHints()
    problem = nil
  }
  private func add() {
    let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard CueNotification.isValid(name) else {
      problem = "Enter the full notification name from the app."
      return
    }
    guard names.count < 16, !names.contains(name) else {
      problem =
        names.contains(name)
        ? "That notification is already listed." : "Remove one of the 16 notifications first."
      return
    }
    save(names + [name])
    newName = ""
  }
  var body: some View {
    Text("Local notifications help Soundpost tell a chime from the start of a Codex reply.")
      .font(.callout).fixedSize(horizontal: false, vertical: true)
    let titles = names.compactMap { labels[$0] }.filter { !$0.isEmpty }
    if !titles.isEmpty {
      Text(titles.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    if let cue = model.report.lastCue, let name = model.report.lastCueName, names.contains(name) {
      let title = labels[name].flatMap { $0.isEmpty ? nil : $0 } ?? "Last hint"
      Text(title + " at " + cue.formatted(date: .omitted, time: .standard)).font(.callout)
    }
    DisclosureGroup("Notification names (\(names.count))") {
      VStack(alignment: .leading, spacing: 8) {
        if !names.isEmpty {
          Text(
            model.report.watchingCues && model.running
              ? "Watching for short sounds" : "Waiting for reply detection"
          )
          .foregroundStyle(.secondary)
        }
        ForEach(names, id: \.self) { name in
          TextField("Label (optional)", text: label(for: name))
            .accessibilityLabel("Label for " + name).help(
              "Give this notification a name you’ll recognise.")
          HStack {
            Text(name).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button {
              save(names.filter { $0 != name })
            } label: {
              Image(systemName: "minus.circle")
            }
            .help("Remove this notification.").accessibilityLabel("Remove " + name)
          }
        }
        TextField("Notification name", text: $newName).onSubmit(add)
          .help("Use the macOS distributed notification name provided by the app.")
        Button("Add notification", action: add).disabled(newName.isEmpty)
          .help("Add a hint. A hint alone can’t lower Spotify or start audio monitoring.")
        if let problem { Text(problem).foregroundStyle(.orange) }
      }.padding(.vertical, 6)
    }.font(.callout).help("See and change which notifications help identify short sounds.")
  }
}
