import AppKit
import ApplicationServices

enum Voice {
  struct Session {
    private var owner: pid_t?
    private var confirmedAt: Double = 0
    var active: Bool { owner != nil }
    private(set) var readAgain = false
    func keepConnection(at now: Double) -> Bool {
      active && now >= confirmedAt && now - confirmedAt < 3
    }
    mutating func observe(_ proof: Check, access: Bool) -> Bool {
      let previous = owner
      let retry =
        !readAgain && proof.evidence == .absent && access && active && owner == proof.pid
        && keepConnection(at: proof.at)
      readAgain = retry
      if retry { return false }
      if access && proof.evidence.live {
        owner = proof.pid
        confirmedAt = proof.at
      } else if !access || proof.evidence != .unreadable || proof.pid != owner
        || !keepConnection(at: proof.at)
      {
        owner = nil
      }
      return previous != nil && previous != owner
    }
  }
  enum Evidence: String {
    case confirmed, composer, absent, unreadable, unavailable
    var live: Bool { self == .confirmed || self == .composer }
  }
  struct Check {
    let evidence: Evidence
    let at: Double
    let retries: Int
    var pid: pid_t?
    var anchor: AXUIElement?
    func permitsOpening(for current: pid_t?, at time: Double) -> Bool {
      pid != nil && pid == current && validUntil(time) > 0
    }
    func validUntil(_ now: Double) -> Double {
      evidence.live && now >= at && now < at + 0.75 ? at + 0.75 : 0
    }
    func revalidated(for current: pid_t?, clock: () -> Double, read: () -> Check) -> Check? {
      guard evidence.live, let current, pid == current else { return nil }
      if permitsOpening(for: current, at: clock()) { return self }
      let fresh = read()
      return fresh.permitsOpening(for: current, at: clock()) ? fresh : nil
    }
  }
  private static let gate = NSLock()
  private static var known: (button: AXUIElement, window: AXUIElement, kind: Evidence)?
  private static let endLabels: Set<String> = ["end voice", "end voice chat", "stop voice chat"]
  private static func now() -> Double { ProcessInfo.processInfo.systemUptime }
  static func confirmed() -> Bool { check().evidence.live }

  static func bounded(clock: () -> Double, read: (Double) -> Evidence) -> Check {
    let deadline = clock() + 0.40
    var result = read(deadline)
    var retries = 0
    if result == .unreadable && clock() < deadline - 0.025 {
      retries = 1
      result = read(deadline)
    }
    let at = clock()
    return Check(evidence: at < deadline ? result : .unreadable, at: at, retries: retries)
  }
  static func check() -> Check {
    gate.lock()
    defer { gate.unlock() }
    var owner: pid_t?
    var check = bounded(clock: now) { deadline in
      owner = nil
      guard AXIsProcessTrusted() else {
        known = nil
        return .unavailable
      }
      guard let app = AudioSource.replies.app else {
        let missing = missingApp(hadControl: known != nil)
        known = nil
        return missing
      }
      owner = app.processIdentifier
      let reader = Reader(pid: app.processIdentifier, deadline: deadline)
      let result = reader.scan()
      if !result.live { known = nil }
      guard !app.isTerminated, AXIsProcessTrusted() else {
        known = nil
        return .unavailable
      }
      return result
    }
    check.pid = owner
    if check.evidence.live { check.anchor = known?.button }
    return check
  }
  static func missingApp(hadControl: Bool) -> Evidence { hadControl ? .unreadable : .unavailable }
  static func isEnd(role: String, enabled: Bool, hidden: Bool, labels: [String]) -> Bool {
    role == kAXButtonRole && enabled && !hidden
      && labels.contains { endLabels.contains(normalise($0)) }
  }
  private static func normalise(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }
  static func liveComposer(_ names: [String], hasEditor: Bool) -> Bool {
    VoiceComposer.isLive(buttons: names, hasEditor: hasEditor)
  }

  private final class Reader {
    let pid: pid_t, deadline: Double
    var incomplete = false
    init(pid: pid_t, deadline: Double) {
      self.pid = pid
      self.deadline = deadline
    }
    func prepare(_ node: AXUIElement) -> Bool {
      let remaining = deadline - now()
      guard remaining > 0 else {
        incomplete = true
        return false
      }
      AXUIElementSetMessagingTimeout(node, Float(min(remaining, 0.18)))
      return true
    }
    func attributes(_ node: AXUIElement, _ keys: [String]) -> [Any?]? {
      guard prepare(node) else { return nil }
      var values: CFArray?
      let status = AXUIElementCopyMultipleAttributeValues(node, keys as CFArray, [], &values)
      guard status == .success,
        let raw = values as? [AnyObject], raw.count == keys.count
      else {
        incomplete = true
        return nil
      }
      var result = [Any?]()
      for value in raw {
        if CFGetTypeID(value) == AXValueGetTypeID() {
          var error = AXError.success
          guard AXValueGetValue(value as! AXValue, .axError, &error) else {
            incomplete = true
            return nil
          }
          guard error == .noValue || error == .attributeUnsupported else {
            incomplete = true
            return nil
          }
          result.append(nil)
        } else if value is NSNull {
          result.append(nil)
        } else {
          result.append(value)
        }
      }
      return result
    }
    func element(_ value: Any?) -> AXUIElement? {
      guard let value, CFGetTypeID(value as CFTypeRef) == AXUIElementGetTypeID() else { return nil }
      return (value as! AXUIElement)
    }
    func owned(_ node: AXUIElement) -> Bool {
      var actual: pid_t = 0
      return AXUIElementGetPid(node, &actual) == .success && actual == pid
    }
    func usable(_ button: AXUIElement, in window: AXUIElement) -> Bool {
      guard owned(button), owned(window),
        let a = attributes(
          button, ["AXRole", "AXEnabled", "AXHidden", "AXTitle", "AXDescription", "AXWindow"]),
        let attached = element(a[5]), CFEqual(attached, window)
      else { return false }
      return isEnd(
        role: a[0] as? String ?? "", enabled: a[1] as? Bool == true,
        hidden: a[2] != nil && a[2] as? Bool != false,
        labels: [a[3], a[4]].compactMap { $0 as? String })
    }
    func composer(_ button: AXUIElement, _ window: AXUIElement) -> Bool {
      guard owned(button), owned(window), let p = attributes(button, ["AXParent"]),
        let group = element(p[0]),
        owned(group), let g = attributes(group, ["AXRole", "AXChildren"]),
        g[0] as? String == kAXGroupRole,
        let nodes = g[1] as? [AXUIElement], nodes.count <= 32,
        nodes.contains(where: { CFEqual($0, button) })
      else { return false }
      var labels = [String]()
      var editor = false
      for node in nodes {
        guard owned(node), let r = attributes(node, ["AXRole"]), let role = r[0] as? String else {
          return false
        }
        if role == kAXTextAreaRole { editor = true }
        guard role == kAXButtonRole else { continue }
        guard
          let a = attributes(
            node, ["AXEnabled", "AXHidden", "AXTitle", "AXDescription", "AXWindow"]),
          let attached = element(a[4]), CFEqual(attached, window)
        else { return false }
        let name = [a[2], a[3]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
        if normalise(name).contains("voice chat") { return false }
        if a[0] as? Bool == true && (a[1] == nil || a[1] as? Bool == false) { labels.append(name) }
      }
      return liveComposer(labels, hasEditor: editor)
    }
    func inScope(_ button: AXUIElement, _ window: AXUIElement) -> Bool {
      var node = button
      for _ in 0..<96 {
        guard let a = attributes(node, ["AXParent"]), let parent = element(a[0]), owned(parent)
        else { return false }
        if CFEqual(parent, window) { return true }
        guard let metadata = attributes(parent, ["AXRole", "AXTitle", "AXDescription"]),
          let role = metadata[0] as? String
        else { return false }
        if role == kAXGroupRole
          && metadata.dropFirst().compactMap({ $0 as? String }).contains(where: {
            normalise($0) == "call controls"
          })
        {
          return false
        }
        if role == kAXWindowRole || role == kAXApplicationRole { return false }
        node = parent
      }
      return false
    }
    func buttons(_ node: AXUIElement, _ label: String) -> [AXUIElement] {
      guard prepare(node) else { return [] }
      let predicate: [String: Any] = [
        "AXSearchKey": "AXButtonSearchKey", "AXResultsLimit": 32,
        "AXSearchText": label, "AXDirection": "AXDirectionNext", "AXVisibleOnly": false,
      ]
      var values: CFTypeRef?
      guard
        AXUIElementCopyParameterizedAttributeValue(
          node, "AXUIElementsForSearchPredicate" as CFString,
          predicate as CFDictionary, &values) == .success, let buttons = values as? [AXUIElement]
      else {
        incomplete = true
        return []
      }
      if buttons.count >= 32 { incomplete = true }
      return buttons
    }
    func scan() -> Evidence {
      if let known {
        if known.kind == .confirmed && usable(known.button, in: known.window) { return .confirmed }
        if known.kind == .composer && composer(known.button, known.window) { return .composer }
      }
      if incomplete { return .unreadable }
      known = nil
      guard let roots = attributes(AXUIElementCreateApplication(pid), ["AXWindows"]),
        let windows = roots[0] as? [AXUIElement]
      else { return .unreadable }
      var queue = windows.map { ($0, $0) }
      var index = 0
      while index < min(queue.count, 250), now() < deadline {
        let (node, window) = queue[index]
        index += 1
        guard let a = attributes(node, ["AXRole"]), let role = a[0] as? String else { continue }
        if role == "AXWebArea" {
          for label in ["stop voice chat", "end voice"] {
            for button in buttons(node, label)
            where usable(button, in: window) && inScope(button, window) {
              known = (button, window, .confirmed)
              return .confirmed
            }
          }
          for button in buttons(node, "mute microphone")
          where composer(button, window) && inScope(button, window) {
            known = (button, window, .composer)
            return .composer
          }
        } else if let children = attributes(node, ["AXChildren"])?[0] as? [AXUIElement] {
          queue.append(contentsOf: children.prefix(250).map { ($0, window) })
        }
      }
      return incomplete || index < queue.count ? .unreadable : .absent
    }
  }
}
