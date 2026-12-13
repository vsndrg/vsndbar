// AeroSpace, over its sockets (no CLI process per event or click):
// - state: the patched server (aerospace patches/bar-state.patch) pushes every
//   workspace with its monitor, visibility and apps as one JSON line per
//   change; the current state comes right after connecting.
// - commands: the server's own socket, the protocol the `aerospace` CLI speaks.

import AppKit
import notify

struct AeroWorkspace: Decodable, Equatable {
  let name: String
  /// NSScreen index, 1-based
  let monitor: Int
  let visible: Bool
  /// bundle ids, once each, ordered like `list-windows` (by app name)
  let apps: [String]
}

struct AeroState: Decodable, Equatable {
  let focused: String
  let workspaces: [AeroWorkspace]
}

final class AeroSpace {
  var onState: ((AeroState) -> Void)?
  private static var commandSocketLock = os_unfair_lock()
  private static var _activeCommandSocket = Config.aerospaceSocket
  static var activeCommandSocket: String {
    get {
      os_unfair_lock_lock(&commandSocketLock)
      defer { os_unfair_lock_unlock(&commandSocketLock) }
      return _activeCommandSocket
    }
    set {
      os_unfair_lock_lock(&commandSocketLock)
      _activeCommandSocket = newValue
      os_unfair_lock_unlock(&commandSocketLock)
    }
  }
  private var fd: Int32 = -1
  private var source: DispatchSourceRead?
  private var buffer = Data()
  private var chunk = [UInt8](repeating: 0, count: 65536)
  private let decoder = JSONDecoder()
  private var retry: DispatchWorkItem?
  private var launches: NSKeyValueObservation?
  private var vsndwmToken: Int32 = 0

  func start() {
    // AeroSpace (re)started: its socket shows up a moment after launch.
    // didLaunchApplicationNotification skips LSUIElement apps (AeroSpace is
    // one); runningApplications' KVO covers every app.
    launches = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak self] _, change in
      guard let self, self.fd < 0, change.kind == .insertion,
            change.newValue?.contains(where: { $0.bundleIdentifier == Config.aerospaceApp }) == true
      else { return }
      DispatchQueue.main.async { self.connect(attempt: 0) }
    }
    // vsnd-wm (yabai companion) (re)started
    notify_register_dispatch(Config.vsndwmStartedNotification, &vsndwmToken, .main) { [weak self] _ in
      self?.disconnect()
      self?.connect(attempt: 0)
    }
    connect(attempt: 0)
  }

  private func disconnect() {
    source?.cancel()
    source = nil
    fd = -1
    buffer.removeAll()
  }

  /// Retries for ~10s (WM starting up); after that only its next launch
  /// reconnects.
  private func connect(attempt: Int) {
    guard fd < 0 else { return }
    retry?.cancel()
    retry = nil
    let candidates: [(bar: String, cmd: String)] = [
      (Config.vsndwmBarSocket, Config.vsndwmSocket),
      (Config.aerospaceBarSocket, Config.aerospaceSocket),
    ]
    for c in candidates {
      let s = socket(AF_UNIX, SOCK_STREAM, 0)
      guard s >= 0 else { continue }
      if unixConnect(s, c.bar) {
        let flags = fcntl(s, F_GETFL)
        if flags >= 0 { _ = fcntl(s, F_SETFL, flags | O_NONBLOCK) }
        Self.activeCommandSocket = c.cmd
        fd = s
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: .main)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.setCancelHandler { close(s) }
        src.resume()
        source = src
        return
      }
      close(s)
    }
    guard attempt < 40 else { return }
    let w = DispatchWorkItem { [weak self] in self?.connect(attempt: attempt + 1) }
    retry = w
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
  }

  private func readAvailable() {
    let n = read(fd, &chunk, chunk.count)
    if n <= 0 {
      if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
      // Backend quit: try reconnecting (another backend may be taking over)
      disconnect()
      connect(attempt: 0)
      return
    }
    buffer.append(contentsOf: chunk[0..<n])
    // only the newest complete line matters
    guard let end = buffer.lastIndex(of: 0x0A) else { return }
    let lines = buffer[buffer.startIndex..<end]
    let start = lines.lastIndex(of: 0x0A).map { lines.index(after: $0) } ?? lines.startIndex
    let line = Data(buffer[start..<end])
    buffer.removeSubrange(buffer.startIndex...end)
    if let state = try? decoder.decode(AeroState.self, from: line) { onState?(state) }
  }

  /// Runs a WM command (like `workspace 3`) without waiting for its answer.
  static func run(_ args: [String]) {
    let targetSocket = activeCommandSocket
    DispatchQueue.global(qos: .userInteractive).async {
      let s = socket(AF_UNIX, SOCK_STREAM, 0)
      guard s >= 0 else { return }
      defer { close(s) }
      var one: Int32 = 1
      setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
      var tv = timeval(tv_sec: 2, tv_usec: 0)
      setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
      setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
      guard unixConnect(s, targetSocket) else { return }
      let request: [String: Any] = ["args": args, "stdin": "", "windowId": NSNull(), "workspace": NSNull()]
      guard let data = try? JSONSerialization.data(withJSONObject: request) else { return }
      let sent = data.withUnsafeBytes { buf -> Bool in
        guard let base = buf.baseAddress else { return false }
        var off = 0
        while off < buf.count {
          let n = Darwin.write(s, base + off, buf.count - off)
          if n < 0 && errno == EINTR { continue }
          if n <= 0 { return false }
          off += n
        }
        return true
      }
      guard sent else { return }
      // the answer comes once the command has run
      var answer = [UInt8](repeating: 0, count: 4096)
      _ = read(s, &answer, answer.count)
    }
  }
}

func unixConnect(_ fd: Int32, _ path: String) -> Bool {
  var addr = sockaddr_un()
  addr.sun_family = sa_family_t(AF_UNIX)
  let bytes = Array(path.utf8.prefix(MemoryLayout.size(ofValue: addr.sun_path) - 1))
  withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
  return withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
    }
  }
}
