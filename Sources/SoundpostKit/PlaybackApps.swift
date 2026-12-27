import Foundation

public enum PlaybackAccess: String, Codable, Sendable {
  case allowed, waiting, denied
}

public enum PlaybackPermission: String, Codable, CaseIterable, Sendable {
  case lowerSpotify
  case soundLevels
  case replyActivity
  case playbackMix
  case replySettings
}

public struct PlaybackApp: Equatable, Identifiable, Sendable {
  public let id: String
  public let name: String
  public let team: String
  public let sameDeveloper: Bool
  public let access: [PlaybackPermission: PlaybackAccess]

  public internal(set) var timing: PlaybackDip?
  public var summary: [String: String] {
    var result = ["id": id, "name": name]
    for (permission, choice) in access { result[permission.rawValue] = choice.rawValue }
    return result
  }
}

struct PlaybackApps {
  struct Entry: Codable, Equatable {
    let rule: String
    var name: String
    let team: String
    var asked: [PlaybackPermission]
    var choices: [String: Bool]
    var timing: PlaybackDip?
  }
  private struct Saved: Codable {
    var version = 1
    var apps = [Entry]()
  }
  static let limit = 32
  private let file: URL
  private let team: String
  private(set) var entries = [Entry]()
  private(set) var unreadable = false

  init(directory: URL, team: String) {
    file = directory.appendingPathComponent("soundpost-access.json")
    self.team = team
    do {
      let data = try Data(contentsOf: file)
      guard data.count < 262_144,
        let saved = try? JSONDecoder().decode(Saved.self, from: data),
        saved.version == 1, saved.apps.count <= Self.limit,
        Set(saved.apps.map(\.rule)).count == saved.apps.count,
        saved.apps.allSatisfy({ Set($0.asked).count == $0.asked.count && $0.timing?.isValid != false })
      else {
        unreadable = true
        return
      }
      entries = saved.apps
    } catch let error as NSError
      where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
    {
    } catch { unreadable = true }
  }

  private func access(_ entry: Entry, _ permission: PlaybackPermission) -> PlaybackAccess {
    if let choice = entry.choices[permission.rawValue] { return choice ? .allowed : .denied }
    return .waiting
  }
  func access(_ peer: PlaybackPeer, _ permission: PlaybackPermission) -> PlaybackAccess {
    entries.first { $0.rule == peer.rule }.map { access($0, permission) } ?? .waiting
  }
  func anyAllowed(_ permission: PlaybackPermission) -> Bool {
    entries.contains { $0.asked.contains(permission) && access($0, permission) == .allowed }
  }
  func notAllowed(_ permission: PlaybackPermission) -> [String] {
    entries.filter { access($0, permission) != .allowed }.map(\.rule)
  }
  // A signed command-line helper may have only an executable name. Show the
  // product name when the verified identifier ends in that
  // exact name. Never use a display label to identify a peer or grant access.
  static func label(name: String, rule: String, team: String) -> String {
    let prefix = "anchor apple generic and identifier \""
    guard !team.isEmpty, rule.hasPrefix(prefix),
      let identifier = rule.dropFirst(prefix.count).split(separator: "\"").first else { return name }
    let parts = identifier.split(separator: ".")
    guard parts.count >= 4, parts.last == Substring(name), let first = parts[parts.count - 2].first,
      first.isUppercase else { return name }
    let product = String(parts[parts.count - 2])
    guard product.count <= 40, product != name else { return name }
    let words = product.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
    return words
  }

  var rows: [PlaybackApp] {
    entries.map { entry in
      PlaybackApp(
        id: PlaybackPeer.key(entry.rule),
        name: Self.label(name: entry.name, rule: entry.rule, team: entry.team), team: entry.team,
        sameDeveloper: !team.isEmpty && entry.team == team,
        access: Dictionary(uniqueKeysWithValues: entry.asked.map { ($0, access(entry, $0)) }), timing: entry.timing)
    }
  }

  mutating func note(_ peer: PlaybackPeer, _ permission: PlaybackPermission) -> Bool {
    guard !unreadable else { return false }
    let before = entries
    if let index = entries.firstIndex(where: { $0.rule == peer.rule }) {
      guard entries[index].name != peer.name || !entries[index].asked.contains(permission) else {
        return true
      }
      entries[index].name = peer.name
      if !entries[index].asked.contains(permission) { entries[index].asked.append(permission) }
    } else {
      if peer.team.isEmpty {
        entries.removeAll { $0.team.isEmpty && $0.name == peer.name && $0.choices.isEmpty }
      }
      if entries.count >= Self.limit {
        guard
          let unused = entries.firstIndex(where: { entry in
            entry.choices.isEmpty && !entry.asked.contains { access(entry, $0) == .allowed }
          })
        else { return false }
        entries.remove(at: unused)
      }
      entries.append(
        Entry(rule: peer.rule, name: peer.name, team: peer.team, asked: [permission], choices: [:]))
    }
    do { try save() } catch {
      entries = before
      unreadable = true
      return false
    }
    return true
  }
  mutating func choose(_ id: String, _ permission: PlaybackPermission, _ allowed: Bool) throws {
    guard let index = entries.firstIndex(where: { PlaybackPeer.key($0.rule) == id }) else { return }
    let before = entries
    entries[index].choices[permission.rawValue] = allowed
    do { try save() } catch {
      entries = before
      throw error
    }
  }
  mutating func setTiming(_ id: String, _ timing: PlaybackDip?) throws {
    guard let index = entries.firstIndex(where: { PlaybackPeer.key($0.rule) == id }),
      entries[index].asked.contains(.lowerSpotify), timing?.isValid != false
    else { throw PlaybackHost.Fault.invalid }
    let before = entries
    entries[index].timing = timing
    do { try save() } catch {
      entries = before
      throw error
    }
  }

  mutating func forget(_ id: String) throws {
    let before = entries
    entries.removeAll { PlaybackPeer.key($0.rule) == id }
    do { try save() } catch {
      entries = before
      throw error
    }
  }

  private func save() throws {
    guard !unreadable else { throw PlaybackHost.Fault.storage }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    try encoder.encode(Saved(apps: entries)).write(to: file, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }
}
