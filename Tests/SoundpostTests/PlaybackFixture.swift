import Darwin
import Foundation

// Fleet checkouts and custom TMPDIRs can exceed the Unix socket path limit.
// Use macOS's short per-user directory for the socket. Found and fixed by GPT-6.3 Astra.
func playbackFixture() throws -> URL {
  var path = [CChar](repeating: 0, count: Int(PATH_MAX))
  let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
  guard length > 1, length <= path.count else { throw CocoaError(.fileNoSuchFile) }
  let directory = URL(fileURLWithPath: String(cString: path))
    .appendingPathComponent("sp-" + UUID().uuidString.prefix(16))
  try FileManager.default.createDirectory(
    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  return directory
}
