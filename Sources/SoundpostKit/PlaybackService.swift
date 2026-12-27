import Darwin
import Foundation
import SoundpostClient

public final class PlaybackService: @unchecked Sendable {
  public struct Report: Equatable, Sendable {
    public var enabled = false
    public var state = "off"
    public var reason = ""
    public var reductionDb = 0
    public var app = ""
    public var dips = 0
    public var apps = [PlaybackApp]()
    public var activity = [ClientActivity]()
    public init() {}
  }
  static let connectionLimit = 8
  static let connectionsPerApp = 3
  static let idleLimit: TimeInterval = 60

  private final class Connection {
    let fd: Int32
    let peer: PlaybackPeer
    let source: DispatchSourceRead
    var received = Data()
    var used: TimeInterval
    var late = false
    var refusals = 0
    var streams = [String: AudioSource]()
    var nextHeartbeat = 0.0
    var quiet = Set<String>()
    var hook: (String, PlaybackPermission)?
    var mix: Mix?
    var lastActivity: Int?
    var heardAt: Double = 0
    var open = true
    init(_ fd: Int32, _ peer: PlaybackPeer, _ source: DispatchSourceRead, _ now: TimeInterval) {
      self.fd = fd
      self.peer = peer
      self.source = source
      used = now
    }
  }
  private struct Allowance {
    var requests = 20.0, dips = 6.0, at: TimeInterval
    mutating func take(dip: Bool, _ now: TimeInterval) -> Bool {
      requests = min(20, requests + (now - at) * 10)
      dips = min(6, dips + (now - at) * 2)
      at = now
      guard requests >= 1, !dip || dips >= 1 else { return false }
      requests -= 1
      if dip { dips -= 1 }
      return true
    }
  }

  private let queue = DispatchQueue(label: "dev.soundpost.service", qos: .userInitiated)
  private let vetting = DispatchQueue(
    label: "dev.soundpost.service.identity", qos: .userInitiated, attributes: .concurrent)
  private let lease: PlaybackHost
  private var currentReduction = 0.0
  private var playing = false
  var settingsChanged: ((ReplyPlaybackChoice) -> Void)?
  private let directory: URL
  private let host: String
  private let board: PlaybackBoard
  private let identify: (Int32) -> PlaybackPeer?
  private let serve: (PlaybackDemand) -> Void
  private let own: [String]
  private var apps: PlaybackApps
  private var changed: ((Report) -> Void)?
  private var enabled = false
  private var fault = ""
  private var listener: DispatchSourceRead?
  private var connections = [Connection]()
  private var checking = 0
  private var generation = 0
  private var allowances = [String: Allowance]()
  private var demand = PlaybackDemand()
  private var lowering: (app: String, rule: String, until: TimeInterval)?
  private var report = Report()
  private var activity = ClientActivityLog()
  private var meter: DispatchSourceTimer?
  private var housekeeping: DispatchSourceTimer?
  private var heard = [AudioSource: TimeInterval]()
  private var path: String {
    directory.appendingPathComponent(PlaybackLink.socket.lastPathComponent).path
  }
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  public convenience init(
    holding lease: PlaybackHost, host: String, board: PlaybackBoard,
    serve: @escaping (PlaybackDemand) -> Void
  ) {
    self.init(
      holding: lease, host: host, board: board, team: PlaybackPeer.ownTeam(),
      identify: PlaybackPeer.connected, serve: serve)
  }
  init(
    holding lease: PlaybackHost, host: String, board: PlaybackBoard, team: String,
    identify: @escaping (Int32) -> PlaybackPeer?, serve: @escaping (PlaybackDemand) -> Void
  ) {
    self.lease = lease
    directory = lease.directory
    self.host = host
    self.board = board
    self.identify = identify
    self.serve = serve
    apps = PlaybackApps(directory: lease.directory, team: team)
    own =
      ["com.ethansk.heychat", "com.ethansk.soundpost"]
      + [Bundle.main.bundleIdentifier?.lowercased()].compactMap { $0 }
  }
  deinit {
    listener?.cancel()
    for connection in connections { connection.source.cancel() }
    meter?.cancel()
    housekeeping?.cancel()
  }

  public func observe(_ change: @escaping (Report) -> Void) {
    queue.async { [self] in
      changed = change
      change(report)
    }
  }

  @discardableResult public func start() -> Bool {
    queue.sync {
      guard listener == nil else { return true }
      let opened = listen()
      fault = opened && !apps.unreadable ? "" : "storage"
      if opened {
        board.observe { [weak self] in self?.queue.async { self?.publish() } }
        updateDemand()
      }
      publish()
      return opened
    }
  }

  public func stop() {
    queue.sync {
      guard let listener else { return }
      generation += 1
      unlink(path)
      listener.cancel()
      self.listener = nil
      enabled = false
      activity = ClientActivityLog()
      board.observe(nil)
      for connection in connections { close(connection) }
      updateDemand()
      publish()
      housekeeping?.cancel()
      housekeeping = nil
      changed = nil
    }
  }

  func save(replies: Bool?, amount: Int?, clients: Bool?) throws {
    try queue.sync {
      let value = try lease.save(enabled: replies, amount: amount, apps: clients)
      if !value.enabled {
        currentReduction = 0
        playing = false
      }
      settingsChanged?(value)
    }
  }
  public func allow(_ value: Bool) {
    queue.async { [self] in
      guard enabled != value else { return }
      enabled = value
      if !value { activity = ClientActivityLog() }
      applyAccess()
    }
  }
  public func choose(_ id: String, _ permission: PlaybackPermission, _ allowed: Bool) {
    queue.async { [self] in
      fault = (try? apps.choose(id, permission, allowed)) == nil ? "storage" : ""
      applyAccess()
    }
  }
  public func forget(_ id: String) {
    queue.async { [self] in
      if let rule = apps.entries.first(where: { PlaybackPeer.key($0.rule) == id })?.rule {
        board.endDip(.music, app: rule, releaseMs: 300)
      }
      fault = (try? apps.forget(id)) == nil ? "storage" : ""
      applyAccess()
    }
  }
  private func applyAccess() {
    let ending = enabled ? apps.notAllowed(.lowerSpotify) : apps.entries.map(\.rule)
    for rule in ending { board.endDip(.music, app: rule, releaseMs: 300) }
    if let dip = lowering, ending.contains(dip.rule) { lowering = nil }
    for c in connections {
      if let (id, permission) = c.hook, let state = hookRefusal(c, permission) {
        c.hook = nil
        c.mix = nil
        send(["id": id, "event": "ended", "state": state], to: c)
      }
    }
    for connection in connections where !connection.streams.isEmpty {
      guard let state = refusal(connection.peer, .soundLevels) else { continue }
      for id in connection.streams.keys {
        send(["id": id, "event": "ended", "state": state], to: connection)
      }
      connection.streams = [:]
    }
    updateDemand()
    publish()
  }

  private func listen() -> Bool {
    var folder = stat()
    guard lstat(directory.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR,
      folder.st_uid == geteuid(), folder.st_mode & 0o022 == 0
    else { return false }
    var previous = stat()
    if lstat(path, &previous) == 0 {
      guard previous.st_mode & S_IFMT == S_IFSOCK, previous.st_uid == geteuid(), unlink(path) == 0
      else { return false }
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
      PlaybackLink.address(path, { Darwin.bind(fd, $0, $1) }) == 0
    else {
      Darwin.close(fd)
      return false
    }
    guard chmod(path, 0o600) == 0, Darwin.listen(fd, Int32(Self.connectionLimit)) == 0 else {
      Darwin.close(fd)
      unlink(path)
      return false
    }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self] in self?.accept(fd) }
    source.setCancelHandler { Darwin.close(fd) }
    listener = source
    source.resume()
    return true
  }

  private func accept(_ listener: Int32) {
    while true {
      let fd = Darwin.accept(listener, nil, nil)
      guard fd >= 0 else {
        if errno == EINTR || errno == ECONNABORTED { continue }
        return
      }
      var one: Int32 = 1
      guard connections.count + checking < Self.connectionLimit,
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
      else {
        Darwin.close(fd)
        continue
      }
      checking += 1
      let current = generation
      let opened = now
      vetting.async { [weak self, identify] in
        let peer = identify(fd)
        guard let self else {
          Darwin.close(fd)
          return
        }
        self.queue.async {
          self.checking -= 1
          guard current == self.generation, self.listener != nil else {
            Darwin.close(fd)
            return
          }
          self.admit(fd, peer, opened: opened)
        }
      }
    }
  }

  private func admit(_ fd: Int32, _ peer: PlaybackPeer?, opened: Double) {
    guard let peer, connections.filter({ $0.peer.rule == peer.rule }).count < Self.connectionsPerApp
    else {
      write(
        [
          "ok": false, "state": peer == nil ? "invalid" : "busy",
          "reason": peer == nil ? "identity" : "connections",
        ], fd)
      Darwin.close(fd)
      return
    }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    let connection = Connection(fd, peer, source, now)
    source.setEventHandler { [weak self, weak connection] in
      guard let self, let connection else { return }
      self.read(connection)
    }
    source.setCancelHandler { Darwin.close(fd) }
    connections.append(connection)
    source.resume()
    // Ignore a dip that was queued during a slow signature check.
    if (now - opened) * 1e9 > Double(DipLayer.patience) {
      connection.late = true
      read(connection)
      connection.late = false
    }
    guard housekeeping == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(2))
    timer.setEventHandler { [weak self] in self?.closeIdle() }
    housekeeping = timer
    timer.resume()
  }

  private func closeIdle() {
    for connection in connections
    where connection.streams.isEmpty && connection.hook == nil
      && now - connection.used > Self.idleLimit
    { close(connection) }
    allowances = allowances.filter { rule, allowance in
      now - allowance.at < Self.idleLimit || connections.contains { $0.peer.rule == rule }
    }
    if !activity.isEmpty { publish() }
    if connections.isEmpty && allowances.isEmpty && activity.isEmpty {
      housekeeping?.cancel()
      housekeeping = nil
    }
  }

  private func close(_ connection: Connection) {
    guard connection.open else { return }
    connection.open = false
    connection.source.cancel()
    connections.removeAll { $0 === connection }
    if !connection.streams.isEmpty || connection.hook != nil {
      updateDemand()
      publish()
    }
  }

  private func read(_ connection: Connection) {
    guard connection.open else { return }
    var bytes = [UInt8](repeating: 0, count: PlaybackLink.lineLimit)
    let count = recv(connection.fd, &bytes, bytes.count, 0)
    guard count > 0 else {
      if count == 0 || (errno != EAGAIN && errno != EINTR) { close(connection) }
      return
    }
    connection.received.append(contentsOf: bytes[0..<count])
    while connection.open, let end = connection.received.firstIndex(of: 10) {
      let line = Data(connection.received[connection.received.startIndex..<end])
      connection.received.removeSubrange(...end)
      guard line.count < PlaybackLink.lineLimit else { return drop(connection, "size") }
      handle(line, connection)
    }
    if connection.received.count >= PlaybackLink.lineLimit { drop(connection, "size") }
  }
  private func drop(_ connection: Connection, _ reason: String) {
    send(["ok": false, "state": "invalid", "reason": reason], to: connection)
    close(connection)
  }

  private func hookRefusal(_ c: Connection, _ permission: PlaybackPermission) -> String? {
    if let problem = refusal(c.peer, permission) { return problem }
    if permission == .playbackMix && c.mix?.sources.contains(.replies) == true {
      return refusal(c.peer, .replyActivity)
    }
    return nil
  }
  private func refusal(_ peer: PlaybackPeer, _ permission: PlaybackPermission) -> String? {
    guard enabled else { return "off" }
    switch apps.access(peer, permission) {
    case .allowed: return nil
    case .waiting: return "approval"
    case .denied: return "denied"
    }
  }

  // Settings and all client permissions are serialised here. A client can never
  // grant itself (or a different caller) permission to use a hook.
  private func hook(_ request: PlaybackRequest, _ c: Connection, _ permission: PlaybackPermission) {
    guard apps.note(c.peer, permission) else {
      return reply(c, request.id, "unavailable", "storage")
    }
    if permission == .playbackMix && request.fields["replies"] as? Bool == true {
      guard apps.note(c.peer, .replyActivity) else {
        return reply(c, request.id, "unavailable", "storage")
      }
      if let state = refusal(c.peer, .replyActivity) { return reply(c, request.id, state) }
    }
    if let state = refusal(c.peer, permission) { return reply(c, request.id, state) }
    if permission == .replySettings {
      do {
        let fields = request.fields
        if let flag = fields["enabled"] as? NSNumber, CFGetTypeID(flag) != CFBooleanGetTypeID() {
          return reply(c, request.id, "invalid", "enabled")
        }
        let enabled = fields["enabled"] as? Bool
        let db = fields["db"] as? Int
        guard fields["enabled"] == nil || enabled != nil, fields["db"] == nil || db != nil,
          db.map(ReplyPlaybackChoice.amounts.contains) ?? true
        else {
          return reply(c, request.id, "invalid", "settings")
        }
        let value = try lease.save(enabled: enabled, amount: db)
        if enabled != nil || db != nil { settingsChanged?(value) }
        send(
          [
            "ok": true, "state": "ready", "enabled": value.enabled, "db": value.amount,
            "reductionDb": currentReduction, "playingThroughApp": playing,
          ], to: c)
      } catch { reply(c, request.id, "unavailable", "storage") }
      return
    }
    guard let id = request.id, !id.isEmpty, c.streams[id] == nil else {
      return reply(c, request.id, "invalid", "id")
    }
    if permission == .playbackMix {
      guard let mix = try? Mix(request.fields) else { return reply(c, id, "invalid", "mix") }
      // Different live delay/boost requests must never silently override each other.
      if connections.contains(where: { $0 !== c && $0.mix != nil && $0.mix != mix }) {
        return reply(c, id, "busy", "mix")
      }
      c.mix = mix
    } else {
      c.mix = nil
    }
    c.hook = (id, permission)
    c.lastActivity = nil
    updateDemand()
    reply(c, id, "listening", ok: true)
  }

  public func forward(_ frame: [String: Any]) {
    queue.async { [self] in
      if let status = frame["ducking"] as? [String: Any] {
        currentReduction = status["reductionDb"] as? Double ?? 0
        playing = status["playingThroughApp"] as? Bool ?? false
      }
      for c in connections {
        guard let (id, permission) = c.hook, hookRefusal(c, permission) == nil else { continue }
        if permission == .replyActivity {
          guard let active = frame["speaking"] as? Bool, let call = frame["call"] as? Bool,
            let at = frame["at"] as? Double
          else { continue }
          let available = (frame["health"] as? [String: Any])?["repliesTap"] as? Bool == true
          let state = active ? 3 : available ? 2 : call ? 1 : 0
          if c.lastActivity == state && at - c.heardAt < 0.5 { continue }
          c.lastActivity = state
          c.heardAt = at
          send(
            [
              "id": id, "event": "activity", "speaking": active, "available": available,
              "call": call, "at": at,
            ], to: c)
        } else if permission == .playbackMix {
          var out = frame
          if c.mix?.sources.contains(.replies) != true {
            if frame["volume"] != nil || frame["ducking"] != nil { continue }
            if var health = out["health"] as? [String: Any] {
              health = health.filter { !$0.key.hasPrefix("repl") && !$0.key.hasPrefix("codex") }
              if let relayed = health["relayed"] as? [String] {
                health["relayed"] = relayed.filter { $0 != AudioSource.replies.bundle }
              }
              out["health"] = health
            }
            out.removeValue(forKey: "call")
            out.removeValue(forKey: "speaking")
            if var bands = out["bands"] as? [String: [Double]] {
              bands.removeValue(forKey: AudioSource.replies.bundle)
              out["bands"] = bands
            }
          }
          out["id"] = id
          out["event"] = "mix"
          send(out, to: c)
        }
      }
    }
  }

  private func handle(_ line: Data, _ connection: Connection) {
    connection.used = now
    let request: PlaybackRequest?
    let problem: PlaybackRequest.Fault?
    do {
      request = try PlaybackRequest(line)
      problem = nil
    } catch {
      request = nil
      problem = error as? PlaybackRequest.Fault
    }

    let peer = connection.peer
    let asksForDip =
      request?.operation == .dip && request?.app.lowercased() == AudioSource.music.bundle
    guard allowances[peer.rule, default: Allowance(at: now)].take(dip: asksForDip, now) else {
      connection.refusals += 1
      reply(connection, request?.id ?? problem?.id, "busy", "rate")
      if connection.refusals > 40 { close(connection) }
      return
    }
    connection.refusals = 0
    guard let request else {
      return reply(connection, problem?.id, "invalid", problem?.reason ?? "json")
    }

    // A verified short request counts even if it needs approval. An idle
    // socket, invalid message or saved permission never makes an app live.
    if enabled { activity.request(PlaybackPeer.key(peer.rule), at: Date()) }
    defer { publish() }
    switch request.operation {
    case .activity: return hook(request, connection, .replyActivity)
    case .mix: return hook(request, connection, .playbackMix)
    case .settings: return hook(request, connection, .replySettings)
    default: break
    }
    if request.operation == .stop {
      if let id = request.id, connection.hook?.0 == id {
        connection.hook = nil
        connection.mix = nil
        updateDemand()
        return reply(connection, id, "stopped", ok: true)
      }
      guard let id = request.id, connection.streams.removeValue(forKey: id) != nil else {
        return reply(connection, request.id, "invalid", "id")
      }
      connection.quiet.remove(id)
      updateDemand()
      return reply(connection, id, "stopped", ok: true)
    }
    let permission: PlaybackPermission = request.operation == .levels ? .soundLevels : .lowerSpotify
    guard let source = AudioSource(player: request.app),
      !own.contains(where: source.bundle.lowercased().hasPrefix),
      permission == .soundLevels || source == .music
    else {
      return reply(connection, request.id, "unavailable", "app")
    }
    guard apps.note(peer, permission) else {
      if apps.unreadable {
        fault = "storage"
        publish()
        return reply(connection, request.id, "unavailable", fault)
      }
      return reply(connection, request.id, "busy", "apps")
    }
    updateDemand()

    if let state = refusal(peer, permission) { return reply(connection, request.id, state) }

    switch request.operation {
    case .status:
      let (state, reason) = Self.words(board.state(source))
      reply(connection, request.id, state, reason, ok: state == "ready", includeControls: true)
    case .dip:
      guard !connection.late else { return reply(connection, request.id, "connecting") }
      switch board.dip(source, request.dip, app: peer.rule) {
      case .started:
        reply(connection, request.id, "dipping", ok: true)
        started(request.dip, peer)
      case .full:
        reply(connection, request.id, "busy", "dips")
      case .waiting(let state):
        let (word, reason) = Self.words(state)
        reply(connection, request.id, word, reason)
      }
    case .cancel:
      board.endDip(source, app: peer.rule, releaseMs: request.dip.releaseMs)
      if lowering?.rule == peer.rule {
        lowering?.until = now + Double(request.dip.releaseMs) / 1000
      }
      reply(connection, request.id, Self.words(board.state(source)).0, ok: true)
    case .levels:
      guard let id = request.id, id != connection.hook?.0 else {
        return reply(connection, nil, "invalid", "id")
      }
      guard
        connection.streams[id] != nil
          || connections.reduce(0, { $0 + $1.streams.count }) < Self.connectionLimit
      else {
        return reply(connection, id, "busy", "levels")
      }
      connection.streams[id] = source
      connection.quiet.remove(id)
      updateDemand()
      reply(connection, id, "listening", ok: true)
    case .stop, .activity, .mix, .settings:
      break
    }
  }

  private static func words(_ state: PlaybackBoard.State) -> (String, String) {
    switch state {
    case .idle: return ("idle", "")
    case .connecting: return ("connecting", "")
    case .listening: return ("connecting", "listening")
    case .ready: return ("ready", "")
    case .unavailable(let reason): return ("unavailable", reason)
    }
  }

  private func started(_ dip: PlaybackDip, _ peer: PlaybackPeer) {
    let length = Double(dip.attackMs + dip.holdMs + dip.releaseMs) / 1000
    lowering = (peer.name, peer.rule, now + length)
    queue.asyncAfter(deadline: .now() + .milliseconds(dip.attackMs + 40)) { [weak self] in
      self?.publish()
    }
    queue.asyncAfter(deadline: .now() + length + 0.1) { [weak self] in self?.publish() }
  }

  private func updateDemand() {
    var next = PlaybackDemand()
    if enabled && listener != nil {
      next.dips = apps.anyAllowed(.lowerSpotify)
      next.mix = connections.compactMap(\.mix).first ?? Mix()
      if connections.contains(where: { $0.hook?.1 == .replyActivity }) {
        next.mix.sources.insert(.replies)
      }
      for connection in connections
      where !connection.streams.isEmpty && refusal(connection.peer, .soundLevels) == nil {
        next.levels.formUnion(connection.streams.values)
      }
    }
    heard = heard.filter { next.levels.contains($0.key) }
    if next.levels.isEmpty {
      meter?.cancel()
      meter = nil
    } else if meter == nil {
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(
        deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(5)
      )
      timer.setEventHandler { [weak self] in self?.sendLevels() }
      meter = timer
      timer.resume()
    }
    guard next != demand else { return }
    demand = next
    serve(next)
  }

  private func sendLevels() {
    var readings = [AudioSource: [Double]]()
    for source in demand.levels {
      if let reading = board.levels(source) {
        readings[source] = reading
        heard[source] = now
      }
    }
    for connection in connections {
      for (id, source) in connection.streams {
        if let reading = readings[source] {
          connection.quiet.remove(id)
          func rounded(_ value: Double) -> Double { (min(1, value) * 10_000).rounded() / 10_000 }
          send(
            [
              "id": id, "event": "levels", "low": rounded(reading[0]), "mid": rounded(reading[1]),
              "high": rounded(reading[2]),
            ], to: connection)
        } else if now - (heard[source] ?? 0) > 0.5,
          connection.quiet.insert(id).inserted || now >= connection.nextHeartbeat
        {
          connection.nextHeartbeat = now + 25
          let (state, reason) = Self.words(board.state(source))
          var fields: [String: Any] = ["id": id, "event": "quiet", "state": state]
          if !reason.isEmpty { fields["reason"] = reason }
          send(fields, to: connection)
        }
      }
    }
  }

  private func reply(
    _ connection: Connection, _ id: String?, _ state: String, _ reason: String = "",
    ok: Bool = false, includeControls: Bool = false
  ) {
    var fields: [String: Any] = ["ok": ok, "state": state]
    if includeControls { fields["controls"] = PlaybackDip.controls }
    if let id { fields["id"] = id }
    if !reason.isEmpty { fields["reason"] = reason }
    send(fields, to: connection)
  }
  private func send(_ fields: [String: Any], to connection: Connection) {
    if connection.open && !write(fields, connection.fd) { close(connection) }
  }
  @discardableResult private func write(_ fields: [String: Any], _ fd: Int32) -> Bool {
    var fields = fields
    fields["v"] = PlaybackLink.version
    if fields["event"] == nil { fields["host"] = host }
    guard var line = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    else { return false }
    line.append(10)
    return line.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) } == line.count
  }

  private func publish() {
    var next = Report()
    next.enabled = enabled
    next.apps = apps.rows
    if enabled {
      let live = connections.compactMap { c -> String? in
        guard c.open, c.hook != nil || !c.streams.isEmpty else { return nil }
        return PlaybackPeer.key(c.peer.rule)
      }
      next.activity = activity.snapshot(apps: next.apps, live: Set(live), at: Date())
    }
    next.dips = board.dips
    if let dip = lowering, now > dip.until { lowering = nil }
    if !fault.isEmpty {
      (next.state, next.reason) = ("unavailable", fault)
    } else if enabled {
      let reduction = board.reduction(.music)
      if let dip = lowering, reduction > 0 {
        next.state = "dipping"
        next.app = dip.app
        next.reductionDb = reduction
      } else if demand.dips {
        (next.state, next.reason) = Self.words(board.state(.music))
      } else {
        let choices = next.apps.compactMap { $0.access[.lowerSpotify] }
        next.state = "waiting"
        next.reason = choices.isEmpty ? "apps" : choices.contains(.waiting) ? "approval" : "denied"
      }
    }
    guard next != report else { return }
    report = next
    changed?(next)
  }
}
