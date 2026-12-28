import SwiftUI

/// A caret, its title and the space across the heading should all respond to one
/// click. The default Mac style accepted clicks on the tiny arrow alone. Keep the
/// controls revealed below outside the button so using one never folds the group.
/// Found and fixed by GPT-6.3 Astra with Claude Opus 5.6.
struct DisclosureHeading: DisclosureGroupStyle {
  var inset: CGFloat = 0
  func makeBody(configuration: Configuration) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        configuration.isExpanded.toggle()
      } label: {
        HStack(spacing: 5) {
          Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.forward")
            .font(.caption.weight(.bold))
            .frame(width: 12, height: 16)
            .accessibilityHidden(true)
          configuration.label
        }
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .padding(.horizontal, inset)
        .padding(.vertical, inset == 0 ? 0 : 6)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityRepresentation {
        DisclosureGroup(isExpanded: configuration.$isExpanded) {
          EmptyView()
        } label: {
          configuration.label
        }
        .disclosureGroupStyle(.automatic)
      }
      if configuration.isExpanded {
        configuration.content
      }
    }
  }
}
