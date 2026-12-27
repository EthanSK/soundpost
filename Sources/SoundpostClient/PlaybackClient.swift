import Darwin
import Foundation

public enum PlaybackLink {
  public static let version = 1
  public static let lineLimit = 4096
  public static let feedTimeout: TimeInterval = 2
  public static var socket: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/LumaBeat/playback.sock")
  }

  public static func address(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32)
    -> Int32
  {
    var address = sockaddr_un()
    let name = path.utf8CString
    guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else {
      errno = ENAMETOOLONG
      return -1
    }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { field in
      name.withUnsafeBytes { field.copyBytes(from: $0) }
    }
    return withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
  }
}

public final class PlaybackClient {
  public enum Fault: Error { case notRunning, noReply, tooLong }
  public struct Reply: Equatable {
    public let ok: Bool
    public let state: String
    public let reason: String
    public let host: String
  }
  private let fd: Int32
  private let waitNs: UInt64
  private var received = Data()

  public init(socket: URL = PlaybackLink.socket, timeout: TimeInterval = 0.15) throws {
    guard timeout.isFinite, (0.001...60).contains(timeout) else { throw Fault.noReply }
    waitNs = UInt64(timeout * 1_000_000_000)
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Fault.notRunning }
    var one: Int32 = 1
    var limit = timeval(
      tv_sec: Int(timeout), tv_usec: Int32((timeout - timeout.rounded(.down)) * 1_000_000))
    let size = socklen_t(MemoryLayout<timeval>.size)
    guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, size) == 0,
      setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, size) == 0,
      PlaybackLink.address(socket.path, { Darwin.connect(fd, $0, $1) }) == 0
    else {
      close(fd)
      throw Fault.notRunning
    }
    var uid = uid_t.max
    var gid = gid_t.max
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
      close(fd)
      throw Fault.notRunning
    }
    self.fd = fd
  }
  func interrupt() { _ = Darwin.shutdown(fd, SHUT_RDWR) }
  deinit { close(fd) }

  public func status() throws -> Reply { try request("status") }
  public func dip(db: Int? = nil, attackMs: Int? = nil, holdMs: Int? = nil, releaseMs: Int? = nil)
    throws -> Reply
  {
    let overrides = ["db": db, "attackMs": attackMs, "holdMs": holdMs, "releaseMs": releaseMs]
    return try request("dip", overrides.compactMapValues { $0 })
  }
  public func cancel() throws -> Reply { try request("cancel") }

  public func request(_ operation: String, _ fields: [String: Any] = [:]) throws -> Reply {
    let line = try exchange(operation, fields)
    return Reply(
      ok: line["ok"] as? Bool == true, state: line["state"] as? String ?? "",
      reason: line["reason"] as? String ?? "", host: line["host"] as? String ?? "")
  }
  public func exchange(_ operation: String, _ fields: [String: Any] = [:]) throws -> [String: Any] {
    var message = fields
    message["v"] = PlaybackLink.version
    message["op"] = operation
    guard JSONSerialization.isValidJSONObject(message) else { throw Fault.noReply }
    let deadline = DispatchTime.now().uptimeNanoseconds + waitNs
    var completed = false
    defer { if !completed { interrupt() } }
    try write(JSONSerialization.data(withJSONObject: message))
    while true {
      let line = try next(until: deadline)
      if line["event"] != nil { continue }
      completed = true
      return line
    }
  }

  public func next() throws -> [String: Any] {
    try next(until: DispatchTime.now().uptimeNanoseconds + waitNs)
  }

  private func next(until deadline: UInt64) throws -> [String: Any] {
    while true {
      if let end = received.firstIndex(of: 10) {
        let line = received[received.startIndex..<end]
        received.removeSubrange(...end)
        guard line.count < PlaybackLink.lineLimit,
          let fields = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
          fields["v"] as? Int == PlaybackLink.version
        else { throw Fault.noReply }
        return fields
      }
      let now = DispatchTime.now().uptimeNanoseconds
      guard received.count < PlaybackLink.lineLimit, now < deadline else { throw Fault.noReply }
      var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&item, 1, Int32((deadline - now + 999_999) / 1_000_000))
      if ready < 0 && errno == EINTR { continue }
      guard ready > 0 else { throw Fault.noReply }
      var bytes = [UInt8](repeating: 0, count: 1024)
      let count = recv(fd, &bytes, bytes.count, MSG_DONTWAIT)
      if count < 0 && errno == EINTR { continue }
      guard count > 0 else { throw Fault.noReply }
      received.append(contentsOf: bytes[0..<count])
    }
  }

  func write(_ request: Data) throws {
    guard request.count < PlaybackLink.lineLimit else { throw Fault.tooLong }
    let line = request + [10]
    let sent = line.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    guard sent == line.count else { throw Fault.noReply }
  }
}
