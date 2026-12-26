import AppKit
import CoreAudio

struct AudioSource: Hashable {
  let bundle: String
  static let music = AudioSource(bundle: "com.spotify.client")
  static let replies = AudioSource(bundle: "com.openai.codex")
  static let standardPlayers = [
    music, AudioSource(bundle: "com.pioneerdj.rekordboxdj"), AudioSource(bundle: "com.apple.Music"),
  ]
  private init(bundle: String) { self.bundle = bundle }
  init?(player: String) {
    let id = player.lowercased()
    guard !id.hasPrefix("com.openai.codex"), !id.hasPrefix("com.ethansk.lumabeat"),
      id.utf8.count <= 160,
      id.range(of: "^[a-z0-9-]+([.][a-z0-9-]+)+$", options: .regularExpression) != nil
    else { return nil }
    bundle = id == Self.music.bundle ? id : player
  }
  var rawValue: String { self == .replies ? "replies" : "music" }
  var name: String {
    guard let path = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
      return bundle
    }
    return path.deletingPathExtension().lastPathComponent
  }
  var app: NSRunningApplication? {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).filter {
      !$0.isTerminated
    }
    return apps.count == 1 ? apps.first : nil
  }
  struct Inventory {
    let processes = audioIDs(
      AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList
    )
    .map { ($0, pid_t(bitPattern: audioNumber($0, kAudioProcessPropertyPID))) }
  }
  func owners(in snapshot: Inventory? = nil) -> [AudioOwner] {
    guard let app, let root = app.bundleURL?.resolvingSymlinksInPath().path else { return [] }
    if self != .replies {
      guard !root.contains(".app/Contents/"),
        app.bundleIdentifier?.lowercased() == bundle.lowercased()
      else { return [] }
    }
    let parent = app.processIdentifier
    return (snapshot ?? Inventory()).processes.compactMap { id, pid in
      guard pid > 0 else { return nil }
      var ancestor = pid
      for _ in 0..<5 where ancestor > 1 && ancestor != parent { ancestor = parentOf(ancestor) }
      guard ancestor == parent else { return nil }
      var path = [CChar](repeating: 0, count: 4096)
      guard proc_pidpath(pid, &path, 4096) > 0 else { return nil }
      let file = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
      guard file.path.hasPrefix(root + "/Contents/") else { return nil }
      if self == .replies && (parentOf(pid) != parent || !isAudioService(pid)) { return nil }
      return AudioOwner(
        id: id, pid: pid, name: file.lastPathComponent,
        running: audioNumber(id, kAudioProcessPropertyIsRunningOutput) == 1)
    }.sorted { $0.id < $1.id }
  }
}
struct AudioOwner: Equatable {
  let id: AudioObjectID, pid: pid_t, name: String, running: Bool
}
func parentOf(_ pid: pid_t) -> pid_t {
  var info = proc_bsdinfo()
  let size = Int32(MemoryLayout.size(ofValue: info))
  return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : -1
}
private func isAudioService(_ pid: pid_t) -> Bool {
  var query: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
  var n = 0
  guard sysctl(&query, 3, nil, &n, nil, 0) == 0, n > 4, n <= 1_048_576 else { return false }
  var bytes = [UInt8](repeating: 0, count: n)
  guard sysctl(&query, 3, &bytes, &n, nil, 0) == 0, n > 4 else { return false }
  let argc = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
  guard argc > 0 && argc < 8192 else { return false }
  return bytes[4..<n].split(separator: 0).dropFirst().prefix(argc).contains {
    $0.elementsEqual("--utility-sub-type=audio.mojom.AudioService".utf8)
  }
}
func audioNumber(_ id: AudioObjectID, _ key: AudioObjectPropertySelector) -> UInt32 {
  var addr = AudioObjectPropertyAddress(
    mSelector: key, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
  var value: UInt32 = 0
  var size: UInt32 = 4
  return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr && size == 4
    ? value : 0
}
func audioIDs(
  _ id: AudioObjectID, _ key: AudioObjectPropertySelector,
  scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> [UInt32] {
  var addr = AudioObjectPropertyAddress(mSelector: key, mScope: scope, mElement: 0)
  var size: UInt32 = 0
  guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0, size % 4 == 0
  else { return [] }
  var result = [UInt32](repeating: 0, count: Int(size / 4))
  guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &result) == noErr else { return [] }
  return Array(result.prefix(Int(size / 4)))
}

struct PlayerSelection {
  var current: AudioSource?
  var lastSound = -Double.infinity
  mutating func choose(_ inputs: [AudioSource: [Double]], now: Double) -> AudioSource? {
    let strengths = inputs.mapValues { v in hypot(hypot(v[0], v[1]), v[2]) }.filter {
      $0.value >= 0.0006
    }
    if let current, strengths[current] != nil {
      lastSound = now
      return current
    }
    if current != nil && now - lastSound < 0.18 { return nil }
    current =
      strengths.max { a, b in a.value == b.value ? a.key.bundle > b.key.bundle : a.value < b.value
      }?.key
    if current != nil { lastSound = now }
    return current
  }
}
