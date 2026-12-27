import Foundation

/// A nil end time means at least one subscription is still open. This is
/// connection state, not a claim about what the app is playing or hearing.
public struct ClientActivity: Identifiable, Equatable, Sendable {
  public let id: String
  public let name: String
  public let lastSeen: Date?
  public var connected: Bool { lastSeen == nil }
}

/// “Currently or recently communicating apps” are separate from saved grants.
/// Only the verified identity and contact time live here, in memory. Never
/// retain source names, request fields, audio, transcripts or individual events.
struct ClientActivityLog {
  static let lifetime: TimeInterval = 15 * 60
  static let limit = 16
  private var recent = [String: Date]()
  private var subscribed = Set<String>()
  var isEmpty: Bool { recent.isEmpty && subscribed.isEmpty }

  mutating func request(_ id: String, at now: Date) {
    if let previous = recent[id], (0..<1).contains(now.timeIntervalSince(previous)) { return }
    recent[id] = now
    if recent.count > Self.limit, let oldest = recent.min(by: { $0.value < $1.value }) {
      recent.removeValue(forKey: oldest.key)
    }
  }

  mutating func snapshot(apps: [PlaybackApp], live: Set<String>, at now: Date) -> [ClientActivity] {
    let known = Set(apps.map(\.id))
    let connected = live.intersection(known)
    for id in subscribed.subtracting(connected) where known.contains(id) { request(id, at: now) }
    subscribed = connected
    recent = recent.filter {
      known.contains($0.key) && !connected.contains($0.key)
        && (0..<Self.lifetime).contains(now.timeIntervalSince($0.value))
    }
    return apps.compactMap { app -> ClientActivity? in
      guard connected.contains(app.id) || recent[app.id] != nil else { return nil }
      return ClientActivity(id: app.id, name: app.name, lastSeen: recent[app.id])
    }.sorted { lhs, rhs in
      if lhs.connected != rhs.connected { return lhs.connected }
      if let a = lhs.lastSeen, let b = rhs.lastSeen, a != b { return a > b }
      if lhs.name == rhs.name { return lhs.id < rhs.id }
      return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
  }
}
