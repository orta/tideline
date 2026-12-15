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
  /// Labels on the issues and PRs behind it, for search. Missing from older daemons.
  let labels: [String]?
  /// A tide thinks this kept item is done (e.g. you pushed the fix), until you say: Done, or Keep
  /// for "not yet". Missing from older daemons.
  var doneSuggestion: DoneSuggestion? = nil
}

struct DoneSuggestion: Codable, Hashable {
  let reason: String
  let at: String
  /// What showed it, e.g. the push on GitHub.
  let url: String?
}

/// A folder whose git repositories the git current reads pushes from.
struct GitFolder: Codable, Hashable, Identifiable {
  let path: String
  let repos: Int
  var id: String { path }
}

struct GitFolders: Codable {
  let folders: [GitFolder]
}

struct LineResponse: Codable {
  let floating: [LineItem]
  let kept: [LineItem]
}

/// One observation behind an item.
struct EvidenceEntry: Codable, Identifiable, Hashable {
  let id: String
  let current: String
  let kind: String
  let summary: String
  let occurredAt: String
  let url: String?
  /// The conversation, chat, thread, email or repository it happened in.
  let place: String?
  /// The last few messages, oldest first; a thread's first message leads. Empty or missing: the
  /// summary is all there is.
  let messages: [EvidenceMessage]?
  /// New messages that `messages` leaves out.
  let more: Int?
  /// When a tide linked it to the item.
  let addedAt: String?
}

struct EvidenceMessage: Codable, Hashable {
  let from: String
  let at: String?
  let text: String
}

/// Something that happened to an item besides evidence arriving: merged, keep, dismiss, done, reopen.
struct ItemEvent: Codable, Hashable {
  let kind: String
  let at: String
  let title: String?
}

/// The tide that surfaced an item.
struct ItemOrigin: Codable, Hashable {
  let at: String
  let observationCount: Int
  let backend: String
  let model: String?
}

/// The answer to item.context: where an item came from. The fields after evidenceCount are
/// missing from older daemons.
struct ItemContext: Codable, Hashable {
  let id: String
  let notes: String?
  /// Oldest first: where it started, then the newest.
  let evidence: [EvidenceEntry]
  let evidenceCount: Int
  let createdAt: String?
  let origin: ItemOrigin?
  let events: [ItemEvent]?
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
