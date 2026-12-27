import AppKit
import SwiftUI

/// Development install only. Keep scalar counts in memory. Persist the original
/// deadline so relaunching an app never restarts its three-hour check.
@MainActor final class FilterCheck: NSObject, ObservableObject {
  @Published private(set) var deadline: Date?
  @Published private(set) var changes = 0
  @Published private(set) var connections = 0
  private var expiry: Timer?
  private let defaults: UserDefaults
  private let build: String
  private static let key = "localFilterCheck"
  init(defaults: UserDefaults, build: String, start: Bool, now: Date = Date()) {
    self.defaults = defaults
    self.build = build
    super.init()
    if let saved = defaults.dictionary(forKey: Self.key), saved["build"] as? String == build {
      deadline = saved["end"] as? Date
    } else if start {
      let end = now.addingTimeInterval(3 * 3600)
      defaults.set(["build": build, "end": end], forKey: Self.key)
      deadline = end
    }
    guard let deadline else { return }
    guard deadline > now else {
      stop()
      return
    }
    expiry = Timer.scheduledTimer(
      withTimeInterval: deadline.timeIntervalSince(now),
      repeats: false
    ) { [weak self] _ in
      Task { @MainActor in self?.stop() }
    }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
  }
  @objc private func woke() { expire(at: Date()) }
  func expire(at time: Date) {
    if let deadline, time >= deadline { stop() }
  }
  func record(connection: Bool) {
    expire(at: Date())
    guard deadline != nil else { return }
    if connection { connections += 1 } else { changes += 1 }
  }
  func stop() {
    expiry?.invalidate()
    expiry = nil
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    defaults.set(["build": build], forKey: Self.key)
    changes = 0
    connections = 0
    deadline = nil
  }
}

struct FilterCheckView: View {
  @ObservedObject var check: FilterCheck
  var body: some View {
    if let end = check.deadline {
      Divider()
      Text("Checking filter settings until \(end, style: .time)")
      Text("Playback connections: \(check.connections)\nSettings changes: \(check.changes)")
        .font(.caption).foregroundStyle(.secondary)
      Button("Stop and clear") { check.stop() }
    }
  }
}
