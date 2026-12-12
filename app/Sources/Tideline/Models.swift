import Foundation

// Mirrors daemon/views.ts. Change both together.

struct Person: Codable, Hashable {
  let name: String
  let role: String
}

struct LineItem: Codable, Identifiable, Hashable {
  let id: String
  let alias: Int
  let title: String
  let status: String
  let importance: Double
  /// Floating items only.
  let visibility: Double?
  let lastActivity: String
  let people: [Person]
  let url: String?
  let source: String?
}

struct LineResponse: Codable {
  let floating: [LineItem]
  let kept: [LineItem]
}

struct TideSummary: Codable {
  let startedAt: String
  let status: String
  let costUsd: Double?
  let error: String?
}

/// Whether a secret is set and how to ask for it. The daemon never sends the value.
struct SecretStatus: Codable, Hashable {
  let key: String
  let set: Bool
  let label: String
  let help: String?
  let url: String?
  /// "gh": the app can borrow the GitHub CLI's login.
  let importFrom: String?
}

struct CurrentStatus: Codable, Identifiable {
  let id: String
  let name: String
  let description: String?
  let polledAt: String?
  let lastError: String?
  /// Who it polls as, e.g. a GitHub login.
  let account: String?
  let missing: [String]
  // Optional so a daemon from an older checkout (run in a terminal) still decodes.
  let secrets: [SecretStatus]?
  /// The native capabilities its manifest asks for.
  let native: [String]?
  /// Capabilities this Mac or the app doesn't offer: until they're there it doesn't run.
  let unavailable: [String]?

  var unsetSecrets: [SecretStatus] { (secrets ?? []).filter { !$0.set } }
}

struct TideInfo: Codable {
  /// "claude-cli", or "fake" when Claude Code isn't found.
  let backend: String
  let claudePath: String?
  let model: String
}

struct DaemonStatus: Codable {
  let version: String
  let machine: String
  let isTideMachine: Bool
  let pending: Int
  let spent24h: Double
  let lastTide: TideSummary?
  let currents: [CurrentStatus]
  let tide: TideInfo?
}

/// The answer to secrets.set: the daemon stores the secret, then polls with it.
struct SecretCheck: Codable {
  let ok: Bool
  let account: String?
  let error: String?
}

struct Tell: Codable {
  let name: String
  let note: String?
}

struct ActResult: Codable {
  let status: String
  let tell: [Tell]
}

enum Ago {
  private static let fractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  private static let plain = ISO8601DateFormatter()

  static func date(_ iso: String) -> Date? { fractional.date(from: iso) ?? plain.date(from: iso) }

  /// "5m", "3h", "2d", like the CLI.
  static func short(_ iso: String, now: Date = Date()) -> String {
    guard let d = date(iso) else { return "" }
    let hours = max(0, now.timeIntervalSince(d) / 3600)
    if hours < 1 { return "\(max(1, Int((hours * 60).rounded())))m" }
    if hours < 48 { return "\(Int(hours.rounded()))h" }
    return "\(Int((hours / 24).rounded()))d"
  }
}
