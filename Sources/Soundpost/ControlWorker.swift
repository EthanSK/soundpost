import AppKit
import SoundpostKit

// “Make sure it doesn't freeze.” Keep signature validation, disk, Core Audio and the
// service queue off the window thread, including during launch and handover.
final class ControlWorker: @unchecked Sendable {
  let queue = DispatchQueue(label: "dev.soundpost.controls", qos: .userInitiated)
  struct State: Equatable {
    let choice: ReplyPlaybackChoice
    let report: PlaybackService.Report
    let issue: String?
    let settingsIssue: String?
    let running: Bool
    let editable: Bool
  }
  // A window being dragged or asleep needs only the newest complete state.
  let changes = AsyncStream.makeStream(of: State.self, bufferingPolicy: .bufferingNewest(1))
  private var preferences: SoundpostPreferences?
  var connected: ((PlaybackMeters) -> Void)?
  private var runtime: SoundpostRuntime?
  private var choice = ReplyPlaybackChoice.initial
  private var report = PlaybackService.Report()
  private var issue: String?
  private var settingsIssue: String?
  private var running = false
  private func publish() {
    dispatchPrecondition(condition: .onQueue(queue))
    changes.continuation.yield(
      State(
        choice: choice, report: report, issue: issue,
        settingsIssue: settingsIssue, running: running, editable: running || preferences != nil))
  }
  func stop(_ done: @escaping () -> Void) {
    changes.continuation.finish()
    guard let runtime else {
      done()
      return
    }
    runtime.stop(done)
  }
  func connect() {
    guard runtime == nil else { return }
    defer { publish() }
    do {
      let store = try preferences ?? SoundpostPreferences()
      choice = try store.read()
      preferences = store
      settingsIssue = nil
      do { report.apps = try store.permissions() } catch {
        settingsIssue = "Couldn’t read the saved app permissions."
      }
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
      let owner = try SoundpostRuntime(
        holding: lease, waitingAmount: choice.amount, callbackQueue: queue)
      connected?(owner.meters)
      self.preferences = nil
      runtime = owner
      choice = owner.choice
      owner.onChange = { [weak self] choice, report in
        self?.choice = choice
        self?.report = report
        self?.publish()
      }
      issue = nil
      running = true
    } catch PlaybackHost.Fault.busy {
      issue =
        "Another app controls playback. Changes are saved now and take effect when it quits and Soundpost connects."
    } catch { issue = "Couldn’t open the local connection. Check access to Application Support." }
  }
  func save(replies: Bool? = nil, amount: Int? = nil, clients: Bool? = nil) {
    defer { if runtime == nil || settingsIssue != nil { publish() } }
    do {
      if let runtime {
        try runtime.update(replies: replies, amount: amount, clients: clients)
      } else if let preferences {
        choice = try preferences.save(replies: replies, amount: amount, clients: clients)
      } else {
        throw PlaybackHost.Fault.storage
      }
      settingsIssue = nil
    } catch { settingsIssue = "Couldn’t save your changes." }
  }
  func setTiming(_ id: String, timing: PlaybackDip?) { runtime?.setTiming(id, timing: timing) }
  func refreshHints() { runtime?.refreshHints() }
  func sources(_ rules: [SourceRule]) {
    defer { publish() }
    do {
      if let runtime { try runtime.updateSources(rules) }
      else if let preferences {
        choice = try preferences.save(replies: nil, amount: nil, clients: nil, sources: rules)
      }
      settingsIssue = nil
    } catch { settingsIssue = "Couldn’t save these audio sources. Check your settings and try again." }
  }
  func edit(_ id: String, permission: PlaybackPermission? = nil, allowed: Bool = false) {
    if let runtime {
      if let permission { runtime.choose(id, permission, allowed) } else { runtime.forget(id) }
      return
    }
    defer { publish() }
    do {
      guard let preferences else { throw PlaybackHost.Fault.storage }
      try preferences.edit(id, permission: permission, allowed: allowed)
      report.apps = try preferences.permissions()
      settingsIssue = nil
    } catch { settingsIssue = "Couldn’t save the app permissions." }
  }
}
