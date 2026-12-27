import Darwin
import Foundation

/// Sends an app's filter levels to Soundpost while both are running. Readings
/// are replaceable: nothing is queued, retried or written to a file.
public final class FilterReporter: @unchecked Sendable {
  private let queue = DispatchQueue(label: "dev.soundpost.filter-reporter", qos: .utility)
  private let path: String
  private var window = FilterWindow()
  private var fd: Int32?
  private var retryAt = -Double.infinity

  public init(socket: URL = FilterReading.socket) { path = socket.path }
  deinit { if let fd { Darwin.close(fd) } }

  /// Call for every comparison, from the measuring queue. Never call it from an
  /// audio callback. It returns immediately and sends one average per 200 ms.
  public func record(_ reading: FilterReading) {
    queue.async { [self] in
      if let average = window.add(reading) { send(average) }
    }
  }

  /// Call when the microphone or filter turns off. Soundpost removes the
  /// reading when the connection closes.
  public func stop() {
    queue.async { [self] in
      window = FilterWindow()
      disconnect()
      retryAt = -.infinity
    }
  }

  private func disconnect() {
    if let fd { Darwin.close(fd) }
    fd = nil
  }

  private func send(_ reading: FilterReading) {
    if fd == nil, reading.at >= retryAt {
      retryAt = reading.at + 3
      fd = LocalSocket.connect(path)
    }
    guard let fd, var line = try? JSONEncoder().encode(reading) else { return }
    line.append(10)
    let sent = line.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    // Skip a reading if Soundpost is busy. A partial line must disconnect.
    if sent == line.count || (sent < 0 && errno == EAGAIN) { return }
    disconnect()
  }
}

/// Soundpost's end. Keeps only the newest reading for each approved app.
///
/// Start one while holding the playback lock, because it replaces the socket
/// left by an earlier run. Keep it alive, then call `stop()`.
@_spi(SoundpostHost) public final class FilterReadingReceiver: @unchecked Sendable {
  public enum Fault: Error { case unavailable }
  private static let connectionLimit = 8
  private static let connectionsPerApp = 2
  private static let idleLimit = 10.0

  private final class Client {
    let fd: Int32
    let app: String
    let source: DispatchSourceRead
    var bytes = [UInt8]()
    var heard: Double
    init(_ fd: Int32, _ app: String, _ source: DispatchSourceRead, _ now: Double) {
      self.fd = fd
      self.app = app
      self.source = source
      // The first reading is often already waiting. Do not count it as too fast.
      heard = now - FilterReading.interval
    }
  }

  private let queue = DispatchQueue(label: "dev.soundpost.filter-readings", qos: .utility)
  private let vetting = DispatchQueue(label: "dev.soundpost.filter-identity", qos: .utility)
  private let path: String
  private let authorize: (Int32) -> String?
  private let changed: ([String: FilterReading]) -> Void
  private let listener: DispatchSourceRead
  private var clients = [Client]()
  private var pending = 0
  private var stopped = false
  private var latest = [String: FilterReading]()
  private var expiry: DispatchSourceTimer?
  private var now: Double { ProcessInfo.processInfo.systemUptime }

  /// - Parameters:
  ///   - authorize: Runs once per connection on a private queue. The connected
  ///     socket already belongs to the same macOS user. Check its audit token
  ///     and signature, for example with `PlaybackPeer.connected`, and return a
  ///     stable key for an allowed app or nil to refuse it. Do not read from,
  ///     write to, keep or close the socket.
  ///   - changed: The live readings by that key, on a private queue. An app
  ///     disappears when it disconnects or has sent nothing for a second.
  public init(
    socket: URL = FilterReading.socket, authorize: @escaping (Int32) -> String?,
    changed: @escaping ([String: FilterReading]) -> Void
  ) throws {
    path = socket.path
    self.authorize = authorize
    self.changed = changed
    guard let fd = LocalSocket.listen(socket.path) else { throw Fault.unavailable }
    listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    listener.setCancelHandler { Darwin.close(fd) }
    listener.setEventHandler { [weak self] in self?.accept(fd) }
    listener.resume()
  }

  /// `changed` is not called after this returns. Do not call it from `changed`.
  public func stop() { queue.sync { end() } }
  deinit { end() }

  private func end() {
    guard !stopped else { return }
    stopped = true
    unlink(path)
    listener.cancel()
    expiry?.cancel()
    expiry = nil
    for client in clients { client.source.cancel() }
    clients = []
    latest = [:]
  }

  private func accept(_ listener: Int32) {
    guard !stopped else { return }
    while let fd = LocalSocket.accept(listener) {
      guard clients.count + pending < Self.connectionLimit else {
        Darwin.close(fd)
        continue
      }
      pending += 1
      // A signature check can be slow. Keep it away from the other apps.
      vetting.async { [weak self, authorize] in
        let app = authorize(fd)
        guard let self else {
          Darwin.close(fd)
          return
        }
        self.queue.async { self.admit(fd, app) }
      }
    }
  }

  private func admit(_ fd: Int32, _ app: String?) {
    pending -= 1
    guard !stopped, let app, !app.isEmpty,
      clients.filter({ $0.app == app }).count < Self.connectionsPerApp
    else {
      Darwin.close(fd)
      return
    }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    let client = Client(fd, app, source, now)
    source.setCancelHandler { Darwin.close(fd) }
    source.setEventHandler { [weak self, weak client] in
      guard let self, let client else { return }
      self.read(client)
    }
    clients.append(client)
    source.resume()
    guard expiry == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
    timer.setEventHandler { [weak self] in self?.expire() }
    expiry = timer
    timer.resume()
  }

  private func read(_ client: Client) {
    guard clients.contains(where: { $0 === client }) else { return }
    var buffer = [UInt8](repeating: 0, count: 2 * FilterReading.lineLimit)
    let count = Darwin.recv(client.fd, &buffer, buffer.count, 0)
    if count < 0, errno == EAGAIN || errno == EINTR { return }
    guard count > 0 else { return remove(client) }
    client.bytes.append(contentsOf: buffer[..<count])
    while let end = client.bytes.firstIndex(of: 10) {
      let line = Data(client.bytes[..<end])
      client.bytes.removeFirst(end + 1)
      guard line.count <= FilterReading.lineLimit,
        let reading = try? JSONDecoder().decode(FilterReading.self, from: line), reading.isValid
      else { return remove(client) }
      // An old reading can follow sleep. Ignore it and anything sent too fast.
      let time = now
      guard reading.isFresh(at: time), time - client.heard >= FilterReading.interval / 2 else {
        continue
      }
      client.heard = time
      latest[client.app] = reading
      changed(latest)
    }
    if client.bytes.count > FilterReading.lineLimit { remove(client) }
  }

  private func remove(_ client: Client) {
    client.source.cancel()
    clients.removeAll { $0 === client }
    if !clients.contains(where: { $0.app == client.app }),
      latest.removeValue(forKey: client.app) != nil
    {
      changed(latest)
    }
    if clients.isEmpty {
      expiry?.cancel()
      expiry = nil
    }
  }

  private func expire() {
    let time = now
    for client in clients where time - client.heard > Self.idleLimit { remove(client) }
    let fresh = latest.filter { $0.value.isFresh(at: time) }
    guard fresh.count != latest.count else { return }
    latest = fresh
    changed(fresh)
  }
}
