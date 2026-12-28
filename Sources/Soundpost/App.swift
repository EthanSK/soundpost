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
    Window("Microphone reduction", id: GraphButton.windowID) {
      FilterGraphWindow(model: coordinator)
    }
    .defaultLaunchBehavior(.suppressed)
    .defaultSize(width: 650, height: 640)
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

  var pendingRequests: Int {
    report.apps.reduce(0) { $0 + $1.access.values.filter { $0 == .waiting }.count }
  }
  let sections = SettingsSections()
  let levels = FilterLevels()
  lazy var filterCheck = FilterCheck(
    defaults: .standard,
    build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
    start: CommandLine.arguments.contains("--check-filter-settings"))
  @Published var choice = ReplyPlaybackChoice.initial
  @Published var meters = PlaybackMeters()
  @Published var report = PlaybackService.Report()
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
  private var zoomMonitor: Any?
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
    _ = filterCheck
    worker.connected = { [weak self] meters in
      DispatchQueue.main.async { self?.meters = meters }
    }
    zoomMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      guard NSApp.modalWindow == nil else { return event }
      return Zoom.handle(event) ? nil : event
    }
    refreshSystem()
    Task { [weak self, stream = worker.changes.stream] in
      for await state in stream {
        guard let self, !self.terminating else { return }
        self.connecting = false
        if self.choice != state.choice { self.choice = state.choice }
        if self.report != state.report { self.report = state.report }
        if self.issue != state.issue { self.issue = state.issue }
        if self.settingsIssue != state.settingsIssue { self.settingsIssue = state.settingsIssue }
        if self.running != state.running {
          self.running = state.running
          if state.running { self.filterCheck.record(connection: true) }
        }
        self.levels.update(active: state.running && state.choice.apps, apps: state.report.apps)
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
  func setTiming(_ id: String, _ timing: PlaybackDip?) {
    worker.queue.async { [worker] in worker.setTiming(id, timing: timing) }
  }
  func refreshHints() { worker.queue.async { [worker] in worker.refreshHints() } }
  func sources(_ rules: [SourceRule]) {
    guard !terminating else { return }
    worker.queue.async { [worker] in worker.sources(rules) }
  }
  func edit(_ id: String, permission: PlaybackPermission? = nil, allowed: Bool = false) {
    guard !terminating else { return }
    worker.queue.async { [worker] in worker.edit(id, permission: permission, allowed: allowed) }
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !terminating else { return .terminateLater }
    terminating = true
    levels.update(active: false, apps: [])
    if let zoomMonitor { NSEvent.removeMonitor(zoomMonitor) }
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
    case .replyActivity: return "Check when Codex is speaking"
    case .playbackMix: return "Read sound levels and adjust delay and volume"
    case .replySettings: return "Change reply lowering and volume"
    }
  }
}

struct Panel: View {
  @ObservedObject var model: Coordinator
  @Environment(\.openWindow) private var openWindow
  @State private var showPermissions = false
  @AppStorage(Zoom.key) private var percent = 100

  var body: some View {
    ViewThatFits(in: .vertical) {
      scaled.fixedSize(horizontal: false, vertical: true)
      ScrollView { scaled }.frame(height: 480)
    }.frame(width: 365).frame(maxHeight: 520)
      .onAppear { model.refreshSystem() }
  }

  private var scaled: some View {
    let scale = CGFloat(Zoom.limit(percent)) / 100
    return ZoomLayout(scale: scale) {
      contents.scaleEffect(scale, anchor: .topLeading)
    }.frame(width: 365)
  }

  private var contents: some View {
    VStack(alignment: .leading, spacing: 12) {
      Button {
        openWindow(id: "soundpost")
        NSApp.activate(ignoringOtherApps: true)
      } label: {
        HStack {
          Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 34, height: 34)
          Text("Soundpost").font(percent > 130 ? .headline : .title2.bold())
          if percent <= 130 { Text(model.version).foregroundStyle(.secondary) }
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
        ConnectionControls(model: model, compact: !showPermissions)
        if !model.report.apps.isEmpty {
          let pending = model.pendingRequests
          DisclosureGroup(isExpanded: $showPermissions) {
            AppPermissions(model: model)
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
      if percent > 130 { SetupLink() }
      HStack {
        if percent <= 130 { SetupLink() }
        Spacer()
        Button("Quit Soundpost") { NSApp.terminate(nil) }.keyboardShortcut("q")
      }.font(.callout)
    }.toggleStyle(.switch).padding(percent > 130 ? 10 : 18)
      .disclosureGroupStyle(DisclosureHeading())
  }
}
