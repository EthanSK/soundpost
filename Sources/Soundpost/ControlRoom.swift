import AppKit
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
    .toggleStyle(.switch).tint(amber)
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
        if model.choice.enabled {
          Text(
            "Short mute sounds usually leave the music alone. Spotify fades back in after each reply."
          )
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
      }
      section("App Access", "app.connected.to.app.below.fill", narrow) {
        ConnectionControls(model: model)
        if !model.report.apps.isEmpty {
          Divider()
          AppPermissions(model: model)
        }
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
    .overlay(RoundedRectangle(cornerRadius: 15).stroke(.white.opacity(0.09)))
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
    .help("Lower the music during replies, then fade back to the original volume.")
  }

  private var amount: some View {
    Stepper(
      "Lower by \(model.choice.amount) dB",
      value: Binding(get: { model.choice.amount }, set: { model.save(amount: $0) }),
      in: ReplyPlaybackChoice.amounts
    )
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
    AppActivity(model: model, compact: compact)
  }
}

struct AppPermissions: View {
  @ObservedObject var model: Coordinator
  var header = true
  @State private var removing: PlaybackApp?
  private func forget(_ app: PlaybackApp) -> some View {
    Button("Forget") { removing = app }.font(.caption).fixedSize()
      .help("Remove this app and its permissions.")
  }

  var body: some View {
    if header && !model.report.apps.isEmpty {
      Text("App permissions").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    VStack(alignment: .leading, spacing: 10) {
      ForEach(model.report.apps) { app in
        VStack(alignment: .leading, spacing: 6) {
          ViewThatFits(in: .horizontal) {
            HStack {
              Text(app.name).fontWeight(.semibold).fixedSize()
              Spacer(minLength: 8)
              forget(app)
            }
            VStack(alignment: .leading, spacing: 6) {
              Text(app.name).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
              forget(app)
            }
          }
          Text(
            app.team.isEmpty
              ? "This build · " + String(app.id.prefix(10)) : "Developer team " + app.team
          )
          .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
          ForEach(PlaybackPermission.allCases, id: \.self) { key in
            if let access = app.access[key] {
              Toggle(
                key.title,
                isOn: Binding(
                  get: { access == .allowed },
                  set: { model.edit(app.id, permission: key, allowed: $0) })
              )
              .fixedSize(horizontal: false, vertical: true)
              .disabled(!model.choice.apps)
              .help(
                "Allow \(app.name) to \(key.title.prefix(1).lowercased() + key.title.dropFirst()).")
              if access == .waiting {
                Text("Waiting for permission").font(.caption.weight(.medium)).foregroundStyle(
                  .orange
                ).foregroundStyle(.secondary)
              }
            }
          }
        }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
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

struct SetupLink: View {
  var body: some View {
    Link(destination: URL(string: "https://ethansk.github.io/soundpost/")!) {
      Label("Setup and examples", systemImage: "book")
    }.help("Open the Soundpost setup guide in your browser.")
  }
}
