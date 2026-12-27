import Darwin
import Foundation
import SoundpostClient

public struct ReplyPlaybackChoice: Equatable {
  public var enabled: Bool
  public var amount: Int
  public var apps: Bool
  public var sources = [SourceRule]()
  public static let amounts = 3...24
  public static let initial = Self(enabled: false, amount: 12)
  public init(enabled: Bool, amount: Int, apps: Bool = false) {
    self.enabled = enabled
    self.amount = amount
    self.apps = apps
  }
}

public final class PlaybackHost {
  public static var directory: URL {
    // Keep v1 clients on the same socket and interlock with pre-migration hosts.
    PlaybackLink.socket.deletingLastPathComponent()
  }
  public enum Fault: Error { case busy, storage, invalid }
  private let fd: Int32
  private let preferences: SoundpostPreferences
  var directory: URL { preferences.directory }
  private var file: URL { directory.appendingPathComponent("soundpost.json") }

  public convenience init(directory: URL = PlaybackHost.directory) throws {
    try self.init(preferences: SoundpostPreferences(directory: directory))
  }

  public init(preferences: SoundpostPreferences) throws {
    self.preferences = preferences
    fd = try Self.lock("reply-audio.lock", at: preferences.directory)
  }

  fileprivate static func lock(_ name: String, at directory: URL) throws -> Int32 {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    var info = stat()
    guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      info.st_uid == geteuid(), info.st_mode & 0o022 == 0
    else { throw Fault.storage }
    let lock = directory.appendingPathComponent(name).path
    let fd = open(lock, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Fault.storage }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      let busy = errno == EWOULDBLOCK
      close(fd)
      throw busy ? Fault.busy : Fault.storage
    }
    return fd
  }

  private static func fields(at file: URL) throws -> [String: Any] {
    let bytes: Data
    do { bytes = try Data(contentsOf: file) } catch let error as NSError
      where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
    {
      return [:]
    }
    guard let values = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
      throw Fault.invalid
    }
    return values
  }

  private static func choice(_ fields: [String: Any]) throws -> ReplyPlaybackChoice {
    var choice = ReplyPlaybackChoice.initial
    func flag(_ key: String) throws -> Bool {
      guard let value = fields[key] else { return false }
      guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
        throw Fault.invalid
      }
      return number.boolValue
    }
    choice.enabled = try flag("spotifyDucking")
    choice.apps = try flag("appDucking")
    if let value = fields["spotifyDuckingDb"] {
      guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        let amount = value as? Int, ReplyPlaybackChoice.amounts.contains(amount)
      else { throw Fault.invalid }
      choice.amount = amount
    }
    if let raw = fields["sources"] {
      let data = try JSONSerialization.data(withJSONObject: raw, options: .fragmentsAllowed)
      let rules = try JSONDecoder().decode([SourceRule].self, from: data)
      guard SourceRule.valid(rules) else { throw Fault.invalid }
      choice.sources = rules
    }
    return choice
  }

  public static func read(at directory: URL = directory) throws -> ReplyPlaybackChoice {
    try choice(fields(at: directory.appendingPathComponent("soundpost.json")))
  }

  // Carry the amount of the old “Spotify dip” across once. A reply preference
  // never grants capture, access for another app, or a dip on send. — GPT-6.3 Astra
  public static func previousReplyAmount(at directory: URL = directory) -> Int? {
    let current = directory.appendingPathComponent("soundpost.json")
    guard !FileManager.default.fileExists(atPath: current.path),
      let old = try? fields(at: directory.appendingPathComponent("timing.json")),
      let amount = old["spotifyDuckingDb"],
      let validated = try? choice(["spotifyDuckingDb": amount])
    else { return nil }
    return validated.amount
  }

  func initialChoice(waitingAmount: Int? = nil) throws -> ReplyPlaybackChoice {
    // An explicit Soundpost edit wins. Otherwise prefer the last value from the old
    // host, even if it changed while we waited. A new lighting client can
    // drop the retired field on its first save before we acquire the lock.
    if !FileManager.default.fileExists(atPath: file.path),
      let db = Self.previousReplyAmount(at: directory) ?? waitingAmount,
      ReplyPlaybackChoice.amounts.contains(db)
    {
      return try save(enabled: false, amount: db, apps: false)
    }
    return try Self.read(at: directory)
  }

  public func save(enabled: Bool?, amount: Int?, apps: Bool? = nil, sources: [SourceRule]? = nil) throws -> ReplyPlaybackChoice {
    try Self.save(at: file, enabled: enabled, amount: amount, apps: apps, sources: sources)
  }

  fileprivate static func save(at file: URL, enabled: Bool?, amount: Int?, apps: Bool?, sources: [SourceRule]? = nil) throws
    -> ReplyPlaybackChoice
  {
    var values = try Self.fields(at: file)
    let previous = try Self.choice(values)
    if let sources {
      guard SourceRule.valid(sources) else { throw Fault.invalid }
      values["sources"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sources))
    }
    if let enabled { values["spotifyDucking"] = enabled }
    if let amount { values["spotifyDuckingDb"] = amount }
    if let apps { values["appDucking"] = apps }
    let next = try Self.choice(values)
    // Persist even the default amount on first import so it cannot drift later.
    if next != previous || (amount != nil && !FileManager.default.fileExists(atPath: file.path)) {
      let data = try JSONSerialization.data(withJSONObject: values)
      try data.write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      guard try Self.choice(Self.fields(at: file)) == next else { throw Fault.storage }
    }
    return next
  }

  deinit { close(fd) }
}

/// Settings belong to Soundpost even when a previous app owns playback.
/// This lock spans handover. Editing settings never opens the audio socket,
/// changes the old host's files, or activates a capture device.
public final class SoundpostPreferences {
  fileprivate let directory: URL
  private let fd: Int32
  private var fallback: Int?

  public init(directory: URL = PlaybackHost.directory) throws {
    self.directory = directory
    fd = try PlaybackHost.lock("soundpost-settings.lock", at: directory)
    fallback = PlaybackHost.previousReplyAmount(at: directory)
  }

  deinit { close(fd) }

  public func read() throws -> ReplyPlaybackChoice {
    if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("soundpost.json").path) {
      fallback = PlaybackHost.previousReplyAmount(at: directory) ?? fallback
      if let fallback { return ReplyPlaybackChoice(enabled: false, amount: fallback) }
    }
    return try PlaybackHost.read(at: directory)
  }

  public func save(replies: Bool?, amount: Int?, clients: Bool?, sources: [SourceRule]? = nil) throws -> ReplyPlaybackChoice {
    let current = try read()
    return try PlaybackHost.save(
      at: directory.appendingPathComponent("soundpost.json"),
      enabled: replies ?? current.enabled, amount: amount ?? current.amount, apps: clients ?? current.apps, sources: sources)
  }

  // Only previously authenticated requests can appear while waiting.
  public func permissions() throws -> [PlaybackApp] {
    let apps = PlaybackApps(directory: directory, team: PlaybackPeer.ownTeam())
    guard !apps.unreadable else { throw PlaybackHost.Fault.storage }
    return apps.rows
  }

  public func edit(_ id: String, permission: PlaybackPermission?, allowed: Bool = false) throws {
    var apps = PlaybackApps(directory: directory, team: PlaybackPeer.ownTeam())
    guard !apps.unreadable, let app = apps.rows.first(where: { $0.id == id }) else {
      throw PlaybackHost.Fault.storage
    }
    if let permission {
      guard app.access[permission] != nil else { throw PlaybackHost.Fault.invalid }
      try apps.choose(id, permission, allowed)
    } else {
      try apps.forget(id)
    }
  }
}
