import Foundation

/// Starts the daemon and restarts it if it dies. If a daemon is already listening (one started in a
/// terminal, say), the app leaves it alone and just connects.
final class Supervisor {
  enum State: Equatable {
    case idle, running, external
    case failed(String)
  }

  /// Delivered on the main queue.
  var onChange: ((State) -> Void)?

  private let queue = DispatchQueue(label: "tideline.supervisor")
  private var process: Process?
  private var stopping = false
  private var restartDelay: TimeInterval = 1
  private var state: State = .idle {
    didSet {
      let s = state
      DispatchQueue.main.async { self.onChange?(s) }
    }
  }

  func start() {
    queue.async { self.launch() }
  }

  /// The app reached the daemon, so a later crash should restart it quickly again.
  func markHealthy() {
    queue.async { self.restartDelay = 1 }
  }

  /// SIGTERM, which lets the daemon finish its tick and remove its socket; SIGKILL after 3s.
  func stop() {
    let running: Process? = queue.sync {
      stopping = true
      return process
    }
    guard let p = running, p.isRunning else { return }
    p.terminate()
    let deadline = Date().addingTimeInterval(3)
    while p.isRunning && Date() < deadline { usleep(50_000) }
    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
  }

  // MARK: - On the queue

  private func launch() {
    guard !stopping, process == nil else { return }
    if RPCConnection.isLive(Paths.socket.path) {
      state = .external
      return
    }
    guard let root = Paths.daemonRoot else {
      state = .failed("Can't find the daemon's sources")
      return
    }
    guard let deno = Self.findDeno() else {
      state = .failed("Tideline needs Deno: https://deno.com")
      return
    }

    // Run from the data folder, never from the bundle: rebuilding or updating the app replaces the
    // bundle, and a process whose working directory is gone can't spawn anything (Deno resolves
    // even an absolute cwd against its own). So deno.json is named rather than found from the cwd.
    let home = Paths.home
    try? FileManager.default.createDirectory(
      at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let p = Process()
    p.executableURL = URL(fileURLWithPath: deno)
    p.arguments = [
      "run", "-A", "--quiet", "--frozen",
      "--config", root.appendingPathComponent("deno.json").path,
      root.appendingPathComponent("daemon/cli.ts").path, "daemon",
    ]
    p.currentDirectoryURL = home
    p.environment = Self.environment()
    let log = Self.openLog()
    p.standardOutput = log
    p.standardError = log
    p.standardInput = FileHandle.nullDevice
    p.terminationHandler = { [weak self] proc in
      self?.queue.async { self?.exited(proc) }
    }
    do {
      try p.run()
      process = p
      state = .running
    } catch {
      state = .failed("Couldn't start the daemon: \(error.localizedDescription)")
      scheduleRestart()
    }
  }

  private func exited(_ p: Process) {
    process = nil
    guard !stopping else { return }
    if p.terminationStatus == 3 {  // ALREADY_RUNNING_EXIT in daemon/server.ts
      state = .external
      return
    }
    state = .failed("The daemon stopped (exit \(p.terminationStatus)); restarting")
    scheduleRestart()
  }

  private func scheduleRestart() {
    let delay = restartDelay
    restartDelay = min(restartDelay * 2, 60)
    queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.launch() }
  }

  // MARK: - Helpers

  /// The deno shipped next to the app's binary (app/build.sh puts it there), else the user's own,
  /// which is what `swift run` during development gets.
  static func findDeno() -> String? {
    if let bundled = Bundle.main.executableURL?.deletingLastPathComponent()
      .appendingPathComponent("deno").path,
      FileManager.default.isExecutableFile(atPath: bundled)
    {
      return bundled
    }
    if let found = LoginShell.find("deno") { return found }
    let fallback = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".deno/bin/deno").path
    return FileManager.default.isExecutableFile(atPath: fallback) ? fallback : nil
  }

  /// The app's environment, plus the login shell's PATH so the daemon can find claude.
  private static func environment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    if let path = LoginShell.path(), !path.isEmpty { env["PATH"] = path }
    env["SHELL"] = LoginShell.shell
    env["NO_COLOR"] = "1"
    return env
  }

  /// The log names items, and items can quote messages (Signal), so it's the user's alone.
  private static func openLog() -> FileHandle {
    let fm = FileManager.default
    let url = Paths.daemonLog
    let dir = url.deletingLastPathComponent()
    try? fm.createDirectory(
      at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    if size > 5_000_000 || !fm.fileExists(atPath: url.path) {
      fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    guard let handle = try? FileHandle(forWritingTo: url) else { return FileHandle.nullDevice }
    handle.seekToEndOfFile()
    return handle
  }
}
