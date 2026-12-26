import AppKit
import ServiceManagement
import SoundpostKit
import SwiftUI

@main struct SoundpostApp: App {
  @NSApplicationDelegateAdaptor(Coordinator.self) var coordinator
  var body: some Scene {
    MenuBarExtra("Soundpost", systemImage: "waveform.path") {
      Panel(model: coordinator)
    }.menuBarExtraStyle(.window)
  }
}

@MainActor final class Coordinator: NSObject, NSApplicationDelegate, ObservableObject {
  @Published var choice = ReplyPlaybackChoice.initial
  @Published var report = PlaybackService.Report()
  @Published var issue: String?
  @Published var running = false
  private(set) var runtime: SoundpostRuntime?
  private var waitingAmount: Int?

  @Published var startAtLogin = SMAppService.mainApp.status == .enabled
  func login(_ on: Bool) {
    do {
      if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
      if SMAppService.mainApp.status == .requiresApproval {
        SMAppService.openSystemSettingsLoginItems()
      }
      issue = nil
    } catch { issue = "Check Soundpost in System Settings → Login Items." }
    startAtLogin = SMAppService.mainApp.status == .enabled
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    // The standalone app waits for old hosts to exit. No polling, priority
    // negotiation or request to stop another app's playback.
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(previousHostExited(_:)),
      name: NSWorkspace.didTerminateApplicationNotification, object: nil)
    connect()
  }
  @objc private func previousHostExited(_ event: Notification) {
    guard runtime == nil,
      let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
      let id = app.bundleIdentifier, ["com.ethansk.LumaBeat", "com.ethansk.HeyChat"].contains(id)
    else { return }
    connect()
  }
  func connect() {
    guard runtime == nil else { return }
    // Older builds predate the exclusive playback lock.
    let id = "com.ethansk.LumaBeat"
    let paths = ["Lights Action", "Light Cue", "Mic Light"].map {
      URL(fileURLWithPath: "/Applications/" + $0 + ".app")
    }
    let candidates =
      paths
      + NSRunningApplication.runningApplications(withBundleIdentifier: id).compactMap(\.bundleURL)
      + [NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)].compactMap { $0 }
    for url in Set(candidates) {
      if let bundle = Bundle(url: url), bundle.bundleIdentifier == id,
        bundle.object(forInfoDictionaryKey: "ReplyPlaybackHostProtocol") == nil
          && bundle.object(forInfoDictionaryKey: "SoundpostClientProtocol") == nil
      {
        issue = "Update Lights Action before starting Soundpost to avoid playing audio twice."
        return
      }
    }
    do {
      let owner = try SoundpostRuntime(waitingAmount: waitingAmount)
      waitingAmount = nil
      runtime = owner
      choice = owner.choice
      owner.onChange = { [weak self] choice, report in
        self?.choice = choice
        self?.report = report
      }
      issue = nil
      running = true
    } catch PlaybackHost.Fault.busy {
      waitingAmount = PlaybackHost.previousReplyAmount() ?? waitingAmount
      issue = "Another app still controls playback. Soundpost will try again when the older app quits."
    } catch { issue = "Couldn’t open the local connection. Check access to Application Support." }
  }
  func save(replies: Bool? = nil, amount: Int? = nil, clients: Bool? = nil) {
    do {
      try runtime?.update(replies: replies, amount: amount, clients: clients)
      issue = nil
    } catch { issue = "Couldn’t save your changes." }
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let runtime else { return .terminateNow }
    runtime.stop { sender.reply(toApplicationShouldTerminate: true) }
    return .terminateLater
  }
}
extension PlaybackPermission {
  var title: String {
    switch self {
    case .lowerSpotify: return "Lower Spotify briefly"
    case .soundLevels: return "Read app sound levels"
    case .replyActivity: return "Detect Codex replies"
    case .playbackMix: return "Read levels and adjust delay and gain"
    case .replySettings: return "Change Spotify reply settings"
    }
  }
}

struct Panel: View {
  @ObservedObject var model: Coordinator
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Image(systemName: "waveform.path").font(.title).foregroundStyle(.teal)
        Text("Soundpost").font(.title2.bold())
        Spacer()
        Text(model.running ? "On this Mac" : "Waiting").font(.caption).foregroundStyle(.secondary)
      }
      if let issue = model.issue {
        Text(issue).fixedSize(horizontal: false, vertical: true).foregroundStyle(.orange)
        if !model.running { Button("Try again", action: model.connect) }
      }
      Toggle("Open at login", isOn: Binding(get: { model.startAtLogin }, set: model.login))
      if model.running {
        Divider()
        Toggle(
          "Lower Spotify during Codex replies",
          isOn: Binding(get: { model.choice.enabled }, set: { model.save(replies: $0) })
        )
        .help("Lower the music during replies, then fade back to the original volume.")
        if model.choice.enabled {
          Stepper(
            "Lower by \(model.choice.amount) dB",
            value: Binding(get: { model.choice.amount }, set: { model.save(amount: $0) }),
            in: ReplyPlaybackChoice.amounts)
          if !AXIsProcessTrusted() {
            Button("Open Accessibility settings") {
              if let url = URL(
                string:
                  "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
              {
                NSWorkspace.shared.open(url)
              }
            }
            Text("Allow Soundpost to check the call controls.").font(.caption)
          }
        }
        Divider()
        Toggle(
          "Allow app connections",
          isOn: Binding(get: { model.choice.apps }, set: { model.save(clients: $0) })
        )
        .help(
          "Each app needs your permission for each action. Turning this off stops all subscriptions."
        )
        if model.report.state == "unavailable" {
          Text("App connections unavailable").foregroundStyle(.orange)
        }
        if model.report.apps.isEmpty {
          Text("Apps appear here when they ask for access. Audio stays on this Mac.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
          ScrollView {
            VStack(alignment: .leading, spacing: 12) {
              ForEach(model.report.apps) { app in
                VStack(alignment: .leading, spacing: 6) {
                  HStack {
                    Text(app.name).fontWeight(.semibold).lineLimit(1)
                    Spacer()
                    Button("Forget") { model.runtime?.forget(app.id) }.font(.caption)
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
                          set: { model.runtime?.choose(app.id, key, $0) })
                      )
                      .disabled(!model.choice.apps)
                      if access == .waiting {
                        Text("Waiting for permission").font(.caption).foregroundStyle(.secondary)
                      }
                    }
                  }
                }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
              }
            }
          }.frame(
            height: min(
              265, CGFloat(model.report.apps.reduce(0) { $0 + 70 + $1.access.count * 51 })))
        }
      }
      Divider()
      HStack {
        Link(
          "Setup and examples", destination: URL(string: "https://ethansk.github.io/soundpost/")!)
        Spacer()
        Button("Quit Soundpost") { NSApp.terminate(nil) }.keyboardShortcut("q")
      }.font(.callout)
    }.toggleStyle(.switch).padding(18).frame(width: 365)
  }
}
