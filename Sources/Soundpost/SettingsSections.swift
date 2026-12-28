import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
  case spotify = "Spotify"
  case sources = "Audio Sources"
  case mic = "Filter Mac audio"
  case access = "App Access"
  case chimes = "Short sounds"

  var id: Self { self }
  var icon: String {
    switch self {
    case .spotify: "music.note"
    case .sources: "waveform"
    case .mic: "mic"
    case .access: "app.connected.to.app.below.fill"
    case .chimes: "bell"
    }
  }
  var shortcut: String {
    switch self {
    case .sources: "Sources"
    case .mic: "Mic"
    case .chimes: "Chimes"
    default: rawValue
    }
  }
  var help: String {
    switch self {
    case .spotify: "Jump to Spotify settings."
    case .sources: "Jump to audio sources and meters."
    case .mic: "Show microphone levels and filtering."
    case .access: "Review connections, requests and permissions."
    case .chimes: "Jump to short sound notifications."
    }
  }
}

// “Collapse all” affects the view for this app session only. Keep it independent
// of the audio host, the individual source preferences and their drafts. — GPT-6.3 Astra
@MainActor @Observable final class SettingsSections {
  private var folded: Set<SettingsSection> = []
  var allClosed: Bool { folded.count == SettingsSection.allCases.count }
  var allOpen: Bool { folded.isEmpty }

  func isOpen(_ section: SettingsSection) -> Bool { !folded.contains(section) }
  func set(_ section: SettingsSection, open: Bool) {
    if open { folded.remove(section) } else { folded.insert(section) }
  }
  func setAll(open: Bool) { folded = open ? [] : Set(SettingsSection.allCases) }

  func binding(_ section: SettingsSection) -> Binding<Bool> {
    Binding(get: { self.isOpen(section) }, set: { self.set(section, open: $0) })
  }
}

struct SettingsNavigation: View {
  let sections: SettingsSections
  let appCount: Int
  let compact: Bool
  let jump: (SettingsSection) -> Void

  private var links: some View {
    ForEach(SettingsSection.allCases) { section in
      let title = section == .access ? "\(section.shortcut) (\(appCount))" : section.shortcut
      Button {
        sections.set(section, open: true)
        jump(section)
      } label: {
        Label(title, systemImage: section.icon)
          .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
          .contentShape(Rectangle())
      }.help(section.help)
    }
  }

  @ViewBuilder private var foldButtons: some View {
    Button("Collapse all", systemImage: "arrow.down.right.and.arrow.up.left") {
      sections.setAll(open: false)
    }
    .disabled(sections.allClosed)
    .help("Collapse all settings sections. Audio keeps playing.")
    Button("Expand all", systemImage: "arrow.up.left.and.arrow.down.right") {
      sections.setAll(open: true)
    }
    .disabled(sections.allOpen).help("Show all settings sections.")
  }

  var body: some View {
    if compact {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) {
          Menu("Sections") { links }.fixedSize()
          foldButtons
          GraphButton()
        }.fixedSize()
        HStack(spacing: 8) {
          Menu("Sections") { links }.fixedSize()
          Group { foldButtons }.labelStyle(.titleOnly)
          GraphButton().labelStyle(.iconOnly)
        }.controlSize(.small)
      }.padding(.horizontal, 10).padding(.bottom, 6)
    } else {
      VStack(alignment: .leading, spacing: 10) {
        VStack(alignment: .leading, spacing: 6) { foldButtons }
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: 5) {
            links
            Divider().padding(.vertical, 4)
            GraphButton()
          }.buttonStyle(.plain).frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .font(.callout).padding(12).frame(width: 150)
      .background(.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
      .padding(.leading, 12).padding(.vertical, 8)
    }
  }
}

// Keep controls mounted, including unapplied channel choices, when a panel
// folds. Closed controls take no space, clicks, focus or VoiceOver stops. — GPT-6.3 Astra
struct SettingsCard<Content: View>: View {
  let section: SettingsSection
  @Binding var expanded: Bool
  let narrow: Bool
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      DisclosureGroup(isExpanded: $expanded) {
        EmptyView()
      } label: {
        Label(section.rawValue, systemImage: section.icon).font(.headline)
      }.disclosureGroupStyle(DisclosureHeading(inset: narrow ? 10 : 16))
        .foregroundStyle(Color(red: 1, green: 0.72, blue: 0.39))
        .help(expanded ? "Collapse \(section.rawValue)." : "Expand \(section.rawValue).")
      VStack(alignment: .leading, spacing: 12) { content }
        .padding(.horizontal, narrow ? 10 : 16)
        .padding(.top, 4).padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: expanded ? nil : 0, alignment: .top)
        .clipped().opacity(expanded ? 1 : 0)
        .allowsHitTesting(expanded).disabled(!expanded)
        .accessibilityElement(children: expanded ? .contain : .ignore)
        .accessibilityHidden(!expanded)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 15))
    .overlay(
      RoundedRectangle(cornerRadius: 15).stroke(.white.opacity(0.09)).allowsHitTesting(false)
    )
  }
}
