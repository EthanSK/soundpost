import AppKit
import ServiceManagement
import SoundpostKit
import SwiftUI

@main struct SoundpostApp: App {
  @NSApplicationDelegateAdaptor(Coordinator.self) var coordinator
  var body: some Scene {
    // The Dock and menu bar open one control window for the shared audio engine.
    // Closing the window must leave playback and all subscribers running. — GPT-6.3 Astra
    Window("Soundpost", id: "soundpost") {
      ControlRoom(model: coordinator)
    }
    .windowStyle(.hiddenTitleBar)
    .defaultSize(width: 610, height: 520)
    .windowResizability(.contentMinSize)
    MenuBarExtra("Soundpost", systemImage: "waveform.path") {
      Panel(model: coordinator)
    }.menuBarExtraStyle(.window)
  }
}

@MainActor final class Coordinator: NSObject, NSApplicationDelegate, ObservableObject {
  var version: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  @Published var choice = ReplyPlaybackChoice.initial
  @Published var report = PlaybackService.Report()
  @Published var activityExpanded = false
  @Published var issue: String?
  @Published var loginIssue: String?
  @Published var settingsIssue: String?
  @Published private var preferences: SoundpostPreferences?
  var editable: Bool { running || preferences != nil }
  @Published var running = false
  private(set) var runtime: SoundpostRuntime?

  @Published var startAtLogin = SMAppService.mainApp.status == .enabled
  func login(_ on: Bool) {
    do {
      if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
      if SMAppService.mainApp.status == .requiresApproval {
        SMAppService.openSystemSettingsLoginItems()
      }
      loginIssue = nil
    } catch { loginIssue = "Check Soundpost in System Settings → Login Items." }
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
    do {
      let store = try preferences ?? SoundpostPreferences()
      choice = try store.read()
      preferences = store
      settingsIssue = nil
      do { report.apps = try store.permissions() }
      catch { settingsIssue = "Couldn’t read the saved app permissions." }
    } catch PlaybackHost.Fault.busy {
      issue = "Another copy of Soundpost is already running."
      return
    } catch {
      issue = "Couldn’t read Soundpost settings. Check access to Application Support."
      return
    }
    guard let preferences else { return }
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
      let lease = try PlaybackHost(preferences: preferences)
      let owner = try SoundpostRuntime(holding: lease, waitingAmount: choice.amount)
      self.preferences = nil
      runtime = owner
      choice = owner.choice
      owner.onChange = { [weak self] choice, report in
        self?.choice = choice
        self?.report = report
      }
      issue = nil
      running = true
    } catch PlaybackHost.Fault.busy {
      issue = "Another app controls playback. Changes are saved now and take effect when it quits and Soundpost connects."
    } catch { issue = "Couldn’t open the local connection. Check access to Application Support." }
  }
  func save(replies: Bool? = nil, amount: Int? = nil, clients: Bool? = nil) {
    do {
      if let runtime {
        try runtime.update(replies: replies, amount: amount, clients: clients)
      } else if let preferences {
        choice = try preferences.save(replies: replies, amount: amount, clients: clients)
      } else { throw PlaybackHost.Fault.storage }
      settingsIssue = nil
    } catch { settingsIssue = "Couldn’t save your changes." }
  }
  func edit(_ id: String, permission: PlaybackPermission? = nil, allowed: Bool = false) {
    if let runtime {
      if let permission { runtime.choose(id, permission, allowed) } else { runtime.forget(id) }
      return
    }
    do {
      guard let preferences else { throw PlaybackHost.Fault.storage }
      try preferences.edit(id, permission: permission, allowed: allowed)
      report.apps = try preferences.permissions()
      settingsIssue = nil
    } catch { settingsIssue = "Couldn’t save the app permissions." }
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
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Button {
        openWindow(id: "soundpost")
        NSApp.activate(ignoringOtherApps: true)
      } label: {
        HStack {
          Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 34, height: 34)
          Text("Soundpost").font(.title2.bold())
          Text(model.version).foregroundStyle(.secondary)
          Spacer()
          Image(systemName: "macwindow")
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).help("Open Soundpost")
      ConnectionNotice(model: model)
      LoginControl(model: model)
      if model.editable {
        Divider()
        ReplyControls(model: model)
        Divider()
        ConnectionControls(model: model, compact: true)
        if !model.report.apps.isEmpty {
          let pending = model.report.apps.reduce(0) {
            $0 + $1.access.values.filter { $0 == .waiting }.count
          }
          DisclosureGroup {
            ScrollView { AppPermissions(model: model, header: false) }
              .frame(height: min(200, CGFloat(model.report.apps.reduce(0) {
                $0 + 70 + $1.access.count * 51
              })))
          } label: {
            HStack {
              Text("App permissions")
              Spacer()
              if pending > 0 {
                Text("\(pending) waiting").font(.callout).foregroundStyle(.orange)
              }
            }
          }.help("Review requests and change what each app can do.")
        }
      }
      Divider()
      HStack {
        SetupLink()
        Spacer()
        Button("Quit Soundpost") { NSApp.terminate(nil) }.keyboardShortcut("q")
      }.font(.callout)
    }.toggleStyle(.switch).padding(18).frame(width: 365)
  }
}
