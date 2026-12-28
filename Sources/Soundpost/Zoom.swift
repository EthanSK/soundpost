import AppKit
import SwiftUI

// “Zoom in and out” changes the controls, independently of the native window size.
enum Zoom {
  static let key = "WindowZoomPercent"
  static let range = 75...175
  static let step = 10
  // Agentic Mouse sends physical Command-Shift-= for “zoom in”. AppKit
  // can resolve that as either "+" or "=" depending on the keyboard layout.
  // Consume one local key down so the menu never applies the same step twice.
  static func handle(_ event: NSEvent, defaults: UserDefaults = .standard) -> Bool {
    guard event.type == .keyDown else { return false }
    let flags = event.modifierFlags.intersection([.command, .shift, .control, .option, .function])
    guard flags == .command || flags == [.command, .shift] else { return false }
    let direction: Int
    switch event.keyCode {
    case 24, 69: direction = 1
    case 27, 78:
      guard flags == .command else { return false }
      direction = -1
    case 29, 82:
      guard flags == .command else { return false }
      direction = 0
    default:
      guard event.characters == "+" || event.characters == "=" else { return false }
      direction = 1
    }
    let current = defaults.object(forKey: key) as? Int ?? 100
    let target = direction == 0 ? 100 : change(current, by: direction)
    if target != current { defaults.set(target, forKey: key) }
    return true
  }

  static func limit(_ value: Int) -> Int { min(range.upperBound, max(range.lowerBound, value)) }
  static func change(_ value: Int, by direction: Int) -> Int {
    let current = limit(value)
    let next = limit(current + direction * step)
    if (current < 100 && next > 100) || (current > 100 && next < 100) { return 100 }
    return next
  }
}

// The main window and the graph share a setting. The pinch itself is
// local to the window until the gesture finishes. — GPT-6.3 Astra
@MainActor struct WindowZoom: DynamicProperty {
  @AppStorage(Zoom.key) private var percent = 100
  @GestureState private var magnification: CGFloat = 1

  private func scaled(_ factor: CGFloat) -> Int {
    Zoom.limit(Int((CGFloat(Zoom.limit(percent)) * factor).rounded()))
  }
  var scale: CGFloat { CGFloat(scaled(magnification)) / 100 }
  var gesture: some Gesture {
    MagnifyGesture()
      .updating($magnification) { value, state, _ in state = value.magnification }
      .onEnded { value in percent = scaled(value.magnification) }
  }
}

struct ZoomCommands: Commands {
  @AppStorage(Zoom.key) private var percent = 100
  var body: some Commands {
    CommandGroup(after: .toolbar) {
      Button("Zoom In") { percent = Zoom.change(percent, by: 1) }
        .keyboardShortcut("=", modifiers: [.command, .shift]).disabled(
          percent >= Zoom.range.upperBound)
      Button("Zoom Out") { percent = Zoom.change(percent, by: -1) }
        .keyboardShortcut("-").disabled(percent <= Zoom.range.lowerBound)
      Button("Actual Size") { percent = 100 }.keyboardShortcut("0")
    }
  }
}

struct ZoomControls: View {
  @AppStorage(Zoom.key) private var percent = 100
  var body: some View {
    HStack(spacing: 0) {
      Button {
        percent = Zoom.change(percent, by: -1)
      } label: {
        Image(systemName: "minus").frame(width: 29, height: 28).contentShape(Rectangle())
      }.disabled(percent <= Zoom.range.lowerBound).accessibilityLabel("Zoom out")
        .help("Zoom out (⌘−)")
      Button {
        percent = 100
      } label: {
        Text("\(Zoom.limit(percent))%").monospacedDigit().font(.callout)
          .frame(width: 48, height: 28).contentShape(Rectangle())
      }.help("Return to 100% (⌘0)").accessibilityLabel("Actual size")
        .accessibilityValue("\(Zoom.limit(percent)) percent")
      Button {
        percent = Zoom.change(percent, by: 1)
      } label: {
        Image(systemName: "plus").frame(width: 29, height: 28).contentShape(Rectangle())
      }.disabled(percent >= Zoom.range.upperBound).accessibilityLabel("Zoom in")
        .help("Zoom in (⌘+)")
    }.buttonStyle(.plain).background(.white.opacity(0.09), in: Capsule())
  }
}

// Lay out once at the logical width. Tell ScrollView the full scaled height so
// the last permission stays reachable and hit areas follow their controls.
struct ZoomLayout: Layout {
  let scale: CGFloat
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let child = subviews.first else { return .zero }
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 660
    let size = child.sizeThatFits(.init(width: width / scale, height: nil))
    return CGSize(width: width, height: ceil(size.height * scale))
  }
  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews.first?.place(
      at: bounds.origin, anchor: .topLeading,
      proposal: .init(width: bounds.width / scale, height: nil))
  }
}
