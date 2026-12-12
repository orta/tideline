import Foundation

/// Where things live. Must agree with daemon/paths.ts on macOS.
enum Paths {
  private static var env: [String: String] { ProcessInfo.processInfo.environment }
  private static var override: String? {
    guard let o = env["TIDELINE_HOME"], !o.isEmpty else { return nil }
    return o
  }

  static var home: URL {
    if let override { return URL(fileURLWithPath: override, isDirectory: true) }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Tideline", isDirectory: true)
  }

  static var socket: URL { home.appendingPathComponent("tideline.sock") }

  static var logs: URL {
    if let override { return URL(fileURLWithPath: override).appendingPathComponent("logs") }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/Tideline", isDirectory: true)
  }

  static var daemonLog: URL { logs.appendingPathComponent("daemon.log") }

  /// The daemon's sources: a checkout during development, otherwise the copy in the app bundle.
  static var daemonRoot: URL? {
    if let dev = env["TIDELINE_DAEMON_ROOT"], !dev.isEmpty {
      return URL(fileURLWithPath: dev, isDirectory: true)
    }
    if let bundled = Bundle.main.resourceURL?.appendingPathComponent("tideline", isDirectory: true),
      FileManager.default.fileExists(atPath: bundled.appendingPathComponent("daemon/cli.ts").path)
    {
      return bundled
    }
    return nil
  }
}

/// Apps started from Finder or at login don't get the shell's PATH, so ask the login shell.
enum LoginShell {
  static var shell: String {
    if let s = ProcessInfo.processInfo.environment["SHELL"], !s.isEmpty { return s }
    if let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell { return String(cString: sh) }
    return "/bin/zsh"
  }

  /// Runs a command in the login shell; returns the last line it printed (profiles can be chatty).
  static func run(_ command: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments = ["-lc", command]
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else {
      return nil
    }
    return text.split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespaces) }
  }

  static func path() -> String? { run("printf '\\n%s\\n' \"$PATH\"") }

  static func find(_ tool: String) -> String? {
    guard let p = run("command -v \(tool)"), p.hasPrefix("/") else { return nil }
    return p
  }
}
