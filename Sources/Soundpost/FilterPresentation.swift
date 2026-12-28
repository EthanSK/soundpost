import SoundpostClient
import SoundpostKit
import SwiftUI

// “Is it on?” has two parts. The host knows who can connect. Only a
// reporting app knows what it actually measured. — GPT-6.3 Astra
enum FilterNotice: Equatable {
  case connecting, setup, connectionsOff, noAccess, failed, silent

  var title: String {
    switch self {
    case .connecting: "Soundpost is connecting…"
    case .setup: "Soundpost isn’t connected"
    case .connectionsOff: "App connections are off"
    case .noAccess: "No app has permission to share levels"
    case .failed: "Can’t receive mic levels"
    case .silent: "No app is sharing mic levels right now"
    }
  }
  var detail: String {
    switch self {
    case .connecting: "Live levels will appear when an app sends them."
    case .setup: "Open Soundpost to check the connection and try again."
    case .connectionsOff: "Turn on Allow app connections in App Access."
    case .noAccess: "Start the filter in your app, then review its requests in App Access."
    case .failed: "Quit and reopen Soundpost to try again."
    case .silent:
      "In Lights Action, check that Microphone and Filter Mac audio are on. If lighting is paused, click Resume."
    }
  }
  var needsAccess: Bool { self == .connectionsOff || self == .noAccess }
}

struct FilterContext {
  let apps: [PlaybackApp]
  let running: Bool
  let connections: Bool
  let issue: Bool

  @MainActor init(_ model: Coordinator) {
    self.init(
      apps: model.report.apps, running: model.running, connections: model.choice.apps,
      issue: model.issue != nil)
  }
  init(apps: [PlaybackApp], running: Bool, connections: Bool, issue: Bool = false) {
    self.apps = apps
    self.running = running
    self.connections = connections
    self.issue = issue
  }

  @MainActor func notice(_ levels: FilterLevels) -> FilterNotice? {
    guard running else { return issue ? .setup : .connecting }
    guard connections else { return .connectionsOff }
    guard apps.contains(where: \.canReportFilter) else { return .noAccess }
    if levels.failed { return .failed }
    return apps.contains { $0.canReportFilter && levels.readings[$0.id] != nil } ? nil : .silent
  }
}

struct FilterNoticeView: View {
  let notice: FilterNotice
  let sections: SettingsSections
  @Environment(\.openWindow) private var openWindow
  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(notice.title).font(.headline)
      Text(notice.detail).foregroundStyle(.secondary)
      if notice.needsAccess || notice == .setup {
        Button(notice.needsAccess ? "Open App Access" : "Open Soundpost") {
          if notice.needsAccess { sections.show(.access) }
          openWindow(id: "soundpost")
        }
      }
    }.fixedSize(horizontal: false, vertical: true)
  }
}

extension FilterReading {
  var totalReduction: Double? {
    guard state.isMeasured, let input, let output else { return nil }
    return max(0, input - output)
  }
  private static let combined = "Removing speaker sound and steady noise."
  private static let other = " Other sound is still coming through."
  static var longestOutcome: String { combined + other }

  var outcome: String {
    if state == .waiting { return "Waiting for playback. The mic level passes through unchanged." }
    if state == .unavailable {
      return "Playback is unavailable. The mic level passes through unchanged."
    }
    guard let amount = totalReduction else { return "No measurement yet." }
    if amount == 0 {
      switch state {
      case .idle: return "The mic is quiet."
      case .clear: return "No speaker sound matched."
      default: return "Nothing removed."
      }
    }
    let speakers = (playbackReduction ?? 0) > 0
    let noise = (noiseReduction ?? 0) > 0
    if !speakers { return "Removing steady background noise." }
    let action = noise ? Self.combined : "Removing speaker sound."
    return state == .mixed ? action + Self.other : action
  }

  // Keep the match result available even when the headline is about
  // steady noise or the measured change rounds down to zero.
  var comparisonDetail: String? {
    switch state {
    case .playback: return "Only speaker sound matched"
    case .clear where (totalReduction ?? 0) > 0: return "No speaker sound matched"
    case .idle where (totalReduction ?? 0) > 0: return "The mic is quiet"
    case .mixed where (playbackReduction ?? 0) == 0: return "Speaker sound and other sound detected"
    default: return nil
    }
  }

  var sourceDescription: String {
    if !state.isMeasured {
      return requested == source
        ? source.label : "Trying \(source.label) instead of \(requested.label)."
    }
    if otherOutput == true {
      return "Using Mac playback. Your Mac is playing through another output."
    }
    if requested != source {
      return "Using \(source.label) while \(requested.label) is unavailable."
    }
    return source.label
  }
  static func amount(_ value: Double) -> String {
    value > 0 && value < 0.05 ? "<0.1 dB" : String(format: "%.1f dB", value)
  }
}

enum FilterStyle {
  static let speaker = Color.mint
  static let noise = Color(red: 1, green: 0.72, blue: 0.39)
  static let remaining = Color(white: 0.78)
  static let scope =
    "This only affects what apps react to. Your mic, calls and recordings stay the same."
}

struct FilterSummary: View {
  let name: String
  let reading: FilterReading
  var showHistoryKey = false
  private func key(_ label: String, amount: Double?, tint: Color, off: Bool = false) -> some View {
    HStack(spacing: 5) {
      Circle().fill(tint).frame(width: 8, height: 8)
      Text(label)
      if let amount {
        Text(off && amount == 0 ? "Off" : FilterReading.amount(amount))
          .foregroundStyle(amount > 0 ? tint : .secondary).monospacedDigit()
      }
    }.font(.callout).fixedSize()
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .firstTextBaseline) {
          Text(name).font(.headline).fixedSize()
          Spacer()
          total
        }
        VStack(alignment: .leading, spacing: 3) {
          Text(name).font(.headline)
          total
        }
      }
      // Reserve enough room for the longer outcome. Measurements arrive
      // five times a second and should never move the graph under the pointer.
      ZStack(alignment: .topLeading) {
        Text(FilterReading.longestOutcome).hidden().accessibilityHidden(true)
        Text(reading.outcome)
      }.fixedSize(horizontal: false, vertical: true)
      if reading.state.isMeasured || showHistoryKey {
        let speakers = key("Speakers", amount: reading.playbackReduction, tint: FilterStyle.speaker)
        let noise = key(
          "Steady noise", amount: reading.noiseReduction, tint: FilterStyle.noise,
          off: !MicrophoneFilterSettings.current.background)
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 16) {
            speakers
            noise
          }
          VStack(alignment: .leading, spacing: 4) {
            speakers
            noise
          }
        }
      }
    }
  }
  @ViewBuilder private var total: some View {
    if let amount = reading.totalReduction {
      Text(amount > 0 ? "\(FilterReading.amount(amount)) less" : "No change")
        .font(.title2.weight(.medium)).monospacedDigit().fixedSize()
        .foregroundStyle(amount > 0 ? Color.primary : Color.secondary)
    }
  }
}

struct FilterSource: View {
  let reading: FilterReading
  var body: some View {
    let details = [
      reading.comparisonDetail, reading.sourceDescription,
      reading.delayMs.map { "\($0) ms delay" },
    ]
    Text(details.compactMap { $0 }.joined(separator: " · "))
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
  }
}
