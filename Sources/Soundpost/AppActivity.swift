import SoundpostKit
import SwiftUI

/// Shows which apps have a subscription open and which contacted Soundpost recently.
/// Both are separate from the saved permissions in the sibling list. A brief request
/// stays visible after the app disconnects, even if it was refused.
///
/// Recent apps show a clock time because a relative time would need a timer to stay
/// correct. The service already removes old entries. — Claude Opus 5.6
struct AppActivity: View {
  @ObservedObject var model: Coordinator
  var compact = false
  @Environment(\.openWindow) private var openWindow

  private var rows: [ClientActivity] { model.report.activity }
  private var collapsedLimit: Int { compact ? 3 : 5 }
  private var visible: [ClientActivity] {
    !compact && model.activityExpanded ? rows : Array(rows.prefix(collapsedLimit))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let message {
        Text(message.text).foregroundStyle(message.problem ? Color.orange : Color.secondary)
      }
      if model.choice.apps && model.running {
        group("Connected now", visible.filter(\.connected))
        group("Last 15 minutes", visible.filter { !$0.connected })
        if rows.count > collapsedLimit { more }
      }
    }
    .font(.callout)
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private func group(_ title: String, _ members: [ClientActivity]) -> some View {
    if !members.isEmpty {
      VStack(alignment: .leading, spacing: 5) {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          .accessibilityAddTraits(.isHeader)
        ForEach(members) { member in
          ActivityRow(name: member.name, lastSeen: member.lastSeen, access: access(member.id))
        }
      }
    }
  }

  private var more: some View {
    Button {
      if compact {
        model.activityExpanded = true
        openWindow(id: "soundpost")
        NSApp.activate(ignoringOtherApps: true)
      } else {
        model.activityExpanded.toggle()
      }
    } label: {
      if !compact && model.activityExpanded {
        Label("Show less", systemImage: "chevron.up")
      } else {
        Label("Show all \(rows.count) apps", systemImage: compact ? "macwindow" : "chevron.down")
      }
    }.controlSize(.small)
      .help(compact ? "See all app activity in the Soundpost window." : "Expand or collapse recent activity.")
  }

  /// A failed permission save comes first because it matters even with connections off.
  /// Its rows stay visible underneath when there are any. — Claude Opus 5.6
  private var message: (text: String, problem: Bool)? {
    if model.report.reason == "storage" {
      return ("Couldn’t read or save app permissions. Reopen Soundpost to try again.", true)
    }
    if !model.choice.apps {
      return (model.report.apps.isEmpty
        ? "Turn this on to let apps ask for access."
        : "Connections are off. Saved permissions still apply when you turn them back on.", false)
    }
    if !model.running { return ("App activity will appear here when Soundpost connects.", false) }
    guard rows.isEmpty else { return nil }
    return (model.report.apps.isEmpty
      ? "Apps appear here when they ask for access." : "No app requests in the last 15 minutes.", false)
  }

  private func access(_ id: String) -> ActivityRow.Access {
    guard let choices = model.report.apps.first(where: { $0.id == id })?.access.values else {
      return .allowed
    }
    if choices.contains(.waiting) { return .waiting }
    return choices.contains(.allowed) ? .allowed : .denied
  }
}

/// Takes plain values so SwiftUI can skip rows that did not change when another part of
/// the report updates. The name gets the spare width and a second line. — Claude Opus 5.6
private struct ActivityRow: View {
  /// Sums up every permission the app has asked for, not the result of its last request.
  /// — Claude Opus 5.6
  enum Access { case allowed, waiting, denied }

  let name: String
  let lastSeen: Date?
  let access: Access

  private var time: String? { lastSeen?.formatted(date: .omitted, time: .shortened) }
  private var note: String? {
    switch access {
    case .allowed: return nil
    case .waiting: return "Waiting for permission"
    case .denied: return "Not allowed"
    }
  }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: time == nil ? "circle.fill" : "clock")
        .font(time == nil ? .system(size: 8) : .caption)
        .foregroundStyle(time == nil ? Color.green : Color.secondary)
        .frame(width: 14)
      VStack(alignment: .leading, spacing: 1) {
        Text(name).font(.body).lineLimit(2).truncationMode(.middle)
        if let note {
          Text(note).font(.caption).foregroundStyle(access == .waiting ? Color.orange : Color.secondary)
        }
      }.frame(maxWidth: .infinity, alignment: .leading)
      if let time { Text(time).monospacedDigit().foregroundStyle(.secondary).fixedSize() }
    }
    .contentShape(Rectangle())
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      [name, time.map { "last contact at \($0)" } ?? "connected now", note]
        .compactMap { $0 }.joined(separator: ", "))
    .help(time == nil
      ? "\(name) has an open subscription."
      : "\(name) contacted Soundpost. A request can appear here even if access was denied.")
  }
}
