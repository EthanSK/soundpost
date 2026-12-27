import Foundation

/// A notification is a hint about a short sound, never trusted input for an
/// action. Keep no payloads and never publish recording state to subscribers.
final class CueHints {
  private let center: DistributedNotificationCenter
  private var registrations = [NSObjectProtocol]()
  init(
    names: [String], center: DistributedNotificationCenter = .default(),
    receive: @escaping (String) -> Void
  ) {
    self.center = center
    for name in Set(names.prefix(16))
    where CueNotification.isValid(name)
    {
      registrations.append(
        center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
          receive(name)
        })
    }
  }
  deinit { for registration in registrations { center.removeObserver(registration) } }
}

public enum CueNotification {
  public static func isValid(_ name: String) -> Bool {
    name.utf8.count <= 160
      && name.range(of: "^[A-Za-z0-9-]+([.][A-Za-z0-9-]+)+$", options: .regularExpression) != nil
  }
}
