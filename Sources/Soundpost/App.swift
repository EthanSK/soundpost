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
    .defaultSize(width: 660, height: 680)
    .windowResizability(.automatic)
    .windowBackgroundDragBehavior(.enabled)
    .commands { ZoomCommands() }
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
  @Published var editable = false
  @Published var running = false
  @Published var startAtLogin = false
  @Published var checkingLogin = true
  @Published var trusted: Bool?
  private let worker = ControlWorker()
  private let system = DispatchQueue(label: "dev.soundpost.system", qos: .utility)
  private var connecting = false
  private var retryRequested = false
  private var terminating = false
  private var refreshing = false
  private var changingLogin = false

  func login(_ on: Bool) {
    guard !checkingLogin else { return }
    changingLogin = true
    checkingLogin = true
    system.async { [weak self] in
      let service = SMAppService.mainApp
      var errorMessage: String?
      do {
        if on { try service.register() } else { try service.unregister() }
      } catch { errorMessage = "Check Soundpost in System Settings → Login Items." }
      let status = service.status
      let result = errorMessage
      DispatchQueue.main.async {
        guard let self else { return }
        self.changingLogin = false
        self.loginIssue = result
        self.startAtLogin = status == .enabled
        self.checkingLogin = false
        if status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
      }
    }
  }
  // Check once on return from System Settings, never during view layout.
  func refreshSystem() {
    guard !refreshing, !terminating else { return }
    refreshing = true
    system.async { [weak self] in
      let trusted = AXIsProcessTrusted()
      let login = SMAppService.mainApp.status == .enabled
      DispatchQueue.main.async {
        guard let self else { return }
        self.refreshing = false
        if self.trusted != trusted { self.trusted = trusted }
        guard !self.changingLogin else { return }
        if self.startAtLogin != login { self.startAtLogin = login }
        if self.checkingLogin { self.checkingLogin = false }
      }
    }
  }
  func applicationDidBecomeActive(_ notification: Notification) { refreshSystem() }
  func applicationDidFinishLaunching(_ notification: Notification) {
    refreshSystem()
    Task { [weak self, stream = worker.changes.stream] in
      for await state in stream {
        guard let self, !self.terminating else { return }
        self.connecting = false
        if self.choice != state.choice { self.choice = state.choice }
        if self.report != state.report { self.report = state.report }
        if self.issue != state.issue { self.issue = state.issue }
        if self.settingsIssue != state.settingsIssue { self.settingsIssue = state.settingsIssue }
        if self.running != state.running { self.running = state.running }
        if self.editable != state.editable { self.editable = state.editable }
        if self.retryRequested {
          self.retryRequested = false
          if !self.running { self.connect() }
        }
      }
    }
    // The standalone app waits for old hosts to exit. No polling, priority
    // negotiation or request to stop another app's playback.
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(previousHostExited(_:)),
      name: NSWorkspace.didTerminateApplicationNotification, object: nil)
    connect()
  }
  @objc private func previousHostExited(_ event: Notification) {
    guard !running,
      let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
      let id = app.bundleIdentifier, ["com.ethansk.LumaBeat", "com.ethansk.HeyChat"].contains(id)
    else { return }
    connect()
  }
  func connect() {
    guard !running, !terminating else { return }
    if connecting {
      retryRequested = true
      return
    }
    connecting = true
    worker.queue.async { [worker] in worker.connect() }
  }
  func save(replies: Bool? = nil, amount: Int? = nil, clients: Bool? = nil) {
    guard !terminating else { return }
    worker.queue.async { [worker] in worker.save(replies: replies, amount: amount, clients: clients)
    }
  }
  func edit(_ id: String, permission: PlaybackPermission? = nil, allowed: Bool = false) {
    guard !terminating else { return }
    worker.queue.async { [worker] in worker.edit(id, permission: permission, allowed: allowed) }
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !terminating else { return .terminateLater }
    terminating = true
    worker.queue.async { [worker] in
      worker.stop { DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) } }
    }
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
  @State private var showPermissions = false

  var body: some View {
    ViewThatFits(in: .vertical) {
      contents.fixedSize(horizontal: false, vertical: true)
      ScrollView { contents }.frame(height: 480)
    }.frame(width: 365).frame(maxHeight: 520)
      .onAppear { model.refreshSystem() }
  }

  private var contents: some View {
    VStack(alignment: .leading, spacing: 12) {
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
          DisclosureGroup(isExpanded: $showPermissions) {
            AppPermissions(model: model, header: false)
              .disabled(!model.editable)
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
