import Foundation

/// The playback signal that microphone filters compare with the microphone.
/// Soundpost saves the choice. Each app opens it only while its own filter runs.
///
/// Use it for sound levels. It can contain every app's playback, so it must
/// never decide which app spoke a command. See `CommandSourceFilter`.
public struct SpeakerSource: Codable, Equatable, Sendable {
  public enum Mode: String, Codable, Sendable {
    /// Each app's own private capture of Mac playback. The default.
    case mac
    /// Two channels of an audio input, such as an interface's loopback.
    case device
    /// Stereo sound from a script or app through `SpeakerSource.socket`.
    case external
  }
  public var mode = Mode.mac
  public var deviceUID = ""
  /// Zero-based input channels.
  public var left = 0
  public var right = 1
  /// The exact left and right values from `inputChannelNames(deviceUID:)`.
  /// If the device later reports different names, the choice is not opened.
  public var channelNames = [String]()
  /// Optional so saved choices from earlier versions stay pinned to their input.
  public var onlyWhenOutput: Bool?
  public init() {}

  /// Ethan’s loopback follows an interface, while his Mac sometimes plays through
  /// a different speaker. A live input alone does not establish the output route.
  /// A separate mixer or a script may intentionally follow every output.
  public func resolved(forOutputUID uid: String?) -> Self {
    guard mode == .device, onlyWhenOutput == true, uid != deviceUID else { return self }
    var result = self
    result.mode = .mac
    return result
  }

  /// A device needs two different named channels. Other modes ignore those
  /// fields, so a device can stay remembered while Mac playback is in use.
  public var isValid: Bool {
    guard deviceUID.utf8.count <= 512, channelNames.count <= 2,
      channelNames.allSatisfy({ $0.utf8.count <= 256 })
    else { return false }
    guard mode == .device else { return true }
    return !deviceUID.isEmpty && left != right && channelNames.count == 2
      && (0..<256).contains(left) && (0..<256).contains(right)
  }

  /// The fixed address for `external`. The script or app listens here and the
  /// filtering app connects, so nothing about the microphone can be sent back.
  public static var socket: URL { LocalSocket.url("speaker-reference.sock") }

  static let key = "speakerReference"
  static func load(from domain: String) -> Self {
    guard let data = UserDefaults.standard.persistentDomain(forName: domain)?[key] as? Data,
      data.count <= 4096, let source = try? JSONDecoder().decode(Self.self, from: data),
      source.isValid
    else { return Self() }
    return source
  }
  public static var current: Self { cache.value }
  private static let cache = Cache()
  private final class Cache: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = SpeakerSource()
    var value: SpeakerSource { lock.withLock { snapshot } }
    init() {
      DistributedNotificationCenter.default().addObserver(
        self, selector: #selector(refresh), name: MicrophoneFilterSettings.changed, object: nil,
        suspensionBehavior: .coalesce)
      refresh()
    }
    @objc func refresh() {
      let updated = SpeakerSource.load(from: MicrophoneFilterSettings.domain)
      lock.withLock { snapshot = updated }
    }
  }

  /// Only Soundpost can save. An unfinished device choice is not written.
  @_spi(SoundpostHost) public func save() {
    guard Bundle.main.bundleIdentifier == MicrophoneFilterSettings.domain, isValid,
      let data = try? JSONEncoder().encode(self)
    else { return }
    UserDefaults.standard.set(data, forKey: Self.key)
    UserDefaults.standard.synchronize()
    Self.cache.refresh()
    DistributedNotificationCenter.default().postNotificationName(
      MicrophoneFilterSettings.changed, object: nil, userInfo: nil, deliverImmediately: true)
  }
}
