import SwiftUI
import XCTest

@testable import Soundpost

@MainActor final class DisclosureTests: XCTestCase {
  // Exercise pointer routing in the fixture, without activating a window, moving the
  // mouse or substituting an Accessibility action for the click. — GPT-6.3 Astra
  private func click(_ point: NSPoint, in window: NSWindow) throws {
    func event(_ type: NSEvent.EventType) throws -> NSEvent {
      try XCTUnwrap(
        NSEvent.mouseEvent(
          with: type, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
          pressure: 1))
    }
    let down = try event(.leftMouseDown)
    let up = try event(.leftMouseUp)
    // Some AppKit controls wait for mouse-up in their own tracking loop. — GPT-6.3 Astra
    let postRelease: @MainActor @Sendable () -> Void = { NSApp.postEvent(up, atStart: true) }
    let release = Timer(timeInterval: 0.03, repeats: false) { _ in
      MainActor.assumeIsolated { postRelease() }
    }
    RunLoop.main.add(release, forMode: .eventTracking)
    window.sendEvent(down)
    if release.isValid {
      release.invalidate()
      window.sendEvent(up)
    }
  }

  @MainActor private final class Probe: ObservableObject {
    @Published var expanded = false { didSet { changes.append(expanded) } }
    var changes: [Bool] = []
    var visible = false
    var actions = 0
  }

  @MainActor private struct Fixture: View {
    @ObservedObject var probe: Probe
    let bound: Bool
    var scale: CGFloat
    var details: some View {
      Button("Source details") { probe.actions += 1 }
        .onAppear { probe.visible = true }
        .onDisappear { probe.visible = false }
    }

    var body: some View {
      ZoomLayout(scale: scale) {
        VStack(alignment: .leading, spacing: 0) {
          if bound {
            DisclosureGroup("Spotify", isExpanded: $probe.expanded) { details }
          } else {
            DisclosureGroup("Spotify") { details }
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
          .scaleEffect(scale, anchor: .topLeading)
      }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disclosureGroupStyle(DisclosureHeading())
    }
  }

  func testCaretTitleAndWhitespaceToggleExactlyOnce() async throws {
    _ = NSApplication.shared
    for (scale, bound) in [(1.0, true), (1.1, true), (0.75, true), (1.75, true), (1.0, false)] {
      let size = NSSize(width: 320 * scale, height: 150 * scale)
      let window = NSPanel(
        contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      let probe = Probe()
      let view = NSHostingView(rootView: Fixture(probe: probe, bound: bound, scale: scale))
      window.contentView = view
      window.orderBack(nil)
      func settle() async throws {
        for _ in 0..<3 {
          view.layoutSubtreeIfNeeded()
          try await Task.sleep(for: .milliseconds(15))
        }
      }
      try await settle()
      XCTAssertFalse(probe.visible)
      var changes: [Bool] = []
      for x: CGFloat in [40, 6, 9, 150, 2, 318] {
        changes.append(!(changes.last ?? false))
        try click(NSPoint(x: x * scale, y: size.height - 10 * scale), in: window)
        try await settle()
        let context = "x=\(x), scale=\(scale), bound=\(bound)"
        if bound { XCTAssertEqual(probe.changes, changes, context) }
        XCTAssertEqual(probe.visible, changes.last, context)
        if changes.count == 1 {
          try click(NSPoint(x: 40 * scale, y: size.height - 45 * scale), in: window)
          try await settle()
          XCTAssertEqual(probe.actions, 1, context)
          XCTAssertTrue(probe.visible, context)
        }
      }
      XCTAssertFalse(window.isKeyWindow)
    }
  }
}
