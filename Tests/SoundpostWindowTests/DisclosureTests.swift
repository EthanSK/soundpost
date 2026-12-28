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

  @MainActor private struct CardFixture: View {
    @ObservedObject var probe: Probe
    var body: some View {
      SettingsCard(section: .mic, expanded: $probe.expanded, narrow: false) {
        Button("Test level") { probe.actions += 1 }.frame(height: 28)
      }
    }
  }

  func testFullSettingsCardAndFoldedContent() async throws {
    _ = NSApplication.shared
    for scale: CGFloat in [0.75, 1, 1.1, 1.75] {
      let probe = Probe()
      let size = NSSize(width: 330 * scale, height: 180 * scale)
      let window = NSPanel(
        contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      let view = NSHostingView(
        rootView: ZoomLayout(scale: scale) {
          CardFixture(probe: probe).scaleEffect(scale, anchor: .topLeading)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
      window.contentView = view
      window.orderBack(nil)
      func settle() async throws {
        for _ in 0..<3 {
          view.layoutSubtreeIfNeeded()
          try await Task.sleep(for: .milliseconds(15))
        }
      }
      try await settle()
      var expected: [Bool] = []
      for x: CGFloat in [22, 29, 44, 93, 200, 328, 2, 22] {
        try click(.init(x: x * scale, y: view.bounds.height - 20 * scale), in: window)
        try await settle()
        expected.append(!(expected.last ?? false))
        XCTAssertEqual(probe.changes, expected, "x=\(x) zoom=\(scale)")
        if expected.count <= 2 {
          try click(.init(x: 44 * scale, y: view.bounds.height - 58 * scale), in: window)
          try await settle()
          XCTAssertEqual(probe.actions, 1, "open=\(probe.expanded) zoom=\(scale)")
          XCTAssertEqual(probe.changes, expected)
        }
      }
      XCTAssertFalse(window.isKeyWindow)
    }
  }

  func testSourceDisclosureKeepsUnappliedSelection() async throws {
    _ = NSApplication.shared
    let editor = ReferenceDraft(source: .init())
    editor.selection.mode = .external
    let window = NSPanel(
      contentRect: NSRect(x: -20000, y: -20000, width: 470, height: 380),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let view = NSHostingView(
      rootView: ReferencePicker(editor: editor)
        .disclosureGroupStyle(DisclosureHeading())
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top))
    window.contentView = view
    window.orderBack(nil)
    func settle() async throws -> CGFloat {
      for _ in 0..<3 {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
      }
      return view.fittingSize.height
    }
    let folded = try await settle()
    for (index, x) in [CGFloat(7), 84, 445, 7].enumerated() {
      try click(.init(x: x, y: view.bounds.height - 15), in: window)
      let height = try await settle()
      if index.isMultiple(of: 2) {
        XCTAssertGreaterThan(height, folded + 60)
      } else {
        XCTAssertEqual(height, folded, accuracy: 1)
      }
      XCTAssertTrue(editor.edited)
      XCTAssertEqual(editor.selection.mode, .external)
      XCTAssertEqual(editor.saved.mode, .mac)
    }
    editor.cancel()
    XCTAssertFalse(editor.edited)
    XCTAssertEqual(editor.selection.mode, .mac)
    XCTAssertFalse(window.isKeyWindow)
  }

  func testSidebarAndHeadingsStayInSync() async throws {
    _ = NSApplication.shared
    let model = Coordinator()
    model.running = true
    let initial = model.choice
    let domain = "Soundpost-DisclosureTests-" + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    defaults.set(110, forKey: Zoom.key)
    let window = NSPanel(
      contentRect: NSRect(x: -20000, y: -20000, width: 1075, height: 689),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let view = NSHostingView(rootView: ControlRoom(model: model).defaultAppStorage(defaults))
    window.contentView = view
    window.orderBack(nil)
    func press(_ x: CGFloat, _ y: CGFloat) async throws {
      try click(.init(x: x, y: view.bounds.height - y), in: window)
      for _ in 0..<4 {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
      }
    }
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(150))
    try await press(77, 102)  // Collapse all
    XCTAssertTrue(model.sections.allClosed)
    try await press(312, 224)  // Mic, now the third consecutive header
    XCTAssertEqual(SettingsSection.allCases.filter(model.sections.isOpen), [.mic])
    try await press(77, 102)
    XCTAssertTrue(model.sections.allClosed)
    try await press(52, 244)  // The sidebar shortcut reopens Mic
    XCTAssertEqual(SettingsSection.allCases.filter(model.sections.isOpen), [.mic])
    try await press(77, 132)  // Expand all from a mixed state
    XCTAssertTrue(model.sections.allOpen)
    // Check actual movement, not just the disclosure state. A second scroll
    // view for the sidebar can silently swallow navigation. — GPT-6.3 Astra
    func scrollViews(_ root: NSView) -> [NSScrollView] {
      if let list = root as? NSScrollView { return [list] }
      return root.subviews.flatMap { scrollViews($0) }
    }
    let list = try XCTUnwrap(scrollViews(view).max { $0.bounds.width < $1.bounds.width })
    try await press(52, 310)  // Short sounds
    XCTAssertGreaterThan(list.contentView.bounds.minY, 300)
    try await press(52, 180)  // Spotify
    XCTAssertLessThan(list.contentView.bounds.minY, 20)
    try await press(77, 102)
    try await press(52, 244)
    XCTAssertGreaterThan(list.contentView.bounds.minY, 60)
    // Returning to the last shortcut after Collapse all is still a jump.
    try await press(77, 102)
    XCTAssertLessThan(list.contentView.bounds.minY, 20)
    try await press(52, 244)
    XCTAssertGreaterThan(list.contentView.bounds.minY, 60)
    XCTAssertEqual(model.choice, initial)
    XCTAssertFalse(window.isKeyWindow)
  }
}
