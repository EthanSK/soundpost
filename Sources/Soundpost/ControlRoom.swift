import AppKit
import SoundpostKit
import SwiftUI

struct ControlRoom: View {
  @ObservedObject var model: Coordinator
  private let amber = Color(red: 1, green: 0.72, blue: 0.39)

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Image(nsImage: NSApp.applicationIconImage).resizable()
          .frame(width: 68, height: 68).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 5) {
          Text("Soundpost").font(.system(size: 32, weight: .semibold, design: .serif))
          Label(model.running ? "Running on this Mac" : "Waiting for playback control",
                systemImage: model.running ? "waveform" : "clock")
            .foregroundStyle(amber).font(.callout.weight(.medium))
        }
        Spacer()
        Text(model.version).monospacedDigit().foregroundStyle(.secondary)
      }.padding(.horizontal, 26).padding(.top, 16).padding(.bottom, 10)
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          ConnectionNotice(model: model)
          GroupBox {
            VStack(alignment: .leading, spacing: 10) {
              ReplyControls(model: model).disabled(!model.editable)
              Text("Short mute sounds usually leave the music alone. After a reply, Spotify fades back to its original volume.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
          } label: {
            Label("Spotify", systemImage: "music.note").foregroundStyle(amber)
          }
          GroupBox {
            VStack(alignment: .leading, spacing: 12) {
              ConnectionControls(model: model).disabled(!model.editable)
              AppPermissions(model: model).disabled(!model.editable)
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
          } label: {
            Label("App Access", systemImage: "app.connected.to.app.below.fill").foregroundStyle(amber)
          }
        }.padding(.horizontal, 32).padding(.vertical, 8)
      }
      HStack {
        LoginControl(model: model)
        Spacer()
        SetupLink()
      }.padding(.horizontal, 32).padding(.vertical, 12)
    }
    .toggleStyle(.switch).tint(amber)
    .frame(minWidth: 500, minHeight: 400)
    .background {
      ZStack {
        LinearGradient(colors: [Color(red: 0.27, green: 0.115, blue: 0.067),
                                Color(red: 0.106, green: 0.075, blue: 0.075)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
        // Static string lines echo the instrument on the icon without implying a live meter.
        Canvas { context, size in
          for n in 0..<16 {
            let y = 35 + CGFloat(n) * 4
            var path = Path()
            path.move(to: CGPoint(x: size.width * 0.42, y: y))
            path.addCurve(to: CGPoint(x: size.width, y: y - 9),
                          control1: CGPoint(x: size.width * 0.69, y: y + 120),
                          control2: CGPoint(x: size.width * 0.75, y: 95 - 9 * CGFloat(n)))
            context.stroke(path, with: .linearGradient(
              Gradient(colors: [.clear, amber.opacity(0.23), .clear]),
              startPoint: CGPoint(x: size.width * 0.55, y: 0),
              endPoint: CGPoint(x: size.width, y: 0)), lineWidth: 0.8)
          }
        }.accessibilityHidden(true)
      }.ignoresSafeArea()
    }.preferredColorScheme(.dark)
  }
}

struct ConnectionNotice: View {
  @ObservedObject var model: Coordinator
  var body: some View {
    if let error = model.settingsIssue { Text(error).foregroundStyle(.orange) }
    if let issue = model.issue {
      HStack(spacing: 12) {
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
        .help("Open Soundpost when you log in to your Mac.")
      if let error = model.loginIssue { Text(error).foregroundStyle(.orange) }
    }
  }
}

struct ReplyControls: View {
  @ObservedObject var model: Coordinator
  private var toggle: some View {
    Toggle("Lower Spotify during Codex replies",
           isOn: Binding(get: { model.choice.enabled }, set: { model.save(replies: $0) }))
      .help("Lower the music during replies, then fade back to the original volume.")
  }

  private var amount: some View {
      Stepper("Lower by \(model.choice.amount) dB",
              value: Binding(get: { model.choice.amount }, set: { model.save(amount: $0) }),
              in: ReplyPlaybackChoice.amounts)
        .help("A higher number makes Spotify quieter during replies.")
  }

  private var accessibility: some View {
        Button {
          if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
          }
        } label: {
          Label("Open Accessibility settings", systemImage: "accessibility")
        }.help("Allow Soundpost to check the call controls.")
  }

  private var explanation: some View {
    Text("Allow Soundpost to check the call controls.").font(.caption)
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack { toggle.fixedSize(); Spacer(); amount.fixedSize() }
      VStack(alignment: .leading, spacing: 10) { toggle; amount }
    }
    if model.choice.enabled && !AXIsProcessTrusted() {
      ViewThatFits(in: .horizontal) {
        HStack { accessibility.fixedSize(); explanation.fixedSize() }
        VStack(alignment: .leading, spacing: 6) { accessibility; explanation }
      }
    }
  }
}

struct ConnectionControls: View {
  @ObservedObject var model: Coordinator
  var compact = false
  var body: some View {
    Toggle("Allow app connections",
           isOn: Binding(get: { model.choice.apps }, set: { model.save(clients: $0) }))
      .help("Each app needs your permission for each action. Turning this off stops all subscriptions.")
    AppActivity(model: model, compact: compact)
  }
}

struct AppPermissions: View {
  @ObservedObject var model: Coordinator
  var header = true
  var body: some View {
    if header && !model.report.apps.isEmpty {
      Text("App permissions").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    ForEach(model.report.apps) { app in
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(app.name).fontWeight(.semibold).lineLimit(1)
          Spacer()
          Button("Forget") { model.edit(app.id) }.font(.caption)
            .help("Remove this app and its permissions.")
        }
        Text(app.team.isEmpty ? "This build · " + String(app.id.prefix(10)) : "Developer team " + app.team)
          .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        ForEach(PlaybackPermission.allCases, id: \.self) { key in
          if let access = app.access[key] {
            Toggle(key.title, isOn: Binding(
              get: { access == .allowed },
              set: { model.edit(app.id, permission: key, allowed: $0) }))
              .disabled(!model.choice.apps)
              .help("Allow \(app.name) to \(key.title.prefix(1).lowercased() + key.title.dropFirst()).")
            if access == .waiting {
              Text("Waiting for permission").font(.caption).foregroundStyle(.secondary)
            }
          }
        }
      }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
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
