import Darwin
import Foundation

/// Unix sockets that only the current macOS user can reach. This does not use
/// `PlaybackLink`, because an app can build the filters without that client.
enum LocalSocket {
  static func url(_ name: String) -> URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/LumaBeat")
      .appendingPathComponent(name)
  }

  static func connect(_ path: String) -> Int32? {
    guard owned(path, S_IFSOCK) else { return nil }
    return make(path) { fd, address, size in
      Darwin.connect(fd, address, size) == 0 && sameUser(fd)
    }
  }

  /// Replaces a socket left by an earlier run. The caller must already be the
  /// only host, as Soundpost is while it holds its playback lock.
  static func listen(_ path: String) -> Int32? {
    var previous = stat()
    if lstat(path, &previous) == 0 {
      guard owned(path, S_IFSOCK), unlink(path) == 0 else { return nil }
    }
    let bound = make(path) { fd, address, size in Darwin.bind(fd, address, size) == 0 }
    guard let fd = bound else { return nil }
    guard chmod(path, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
      Darwin.close(fd)
      unlink(path)
      return nil
    }
    return fd
  }

  /// The next waiting connection from the same user, or nil when there is none.
  static func accept(_ listener: Int32) -> Int32? {
    while true {
      let fd = Darwin.accept(listener, nil, nil)
      guard fd >= 0 else {
        if errno == EINTR || errno == ECONNABORTED { continue }
        return nil
      }
      if sameUser(fd), prepare(fd) { return fd }
      Darwin.close(fd)
    }
  }

  private static func make(
    _ path: String, _ attach: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Bool
  ) -> Int32? {
    guard owned((path as NSString).deletingLastPathComponent, S_IFDIR) else { return nil }
    var address = sockaddr_un()
    let name = path.utf8CString
    guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { field in
      name.withUnsafeBytes { field.copyBytes(from: $0) }
    }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    guard prepare(fd) else { Darwin.close(fd); return nil }
    let attached = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        attach(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard attached else {
      Darwin.close(fd)
      return nil
    }
    return fd
  }

  private static func prepare(_ fd: Int32) -> Bool {
    var one: Int32 = 1
    return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
      && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
  }

  private static func sameUser(_ fd: Int32) -> Bool {
    var uid = uid_t.max
    var gid = gid_t.max
    return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
  }

  // Another user must not be able to replace the folder, socket or listener.
  private static func owned(_ path: String, _ kind: mode_t) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && info.st_mode & S_IFMT == kind
      && info.st_uid == geteuid() && info.st_mode & 0o022 == 0
  }
}
