import Darwin
import Foundation

/// A background subscription. Handlers run on a private queue. Keep the feed
/// alive while needed. Cancellation interrupts a blocked read without a timer.
public final class PlaybackFeed: @unchecked Sendable {
  private let lock = NSLock()
  private let wake = DispatchSemaphore(value: 0)
  private var stopped = false
  private var connection: PlaybackClient?
  private let queue = DispatchQueue(label: "dev.soundpost.feed", qos: .userInitiated)
  private var work: DispatchWorkItem?
  public init(operation: String, options: [String: Any], receive: @escaping ([String: Any]) -> Void)
  {
    precondition(["mix", "activity", "levels"].contains(operation))
    let wake = self.wake
    let job = DispatchWorkItem { [weak self] in
      var attempts = 0
      while self?.cancelled == false {
        do {
          let client = try PlaybackClient(timeout: operation == "levels" ? 60 : PlaybackLink.feedTimeout)
          guard self?.attach(client) == true else { return }
          var fields = options
          fields["id"] = "feed"
          let result = try client.exchange(operation, fields)
          guard self?.cancelled == false else { return }
          receive(result)
          if result["ok"] as? Bool == true {
            while self?.cancelled == false {
              let event = try client.next()
              guard self?.cancelled == false else { return }
              attempts = 0
              receive(event)
              if event["event"] as? String == "ended" { break }
            }
          } else if !(["approval", "off", "busy", "denied", "invalid"].contains(
            result["state"] as? String ?? ""))
          {
            return
          }
        } catch {
          guard self?.cancelled == false else { return }
          receive(["state": "unavailable", "ok": false])
        }
        _ = self?.attach(nil)
        // A restarted service or a permission prompt can outlive a read.
        // Bound recovery while the service is down. Successful events reset the budget.
        attempts = min(5, attempts + 1)
        if wake.wait(timeout: .now() + Double(1 << (attempts - 1))) == .success { return }
      }
    }
    work = job
    queue.async(execute: job)
  }
  private var cancelled: Bool { lock.withLock { stopped } }
  private func attach(_ new: PlaybackClient?) -> Bool {
    lock.withLock {
      guard !stopped else { return false }
      connection = new
      return true
    }
  }
  public func cancel() {
    lock.withLock {
      stopped = true
      wake.signal()
      connection?.interrupt()
      connection = nil
      work?.cancel()
      work = nil
    }
  }
  deinit { cancel() }
}
