import SoundpostKit
import SwiftUI

/// Keep activity distinct from the permission switches. A brief request is
/// visible even if the caller disconnected before the window opened.
struct AppActivity: View {
  @ObservedObject var model: Coordinator
  var compact = false
  private var expanded: Bool { model.activityExpanded }
  @Environment(\.openWindow) private var openWindow

  private var rows: [ClientActivity] { model.report.activity }
  private var limit: Int { compact ? 3 : (expanded ? Int.max : 5) }

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      if !model.choice.apps {
        Text("Connections are off. Saved permissions still apply when you turn them back on.")
      } else if !model.running {
        Text("App activity will appear here when Soundpost connects.")
      } else if model.report.reason == "storage" {
        Text("App access is unavailable. Check Soundpost’s saved permissions.").foregroundStyle(.orange)
      } else if rows.isEmpty {
        Text("No app requests in the last 15 minutes.")
      } else {
        HStack {
          Text("App activity").fontWeight(.semibold)
          Spacer()
          Text("Last 15 minutes")
        }
        ForEach(rows.prefix(limit)) { row in
          HStack(spacing: 8) {
            Image(systemName: row.connected ? "circle.fill" : "clock")
              .font(.system(size: row.connected ? 8 : 11)).frame(width: 12)
              .foregroundStyle(row.connected ? Color.green : Color.secondary)
              .accessibilityHidden(true)
            Text(row.name).font(.body).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if let date = row.lastSeen {
              Text("Last seen \(date.formatted(date: .omitted, time: .standard))")
                .monospacedDigit().fixedSize()
            } else {
              Text("Connected").fontWeight(.medium).foregroundStyle(.green)
            }
          }.accessibilityElement(children: .combine)
            .help(row.connected ? "\(row.name) has an open subscription." :
                    "\(row.name) contacted Soundpost. A request can appear here even if access was denied.")
        }
        if compact && rows.count > limit {
          Button("Show all \(rows.count) apps") {
            model.activityExpanded = true
            openWindow(id: "soundpost")
            NSApp.activate(ignoringOtherApps: true)
          }.help("Open the Soundpost window to see more activity.")
        } else if !compact && rows.count > 5 {
          Button(expanded ? "Show fewer" : "Show all \(rows.count) apps") { model.activityExpanded.toggle() }
            .help("Expand or collapse the list of recent apps.")
        }
      }
    }
    .font(.callout).foregroundStyle(.secondary)
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
