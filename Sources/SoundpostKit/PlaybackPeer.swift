import CryptoKit
import Darwin
import Foundation
import Security

struct PlaybackPeer: Equatable {
  let rule: String
  let name: String
  let team: String

  static func key(_ rule: String) -> String {
    SHA256.hash(data: Data(rule.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  static func connected(_ fd: Int32) -> Self? {
    var uid: uid_t = 0
    var gid: gid_t = 0
    var token = audit_token_t()
    var size = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
      getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
      size == MemoryLayout<audit_token_t>.size
    else { return nil }
    let attributes =
      [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
    var guest: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest
    else { return nil }
    return running(guest)
  }

  static func ownTeam() -> String { signingTeam }
  private static let signingTeam: String = {
    var code: SecCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return "" }
    return running(code)?.team ?? ""
  }()

  private static func running(_ code: SecCode) -> Self? {
    var disk: SecStaticCode?
    guard SecCodeCheckValidity(code, [], nil) == errSecSuccess,
      SecCodeCopyStaticCode(code, [], &disk) == errSecSuccess, let disk
    else { return nil }
    return identity(disk) { SecCodeCheckValidity(code, [], $0) == errSecSuccess }
  }

  static func identity(_ code: SecStaticCode, meets: (SecRequirement) -> Bool) -> Self? {
    func passes(_ rule: String) -> Bool {
      var requirement: SecRequirement?
      guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
        let requirement
      else { return false }
      return meets(requirement)
    }
    guard !passes("anchor apple") else { return nil }
    var information: CFDictionary?
    guard
      SecCodeCopySigningInformation(
        code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
      let fields = information as? [String: Any],
      let hash = fields[kSecCodeInfoUnique as String] as? Data
    else { return nil }
    let identifier = fields[kSecCodeInfoIdentifier as String] as? String ?? ""
    guard !identifier.lowercased().hasPrefix("com.apple.") else { return nil }
    let name = title(code, info: fields[kSecCodeInfoPList as String] as? [String: Any]) ?? identifier
    if let team = fields[kSecCodeInfoTeamIdentifier as String] as? String,
      team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
      identifier.range(of: "^[A-Za-z0-9.-]{1,160}$", options: .regularExpression) != nil
    {
      let rule =
        "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
      if passes(rule) { return Self(rule: rule, name: name, team: team) }
    }
    let rule = "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
    return passes(rule) ? Self(rule: rule, name: name, team: "") : nil
  }

  private static func title(_ code: SecStaticCode, info: [String: Any]?) -> String? {
    var location: CFURL?
    guard SecCodeCopyPath(code, [], &location) == errSecSuccess, let url = location as URL? else {
      return nil
    }
    if url.lastPathComponent == "soundpostctl" { return "soundpostctl (any local script)" }
    var app = URL(fileURLWithPath: "/")
    for part in url.pathComponents.dropFirst() {
      app.appendPathComponent(part)
      if part.hasSuffix(".app") {
        let info = Bundle(url: app)?.infoDictionary
        return clean(
          info?["CFBundleDisplayName"] as? String ?? info?["CFBundleName"] as? String
            ?? app.deletingPathExtension().lastPathComponent)
      }
    }
    // Standalone tools can embed a signed display name without an app bundle.
    if let display = info?["CFBundleDisplayName"] as? String, let name = clean(display) {
      return name
    }
    return clean(url.lastPathComponent)
  }
  static func clean(_ name: String) -> String? {
    let hidden = CharacterSet.controlCharacters.union(.newlines).union(.illegalCharacters)
    let text = String(String.UnicodeScalarView(name.unicodeScalars.filter { !hidden.contains($0) }))
      .trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : String(text.prefix(60))
  }
}

extension PlaybackApp {
  /// A reading identifies its sender through the same code requirement as App Access.
  /// Permission to play a short sound alone never grants a filter connection.
  public var canReportFilter: Bool {
    [.playbackMix, .soundLevels, .replyActivity].contains { access[$0] == .allowed }
  }
  public static func filterSender(_ fd: Int32, permitted: Set<String>) -> String? {
    guard let peer = PlaybackPeer.connected(fd) else { return nil }
    let id = PlaybackPeer.key(peer.rule)
    return permitted.contains(id) ? id : nil
  }
}
