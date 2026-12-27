import AppKit
@_spi(SoundpostHost) import SoundpostClient
import SoundpostKit
import SwiftUI

struct ControlRoom: View {
  @ObservedObject var model: Coordinator
  private let amber = Color(red: 1, green: 0.72, blue: 0.39)

  @AppStorage(Zoom.key) private var percent = 100
  @GestureState private var magnification: CGFloat = 1
  private var scale: CGFloat {
    CGFloat(Zoom.limit(Int((CGFloat(Zoom.limit(percent)) * magnification).rounded()))) / 100
  }
  private var status: String {
    if model.running { return "Running on this Mac" }
    if model.issue != nil { return model.editable ? "Waiting for playback" : "Setup needed" }
    return "Connecting…"
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(nsImage: NSApp.applicationIconImage).resizable()
          .frame(width: 48, height: 48).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text("Soundpost").font(.system(size: 26, weight: .semibold, design: .serif))
            .help("Soundpost " + model.version)
          Label(status, systemImage: model.running ? "waveform" : "clock")
            .foregroundStyle(amber).font(.caption.weight(.medium))
        }
        Spacer(minLength: 2)
        ZoomControls()
      }.padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 12)
      ScrollViewReader { proxy in
        HStack(spacing: 12) {
          Button("Spotify") { proxy.scrollTo("Spotify", anchor: .top) }.help(
            "Jump to Spotify settings.")
          Button("Sources") { proxy.scrollTo("Audio Sources", anchor: .top) }.help(
            "Jump to audio sources and meters.")
          Button("App Access (\(model.report.apps.count))") {
            proxy.scrollTo("App Access", anchor: .top)
          }
          .help("Review connections, requests and permissions.")
          Button("Mic") { proxy.scrollTo("Filter Mac audio", anchor: .top) }.help("Show microphone levels and filtering.")
          Button("Chimes") { proxy.scrollTo("Short sounds", anchor: .top) }.help(
            "Jump to short sound notifications.")
        }.font(.callout).buttonStyle(.plain).foregroundStyle(amber)
          .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(
            .bottom, 6)
        GeometryReader { window in
          let narrow = window.size.width / scale < 420
          ScrollView {
            ZoomLayout(scale: scale) {
              settings(narrow: narrow)
                .frame(maxWidth: 880)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, narrow ? 10 : 22).padding(.vertical, 8)
                .scaleEffect(scale, anchor: .topLeading)
            }
          }
          .simultaneousGesture(
            MagnifyGesture()
              .updating($magnification) { value, state, _ in state = value.magnification }
              .onEnded { value in
                percent = Zoom.limit(
                  Int((CGFloat(Zoom.limit(percent)) * value.magnification).rounded()))
              })
        }
      }
    }.toggleStyle(.switch).tint(amber)
      .disclosureGroupStyle(DisclosureHeading())
      .frame(minWidth: 360, maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
      .background {
        ZStack {
          LinearGradient(
            colors: [
              Color(red: 0.27, green: 0.115, blue: 0.067),
              Color(red: 0.106, green: 0.075, blue: 0.075),
            ],
            startPoint: .topLeading, endPoint: .bottomTrailing)
          // Static string lines echo the instrument on the icon without implying a live meter.
          Canvas { context, size in
            for n in 0..<16 {
              let y = 35 + CGFloat(n) * 4
              var path = Path()
              path.move(to: CGPoint(x: size.width * 0.42, y: y))
              path.addCurve(
                to: CGPoint(x: size.width, y: y - 9),
                control1: CGPoint(x: size.width * 0.69, y: y + 120),
                control2: CGPoint(x: size.width * 0.75, y: 95 - 9 * CGFloat(n)))
              context.stroke(
                path,
                with: .linearGradient(
                  Gradient(colors: [.clear, amber.opacity(0.23), .clear]),
                  startPoint: CGPoint(x: size.width * 0.55, y: 0),
                  endPoint: CGPoint(x: size.width, y: 0)), lineWidth: 0.8)
            }
          }.accessibilityHidden(true)
        }.ignoresSafeArea()
      }.preferredColorScheme(.dark)
  }

  private func settings(narrow: Bool) -> some View {
    VStack(alignment: .leading, spacing: 16) {
      ConnectionNotice(model: model)
      section("Spotify", "music.note", narrow) {
        ReplyControls(model: model)
      }
      section("Audio Sources", "waveform", narrow) {
        SourceList(model: model)
      }
      section("Filter Mac audio", "mic", narrow) {
        LiveFilter(levels: model.levels, apps: model.report.apps, enabled: model.running && model.choice.apps)
        Divider()
        ReferencePicker()
        Divider()
        MicrophoneControls(check: model.filterCheck)
        FilterCheckView(check: model.filterCheck)
      }
      section("App Access", "app.connected.to.app.below.fill", narrow) {
        ConnectionControls(model: model)
        if !model.report.apps.isEmpty {
          Divider()
          AppPermissions(model: model)
        }
      }
      section("Short sounds", "bell", narrow) {
        HintSettings(model: model)
      }
      ViewThatFits(in: .horizontal) {
        HStack {
          LoginControl(model: model).fixedSize()
          Spacer()
          SetupLink().fixedSize()
        }
        VStack(alignment: .leading, spacing: 12) {
          LoginControl(model: model)
          SetupLink()
        }
      }.padding(.horizontal, 4)
      Text("Soundpost " + model.version).font(.caption).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity).padding(.bottom, 10)
    }
  }

  private func section<Content: View>(
    _ title: String, _ symbol: String, _ narrow: Bool,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Label(title, systemImage: symbol).foregroundStyle(amber).font(.headline)
        .accessibilityAddTraits(.isHeader)
      content().disabled(!model.editable)
    }
    .frame(maxWidth: .infinity, alignment: .leading).padding(narrow ? 10 : 16)
    .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 15))
    .overlay(RoundedRectangle(cornerRadius: 15).stroke(.white.opacity(0.09))).id(title)
  }
}

private struct MicrophoneControls: View {
  let check: FilterCheck
  @State private var settings = MicrophoneFilterSettings.current
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Toggle("Check for extra reflections", isOn: $settings.reflections)
      Text(
        "Lights Action and Hey Mac check for more of the sound that bounces off the walls when you use speakers."
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      Toggle("Reduce steady background noise", isOn: $settings.background)
      Text("Keep sounds like a fan from lighting up the microphone light in Lights Action.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Text(
        "The playback source applies to apps that check overall sound levels. Hey Mac still checks Codex separately for voice commands."
      )
      .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .onChange(of: settings) { _, updated in
      updated.save()
      check.record(connection: false)
    }
  }
}

struct ConnectionNotice: View {
  @ObservedObject var model: Coordinator
  var body: some View {
    if let error = model.settingsIssue { Text(error).foregroundStyle(.orange) }
    if let issue = model.issue {
      VStack(alignment: .leading, spacing: 8) {
        Text(issue).fixedSize(horizontal: false, vertical: true).foregroundStyle(.orange)
        if !model.running {
          Button(action: model.connect) { Label("Try again", systemImage: "arrow.clockwise") }
            .fixedSize().help("Check if Soundpost can take over playback.")
        }
      }
    }
  }
}

struct LoginControl: View {
  @ObservedObject var model: Coordinator
  var body: some View {
    VStack(alignment: .leading) {
      Toggle("Open at login", isOn: Binding(get: { model.startAtLogin }, set: model.login))
        .disabled(model.checkingLogin)
        .help("Open Soundpost when you log in to your Mac.")
      if let error = model.loginIssue { Text(error).foregroundStyle(.orange) }
    }
  }
}

struct ReplyControls: View {
  @ObservedObject var model: Coordinator
  private var toggle: some View {
    Toggle(
      "Lower Spotify during Codex replies",
      isOn: Binding(get: { model.choice.enabled }, set: { model.save(replies: $0) })
    )
    .fixedSize(horizontal: false, vertical: true)
    .help(
      "Soundpost lowers Spotify during replies and fades it back in afterwards. Short mute sounds usually leave the music alone. This works even when other apps disconnect."
    )
  }

  private var amount: some View {
    Stepper(
      "Lower by \(model.choice.amount) dB",
      value: Binding(get: { model.choice.amount }, set: { model.save(amount: $0) }),
      in: ReplyPlaybackChoice.amounts
    )
    .disabled(!model.choice.enabled)
    .help("A higher number makes Spotify quieter during replies.")
  }

  private var accessibility: some View {
    Button {
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
      {
        NSWorkspace.shared.open(url)
      }
    } label: {
      ViewThatFits(in: .horizontal) {
        Label("Open Accessibility settings", systemImage: "accessibility").fixedSize()
        Text("Accessibility settings")
      }
    }.help("Allow Soundpost to check the call controls.")
  }

  private var explanation: some View {
    Text("Allow Soundpost to check the call controls.").font(.caption)
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack {
        toggle.fixedSize()
        Spacer()
        amount.fixedSize()
      }
      VStack(alignment: .leading, spacing: 10) {
        toggle
        amount
      }
    }
    PlaybackSummary(model: model)
    if model.choice.enabled && model.trusted == false {
      ViewThatFits(in: .horizontal) {
        HStack {
          accessibility.fixedSize()
          explanation.fixedSize()
        }
        VStack(alignment: .leading, spacing: 6) {
          accessibility
          explanation
        }
      }
    }
  }
}

struct ConnectionControls: View {
  @ObservedObject var model: Coordinator
  var compact = false
  var body: some View {
    Toggle(
      "Allow app connections",
      isOn: Binding(get: { model.choice.apps }, set: { model.save(clients: $0) })
    )
    .help(
      "Each app needs your permission for each action. Turning this off stops all subscriptions.")
    if compact || model.report.apps.isEmpty || !model.choice.apps || !model.running
      || model.report.reason == "storage"
    {
      AppActivity(model: model, compact: compact)
    }
  }
}

// These labels describe the engine's measured effect. Permission to observe
// a reply or request a brief lowering is a separate choice on each app card.
struct PlaybackSummary: View {
  @ObservedObject var model: Coordinator
  private var reply: String {
    if !model.choice.enabled { return "Reply lowering is off" }
    if model.trusted == false { return "Allow Accessibility to detect Voice calls." }
    switch model.report.reply {
    case .waitingForCall: return "Waiting for a Codex Voice call"
    case .waitingForReply: return "Waiting for Codex to speak"
    case .waitingForMusic: return "Waiting for Spotify to play"
    case .lowered: return "Spotify is quieter while Codex speaks"
    case .unavailable: return "Reply detection or playback is unavailable"
    case nil: return "Checking playback…"
    }
  }
  var body: some View {
    if model.running {
      VStack(alignment: .leading, spacing: 5) {
        let lowered = model.choice.enabled && model.report.reply == .lowered
        Label(reply, systemImage: lowered ? "speaker.wave.1.fill" : "waveform")
          .foregroundStyle(lowered ? Color.green : Color.secondary)
          .help(
            "Soundpost handles this setting itself. Apps can separately ask to detect replies or change the setting."
          )
        ForEach(model.report.routes.filter(\.lowered)) { source in
          Label("Spotify is quieter for \(source.name)", systemImage: "speaker.wave.1.fill")
            .foregroundStyle(.green)
        }
        ForEach(model.report.apps.filter { model.report.activeDips.contains($0.id) }) { app in
          Label("\(app.name) is briefly lowering Spotify", systemImage: "speaker.wave.1.fill")
            .foregroundStyle(.green)
        }
      }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }
  }
}

struct AppPermissions: View {
  @ObservedObject var model: Coordinator
  @State private var removing: PlaybackApp?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      ForEach(model.report.apps) { app in
        AppCard(model: model, app: app) { removing = app }
      }
    }
    .confirmationDialog(
      "Forget \(removing?.name ?? "this app")?",
      isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
      titleVisibility: .visible, presenting: removing
    ) { app in
      Button("Forget", role: .destructive) { model.edit(app.id) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("This removes all permissions for this app. It can ask again.")
    }
  }
}

struct AppCard: View {
  @AppStorage("ShowLiveMeters") private var showMeters = true
  @ObservedObject var model: Coordinator
  let app: PlaybackApp
  let forget: () -> Void
  @State private var details = false

  private var pending: Bool { app.access.values.contains(.waiting) }
  private var activity: ClientActivity? { model.report.activity.first { $0.id == app.id } }
  private var live: Bool { activity?.connected == true || model.report.activeDips.contains(app.id) }
  private var identity: String {
    app.team.isEmpty ? "This build · " + String(app.id.prefix(10)) : "Developer team " + app.team
  }

  static func status(_ app: PlaybackApp, report: PlaybackService.Report) -> String {
    func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .standard) }
    let uses = report.subscriptions[app.id] ?? []
    var actions = [String]()
    if report.activeDips.contains(app.id) {
      actions.append("Lowering Spotify now")
    } else if let dip = report.lastDips[app.id] {
      actions.append("Last lowered Spotify at " + time(dip))
    }
    if uses.contains(.soundLevels) || uses.contains(.playbackMix) {
      actions.append("Subscribed to sound levels")
    }
    if uses.contains(.playbackMix), let delay = report.spotifyDelayMs, delay > 0 {
      actions.append("Spotify delayed by \(delay.formatted()) ms")
    }
    if uses.contains(.replyActivity) {
      actions.append(report.speaking ? "Codex is speaking" : "Listening for Codex replies")
    }
    if let change = report.lastChanges[app.id] {
      actions.append("Changed Spotify settings at " + time(change))
    }
    if !actions.isEmpty { return actions.joined(separator: " · ") }
    if let contact = report.activity.first(where: { $0.id == app.id }) {
      return contact.lastSeen.map { "Last contact at " + time($0) } ?? "Connected now"
    }
    return "No contact in the last 15 minutes"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      DisclosureGroup(isExpanded: $details) {
        VStack(alignment: .leading, spacing: 6) {
          if !pending { Text(identity).textSelection(.enabled) }
          Button("Forget app", action: forget).help("Remove this app and its permissions.")
        }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
      } label: {
        Text(app.name).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
      }.help("Show app details or forget this app.")
      if pending {
        Text(identity).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
      }
      if model.running && model.choice.apps {
        Label(Self.status(app, report: model.report), systemImage: live ? "waveform" : "clock")
          .font(.callout).fixedSize(horizontal: false, vertical: true)
          .foregroundStyle(live ? Color.green : Color.secondary)
          .help(
            "A subscription stays open until the app disconnects. Recent activity clears after 15 minutes or when Soundpost quits."
          )
      }
      if showMeters && app.access[.lowerSpotify] == .allowed && model.running && model.choice.apps {
        LevelStrip(id: app.id, name: app.name, meters: model.meters, event: true)
      }
      ForEach(PlaybackPermission.allCases, id: \.self) { key in
        if let access = app.access[key] {
          permission(key, access).disabled(!model.choice.apps)
          if key == .lowerSpotify && access == .allowed {
            DipSettings(model: model, app: app).disabled(!model.running || !model.choice.apps)
          }
        }
      }
    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
      .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
  }

  @ViewBuilder private func permission(_ key: PlaybackPermission, _ access: PlaybackAccess)
    -> some View
  {
    let change = { (allowed: Bool) in model.edit(app.id, permission: key, allowed: allowed) }
    let help = "Allow \(app.name) to \(key.title.prefix(1).lowercased() + key.title.dropFirst())."
    if access == .waiting {
      VStack(alignment: .leading, spacing: 6) {
        Text("Permission requested").font(.caption.weight(.medium)).foregroundStyle(.orange)
        Text(key.title).fixedSize(horizontal: false, vertical: true)
        ViewThatFits(in: .horizontal) {
          HStack { decisions(change, help) }.fixedSize()
          VStack(alignment: .leading) { decisions(change, help) }
        }
      }
    } else {
      Toggle(key.title, isOn: Binding(get: { access == .allowed }, set: change))
        .fixedSize(horizontal: false, vertical: true).help(help)
    }
  }

  @ViewBuilder private func decisions(_ change: @escaping (Bool) -> Void, _ help: String)
    -> some View
  {
    Button("Allow") { change(true) }.help(help)
    Button("Don’t Allow") { change(false) }.help("Deny this request. You can change it later.")
  }
}

struct SetupLink: View {
  var body: some View {
    Link(destination: URL(string: "https://ethansk.github.io/soundpost/")!) {
      Label("Setup and examples", systemImage: "book")
    }.help("Open the Soundpost setup guide in your browser.")
  }
}
