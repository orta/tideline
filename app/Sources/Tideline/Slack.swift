import AppKit
import Foundation

/// Slack Desktop on this Mac: where its cache is, and which workspaces the user lets Tideline read.
///
/// Slack's web client persists its state (channels, people, recent messages) to IndexedDB, and
/// Chromium stores each workspace's state as a blob file. Those files are what Tideline reads.
/// They are rewritten every few minutes while Slack runs, and they hold only what Slack has loaded,
/// so a channel nobody opens may have no messages in them.
enum SlackDesktop {
  static let capability = "slack.messages"
  static let bundleId = "com.tinyspeck.slackmacgap"

  /// Asks Launch Services, not Slack's folders: reading those is what makes macOS ask the user,
  /// which should only happen once they choose workspaces.
  static var isInstalled: Bool {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) != nil
  }

  /// The App Store build keeps its data in its sandbox container; the download from slack.com in
  /// Application Support.
  static var blobFolders: [URL] {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return [
      "Library/Containers/\(bundleId)/Data/Library/Application Support/Slack",
      "Library/Application Support/Slack",
    ].map {
      home.appendingPathComponent($0, isDirectory: true)
        .appendingPathComponent("IndexedDB/https_app.slack.com_0.indexeddb.blob", isDirectory: true)
    }
  }

  private static let workspacesKey = "slackWorkspaces"

  /// The workspaces (team ids) the user turned on in Settings. The bridge reads these only,
  /// whatever a current asks for.
  static var chosenWorkspaces: [String] {
    get { UserDefaults.standard.stringArray(forKey: workspacesKey) ?? [] }
    set { UserDefaults.standard.set(newValue, forKey: workspacesKey) }
  }

  /// Which conversations to read in those workspaces: the Slack current's ext/channels.json, which
  /// Settings and Claude both edit.
  static var channelsFile: URL {
    Paths.home.appendingPathComponent("currents/slack/ext/channels.json")
  }

  private static let teamsKey = "slackTeamsByHost"

  /// Each workspace's host ("acme.slack.com") to its team id, noted whenever its cache is read, so a
  /// link opens in Slack without reading the cache again.
  static var teamsByHost: [String: String] {
    get { UserDefaults.standard.dictionary(forKey: teamsKey) as? [String: String] ?? [:] }
    set { UserDefaults.standard.set(newValue, forKey: teamsKey) }
  }

  static func remember(_ workspaces: some Sequence<SlackWorkspace>) {
    let known = teamsByHost
    var map = known
    for ws in workspaces { for host in ws.hosts { map[host] = ws.id } }
    if map != known { teamsByHost = map }
  }

  /// Slack Desktop's own link for a message permalink, so it opens in the app rather than in a
  /// browser tab that then offers to open the app:
  /// https://acme.slack.com/archives/C123/p1700000000000100?thread_ts=1699999999.000200 becomes
  /// slack://channel?team=T1&id=C123&message=1700000000.000100&thread_ts=1699999999.000200.
  /// Slack documents `team` and `id`; given a `message` it doesn't know, it still opens the
  /// conversation. Nil when Slack isn't installed, the link isn't to a conversation, or its
  /// workspace is one Tideline hasn't read.
  static func appLink(for url: URL, teams: [String: String]? = nil) -> URL? {
    guard url.scheme == "https", let host = url.host?.lowercased(),
      host == "app.slack.com" || host.hasSuffix(".slack.com")
    else { return nil }
    let parts = url.pathComponents.filter { $0 != "/" }
    guard let at = parts.firstIndex(of: "archives"), at + 1 < parts.count else { return nil }
    // app.slack.com/client/T1/… names its team; a workspace's own host doesn't.
    let team = parts.count > 1 && parts[0] == "client" ? parts[1] : (teams ?? teamsByHost)[host]
    let channel = parts[at + 1]
    guard let team, matches(team, "^[TE][A-Z0-9]+$"), matches(channel, "^[CDG][A-Z0-9]+$")
    else { return nil }

    var query = [URLQueryItem(name: "team", value: team), URLQueryItem(name: "id", value: channel)]
    if at + 2 < parts.count, matches(parts[at + 2], "^p[0-9]{7,}$") {
      let digits = parts[at + 2].dropFirst()
      query.append(URLQueryItem(name: "message", value: "\(digits.dropLast(6)).\(digits.suffix(6))"))
      let thread = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "thread_ts" }?.value
      if let thread, matches(thread, "^[0-9]+\\.[0-9]+$") {
        query.append(URLQueryItem(name: "thread_ts", value: thread))
      }
    }
    var link = URLComponents()
    link.scheme = "slack"
    link.host = "channel"
    link.queryItems = query
    return link.url
  }

  private static func matches(_ s: String, _ pattern: String) -> Bool {
    s.range(of: pattern, options: .regularExpression) != nil
  }
}

/// One conversation, as Settings lists it and as channels.json entries are matched against.
struct SlackConversation: Identifiable, Hashable, Sendable {
  enum Kind: String, Sendable {
    case channel
    case privateChannel = "private"
    case im, mpim
  }

  let id: String
  let kind: Kind
  /// "#eng", the person for a DM, or the people for a group DM.
  let name: String
  /// Names an entry may use, lowercased without "#" or "@": the channel's name, or the person's
  /// handle, display name and real name.
  let aliases: Set<String>
  /// For a DM: the other person's member id.
  let user: String?
  let isMember: Bool
  let isArchived: Bool
  /// Newest message Slack knows of here, as a Unix time.
  let lastActivity: Double?
  /// Newest cached message the user sent here.
  let lastYours: Double?
  let cachedMessages: Int

  var isDirect: Bool { kind == .im || kind == .mpim }

  /// "#eng" names a channel, "@sam" a DM, a bare name either.
  func matches(name: String) -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("#"), isDirect { return false }
    if trimmed.hasPrefix("@"), !isDirect { return false }
    return aliases.contains(Self.normalize(trimmed))
  }

  static func normalize(_ name: String) -> String {
    var s = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if s.hasPrefix("#") || s.hasPrefix("@") { s.removeFirst() }
    return s
  }
}

/// A huddle (a Slack call). Slack posts a message when one starts, and the huddle's chat goes in
/// that message's thread; its `room` says who joined.
struct SlackHuddle: Sendable {
  /// Everyone who joined at some point, as member ids.
  let participants: [String]
  let startedBy: String?
  /// Unix time; nil while it's still going.
  let end: Double?
  let ended: Bool
}

struct SlackMessage: Sendable {
  let channel: String
  let ts: String
  let threadTs: String?
  let user: String?
  let botName: String?
  let subtype: String?
  let text: String
  let files: Int
  let replyCount: Int?
  let replyUsers: [String]
  let hidden: Bool
  /// On a huddle's root message.
  let huddle: SlackHuddle?

  var time: Double { Double(ts) ?? 0 }
  var isReply: Bool { threadTs != nil && threadTs != ts }
}

/// One workspace's cached state, cut down to what Tideline reads.
struct SlackWorkspace: Identifiable, Sendable {
  let id: String
  let name: String
  let domain: String?
  let url: String?
  let selfId: String?
  /// Member id to name.
  let people: [String: String]
  /// Most recently active first.
  let conversations: [SlackConversation]
  /// Oldest first.
  let messages: [SlackMessage]
  /// The blob file it was read from.
  let file: String

  var selfName: String? { selfId.flatMap { people[$0] } }

  /// Hosts its links use: "acme.slack.com", and an Enterprise Grid org's own when it has one.
  var hosts: Set<String> {
    var out = Set<String>()
    if let url, let host = URL(string: url)?.host?.lowercased() { out.insert(host) }
    if let domain, !domain.isEmpty { out.insert("\(domain.lowercased()).slack.com") }
    return out
  }

  /// The conversation a channels.json entry names: by id, else by name.
  func find(id: String?, name: String?) -> SlackConversation? {
    if let id, let c = conversations.first(where: { $0.id == id }) { return c }
    guard let name else { return nil }
    // Channels before DMs, and ones the user is in before others with the same name.
    return conversations.filter { $0.matches(name: name) }
      .sorted { ($0.isDirect ? 1 : 0, $0.isMember ? 0 : 1) < ($1.isDirect ? 1 : 0, $1.isMember ? 0 : 1) }
      .first
  }
}

/// Reads Slack Desktop's cached state, read-only. What crosses the bridge is a projection: names
/// and messages, never the emails, phone numbers or tokens that are also in there.
final class SlackReader: @unchecked Sendable {
  static let shared = SlackReader()

  private let lock = NSLock()
  /// The team in each blob file. A file never changes once written, so this holds until it's gone.
  private var teamOf: [String: String] = [:]
  /// The newest decoded state per team.
  private var decoded: [String: SlackWorkspace] = [:]

  private static let keys: Set<String> = [
    "bootData", "selfTeamIds", "teams", "members", "channels", "messages", "channelLatests",
  ]

  // MARK: - What Settings and the bridge ask for

  /// Every workspace Slack has cached, for choosing in Settings.
  func allWorkspaces() throws -> [SlackWorkspace] {
    try locked { try load(only: nil) }
  }

  /// Messages at or after `sinceTs` from the conversations `want` names, in workspaces the user
  /// turned on. `want` is keyed by team id or workspace name, as ext/channels.json is:
  /// { channels: [{ id?, name?, star? }], directMessages? }. With no workspaces turned on it
  /// answers without reading anything, so polling never makes macOS ask.
  func messages(_ args: [String: Any]) throws -> [String: Any] {
    let chosen = SlackDesktop.chosenWorkspaces
    guard !chosen.isEmpty else { return ["workspaces": [Any](), "chosen": [String]()] }
    let want = args["want"] as? [String: Any] ?? [:]
    let since = Double(args["sinceTs"] as? String ?? "") ?? 0
    let limit = min(max(Self.int(args["limit"]) ?? 2000, 1), 5000)
    let workspaces = try locked { try load(only: Set(chosen)) }

    var out: [[String: Any]] = []
    var skipped: [String] = []
    for (key, raw) in want.sorted(by: { $0.key < $1.key }) {
      let lower = key.lowercased()
      guard
        let ws = workspaces.first(where: {
          $0.id == key || $0.name.lowercased() == lower || $0.domain?.lowercased() == lower
        })
      else {
        skipped.append(key)
        continue
      }
      out.append(project(ws, raw as? [String: Any] ?? [:], since: since, limit: limit))
    }
    return ["workspaces": out, "chosen": chosen, "skipped": skipped]
  }

  /// For `Tideline --slack-check`: what Tideline finds in Slack's cache, as counts and key names,
  /// never names or message text.
  func describe() throws -> [String: Any] {
    try locked {
      let files = blobFiles()
      var out: [String: Any] = [
        "folders": SlackDesktop.blobFolders.map {
          "\($0.path): \(FileManager.default.fileExists(atPath: $0.path) ? "found" : "missing")"
        },
        "blobFiles": files.count,
      ]
      var reports: [[String: Any]] = []
      let started = Date()
      let workspaces = try load(only: nil)
      out["decodeAllSeconds"] = (Date().timeIntervalSince(started) * 100).rounded() / 100
      let week = Date().timeIntervalSince1970 - 7 * 86_400
      for ws in workspaces {
        var kinds: [String: Int] = [:]
        for c in ws.conversations { kinds[c.kind.rawValue, default: 0] += 1 }
        reports.append([
          "conversations": kinds,
          "conversationsWithMessages": ws.conversations.filter { $0.cachedMessages > 0 }.count,
          "messages": ws.messages.count,
          "threadReplies": ws.messages.filter(\.isReply).count,
          "huddles": ws.messages.filter { $0.huddle != nil }.count,
          "huddlesWithParticipants": ws.messages.filter { !($0.huddle?.participants.isEmpty ?? true) }.count,
          "oldestMessageDays": ws.messages.first.map { Int((Date().timeIntervalSince1970 - $0.time) / 86_400) } ?? -1,
          "talkedInLast7Days": ws.conversations.filter { ($0.lastYours ?? 0) >= week }.count,
          "selfFound": ws.selfId != nil && ws.selfName != nil,
          "people": ws.people.count,
        ])
      }
      out["workspaces"] = reports
      // Key names of the largest workspace's messages, for when a Slack update moves things.
      if let big = workspaces.max(by: { $0.messages.count < $1.messages.count }),
        let bytes = try? Self.read(URL(fileURLWithPath: big.file)),
        let top = try? ChromiumValue.topLevel(bytes, keys: ["messages", "channels"])
      {
        var messageKeys: [String: Int] = [:]
        var subtypes: [String: Int] = [:]
        var roomKeys = Set<String>()
        for case let byTs as [String: Any] in (top["messages"] as? [String: Any] ?? [:]).values {
          for case let m as [String: Any] in byTs.values {
            for k in m.keys { messageKeys[k, default: 0] += 1 }
            if let t = Self.string(m["subtype"]) { subtypes[t, default: 0] += 1 }
            if let room = m["room"] as? [String: Any] { roomKeys.formUnion(room.keys) }
          }
        }
        out["message.keys"] = messageKeys.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        out["message.subtypes"] = subtypes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        out["room.keys"] = roomKeys.sorted()
        var channelKeys = Set<String>()
        for case let c as [String: Any] in (top["channels"] as? [String: Any] ?? [:]).values {
          channelKeys.formUnion(c.keys)
        }
        out["channel.keys"] = channelKeys.sorted()
      }
      return out
    }
  }

  // MARK: - The projection

  private func project(_ ws: SlackWorkspace, _ spec: [String: Any], since: Double, limit: Int)
    -> [String: Any]
  {
    var priority: [String: Bool] = [:]
    var unresolved: [String] = []
    for entry in spec["channels"] as? [[String: Any]] ?? [] {
      let id = Self.string(entry["id"])
      let name = Self.string(entry["name"])
      guard let c = ws.find(id: id, name: name) else {
        unresolved.append(name ?? id ?? "?")
        continue
      }
      priority[c.id] = (priority[c.id] ?? false) || Self.bool(entry["star"])
    }
    if Self.bool(spec["directMessages"]) {
      for c in ws.conversations where c.isDirect && !c.isArchived {
        priority[c.id] = priority[c.id] ?? false
      }
    }

    let messages = Array(
      ws.messages.filter { priority[$0.channel] != nil && !$0.hidden && $0.time >= since }
        .suffix(limit))
    var have = Set(messages.map { "\($0.channel)/\($0.ts)" })
    var roots: [SlackMessage] = []
    let byKey = Dictionary(
      ws.messages.map { ("\($0.channel)/\($0.ts)", $0) }, uniquingKeysWith: { a, _ in a })
    for m in messages where m.isReply {
      let key = "\(m.channel)/\(m.threadTs!)"
      if !have.contains(key), let root = byKey[key] {
        roots.append(root)
        have.insert(key)
      }
    }

    // Names for whoever wrote, was mentioned, or is the other side of a DM.
    var ids = Set<String>()
    for m in messages + roots {
      if let u = m.user { ids.insert(u) }
      ids.formUnion(m.replyUsers)
      ids.formUnion(Self.mentions(m.text))
      if let h = m.huddle {
        ids.formUnion(h.participants)
        if let u = h.startedBy { ids.insert(u) }
      }
    }
    let conversations = ws.conversations.filter { priority[$0.id] != nil }
    for c in conversations { if let u = c.user { ids.insert(u) } }

    var out: [String: Any] = [
      "id": ws.id,
      "name": ws.name,
      "conversations": conversations.map { c -> [String: Any] in
        var o: [String: Any] = ["id": c.id, "kind": c.kind.rawValue, "name": c.name]
        if let u = c.user { o["user"] = u }
        if priority[c.id] == true { o["priority"] = true }
        return o
      },
      "messages": messages.map(Self.project),
      "roots": roots.map(Self.project),
      "people": ids.sorted().compactMap { id in ws.people[id].map { ["id": id, "name": $0] } },
    ]
    if let url = ws.url, url.hasPrefix("https://") { out["url"] = url }
    if let me = ws.selfId {
      out["self"] = ["id": me, "name": ws.selfName.map { $0 as Any } ?? NSNull()]
    }
    if !unresolved.isEmpty { out["unresolved"] = unresolved }
    return out
  }

  private static func project(_ m: SlackMessage) -> [String: Any] {
    var o: [String: Any] = ["channel": m.channel, "ts": m.ts, "text": m.text, "files": m.files]
    if let v = m.threadTs { o["threadTs"] = v }
    if let v = m.user { o["user"] = v }
    if let v = m.botName { o["botName"] = v }
    if let v = m.subtype { o["subtype"] = v }
    if let v = m.replyCount { o["replyCount"] = v }
    if !m.replyUsers.isEmpty { o["replyUsers"] = m.replyUsers }
    if let h = m.huddle {
      // Who and when only: not the room's media server, links or invite state.
      var huddle: [String: Any] = ["participants": h.participants, "ended": h.ended]
      if let v = h.startedBy { huddle["startedBy"] = v }
      if let v = h.end { huddle["end"] = v }
      o["huddle"] = huddle
    }
    return o
  }

  private static let mentionPattern = try! NSRegularExpression(pattern: "<@([UW][A-Z0-9]+)")

  static func mentions(_ text: String) -> [String] {
    let range = NSRange(text.startIndex..., in: text)
    return mentionPattern.matches(in: text, range: range).compactMap {
      Range($0.range(at: 1), in: text).map { String(text[$0]) }
    }
  }

  // MARK: - Reading the cache

  private struct BlobFile {
    let url: URL
    let modified: Date
    let number: Int
  }

  private func locked<T>(_ body: () throws -> T) throws -> T {
    lock.lock()
    defer { lock.unlock() }
    guard SlackDesktop.isInstalled else { throw RPCError("Slack isn't installed") }
    return try body()
  }

  /// The newest state of each workspace in `only` (or of every workspace). A file Slack rotates
  /// away mid-read is skipped; that team keeps its last state until the next read.
  private func load(only teams: Set<String>?) throws -> [SlackWorkspace] {
    let files = blobFiles()
    if files.isEmpty {
      if SlackDesktop.blobFolders.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
        throw RPCError(
          "Tideline couldn't read Slack's cache. Allow it when macOS asks about data from other "
            + "apps, or give Tideline Full Disk Access in System Settings → Privacy & Security.")
      }
      throw RPCError("Slack hasn't cached any workspaces on this Mac. Open Slack and sign in first.")
    }

    var newest: [String: BlobFile] = [:]
    for f in files {
      let team: String
      if let known = teamOf[f.url.path] {
        team = known
      } else {
        guard let bytes = try? Self.read(f.url),
          let top = try? ChromiumValue.topLevel(bytes, keys: ["selfTeamIds"]),
          let id = (top["selfTeamIds"] as? [String: Any])?["teamId"] as? String
        else { continue }
        teamOf[f.url.path] = id
        team = id
      }
      if let teams, !teams.contains(team) { continue }
      if let current = newest[team],
        (current.modified, current.number) >= (f.modified, f.number)
      {
        continue
      }
      newest[team] = f
    }

    let present = Set(files.map(\.url.path))
    teamOf = teamOf.filter { present.contains($0.key) }
    for (team, f) in newest where decoded[team]?.file != f.url.path {
      do {
        let top = try ChromiumValue.topLevel(try Self.read(f.url), keys: Self.keys)
        decoded[team] = try Self.workspace(from: top, file: f.url.path)
      } catch {
        if decoded[team] == nil { NSLog("Tideline: couldn't read Slack's cache for a workspace: \(error)") }
      }
    }
    SlackDesktop.remember(decoded.values)
    // Only what was asked for stays in memory.
    if let teams { decoded = decoded.filter { teams.contains($0.key) } }
    return decoded.values
      .filter { teams?.contains($0.id) ?? true }
      .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  private func blobFiles() -> [BlobFile] {
    var out: [BlobFile] = []
    let fm = FileManager.default
    for folder in SlackDesktop.blobFolders {
      guard
        let walk = fm.enumerator(
          at: folder, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey])
      else { continue }
      for case let url as URL in walk {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
          values.isRegularFile == true, let number = Int(url.lastPathComponent, radix: 16)
        else { continue }
        out.append(BlobFile(url: url, modified: values.contentModificationDate ?? .distantPast, number: number))
      }
    }
    return out
  }

  private static func read(_ url: URL) throws -> [UInt8] {
    [UInt8](try Data(contentsOf: url))
  }

  // MARK: - From Slack's state to ours

  static func workspace(from top: [String: Any], file: String) throws -> SlackWorkspace {
    guard let ids = top["selfTeamIds"] as? [String: Any], let teamId = string(ids["teamId"]) else {
      throw RPCError("Slack's cache has no team id")
    }
    let teams = top["teams"] as? [String: Any] ?? [:]
    let team =
      (teams[teamId] ?? string(ids["defaultWorkspaceId"]).flatMap { teams[$0] }) as? [String: Any]
      ?? [:]
    let me = string((top["bootData"] as? [String: Any])?["user_id"])

    var people: [String: String] = [:]
    var aliases: [String: Set<String>] = [:]
    var byHandle: [String: String] = [:]
    for (id, raw) in top["members"] as? [String: Any] ?? [:] {
      guard let m = raw as? [String: Any] else { continue }
      let profile = m["profile"] as? [String: Any] ?? [:]
      let real = string(profile["real_name"]) ?? string(m["real_name"])
      let display = string(profile["display_name"])
      let handle = string(m["name"])
      people[id] = real ?? display ?? handle ?? id
      aliases[id] = Set([real, display, handle].compactMap { $0.map(SlackConversation.normalize) })
      if let handle { byHandle[handle] = id }
    }

    var messages: [SlackMessage] = []
    var newest: [String: Double] = [:]
    var yours: [String: Double] = [:]
    var counts: [String: Int] = [:]
    for (channel, raw) in top["messages"] as? [String: Any] ?? [:] {
      guard let byTs = raw as? [String: Any] else { continue }
      for (key, value) in byTs {
        guard let m = value as? [String: Any] else { continue }
        let bot = m["bot_profile"] as? [String: Any]
        let message = SlackMessage(
          channel: channel,
          ts: string(m["ts"]) ?? key,
          threadTs: string(m["thread_ts"]),
          user: string(m["user"]),
          botName: string(m["username"]) ?? string(bot?["name"]),
          subtype: string(m["subtype"]),
          text: m["text"] as? String ?? "",
          files: (m["files"] as? [Any])?.count ?? 0,
          replyCount: int(m["reply_count"]),
          replyUsers: (m["reply_users"] as? [Any] ?? []).compactMap { $0 as? String },
          hidden: bool(m["hidden"]),
          huddle: huddle(m))
        guard message.time > 0 else { continue }
        messages.append(message)
        newest[channel] = max(newest[channel] ?? 0, message.time)
        counts[channel, default: 0] += 1
        if let me, message.user == me { yours[channel] = max(yours[channel] ?? 0, message.time) }
      }
    }
    messages.sort { ($0.time, $0.ts) < ($1.time, $1.ts) }

    let latests = top["channelLatests"] as? [String: Any] ?? [:]
    var conversations: [SlackConversation] = []
    for (id, raw) in top["channels"] as? [String: Any] ?? [:] {
      guard let c = raw as? [String: Any] else { continue }
      let kind: SlackConversation.Kind =
        bool(c["is_im"])
        ? .im
        : bool(c["is_mpim"]) ? .mpim : (bool(c["is_private"]) || bool(c["is_group"])) ? .privateChannel : .channel
      let user = kind == .im ? string(c["user"]) : nil
      let rawName = string(c["name"])
      let name: String
      var names = Set<String>()
      switch kind {
      case .channel, .privateChannel:
        name = "#\(rawName ?? id)"
        names = Set([rawName, string(c["name_normalized"])].compactMap { $0.map(SlackConversation.normalize) })
      case .im:
        name = user.flatMap { people[$0] } ?? "Direct message"
        names = user.flatMap { aliases[$0] } ?? []
      case .mpim:
        var members = (c["members"] as? [Any] ?? []).compactMap { $0 as? String }
        if members.isEmpty, let rawName {
          members = groupHandles(rawName).compactMap { byHandle[$0] }
        }
        let others = members.filter { $0 != me }.map { people[$0] ?? $0 }
        name = others.isEmpty ? "Group DM" : others.joined(separator: ", ")
        names = [SlackConversation.normalize(name)]
        if let rawName { names.insert(SlackConversation.normalize(rawName)) }
      }
      let latest = string(latests[id]).flatMap(Double.init)
      conversations.append(
        SlackConversation(
          id: id, kind: kind, name: name, aliases: names, user: user,
          isMember: bool(c["is_member"]) || kind == .im || kind == .mpim,
          isArchived: bool(c["is_archived"]),
          lastActivity: [newest[id], latest].compactMap { $0 }.max(),
          lastYours: yours[id], cachedMessages: counts[id] ?? 0))
    }
    conversations.sort {
      ($0.lastYours ?? 0, $0.lastActivity ?? 0, $1.name) > ($1.lastYours ?? 0, $1.lastActivity ?? 0, $0.name)
    }

    return SlackWorkspace(
      id: teamId, name: string(team["name"]) ?? teamId, domain: string(team["domain"]),
      url: string(team["url"]), selfId: me, people: people, conversations: conversations,
      messages: messages, file: file)
  }

  /// The huddle a message starts: a `huddle_thread` message, or any with a `room`. Its room may be
  /// missing from the cache; then nobody is known to have joined.
  static func huddle(_ m: [String: Any]) -> SlackHuddle? {
    let room = m["room"] as? [String: Any]
    guard string(m["subtype"]) == "huddle_thread" || room != nil else { return nil }
    var participants: [String] = []
    for key in ["participant_history", "participants"] {
      for case let id as String in room?[key] as? [Any] ?? [] where !participants.contains(id) {
        participants.append(id)
      }
    }
    let end = int(room?["date_end"]).map(Double.init) ?? 0
    return SlackHuddle(
      participants: participants, startedBy: string(room?["created_by"]),
      end: end > 0 ? end : nil, ended: bool(room?["has_ended"]) || end > 0)
  }

  /// "mpdm-sam--priya--orta-1" → ["sam", "priya", "orta"]
  static func groupHandles(_ name: String) -> [String] {
    guard name.hasPrefix("mpdm-") else { return [] }
    var s = name.dropFirst(5)
    if let dash = s.lastIndex(of: "-"), s[s.index(after: dash)...].allSatisfy(\.isNumber) {
      s = s[..<dash]
    }
    return s.components(separatedBy: "--").filter { !$0.isEmpty }
  }

  // MARK: - Loose value helpers

  static func string(_ value: Any?) -> String? {
    guard let s = value as? String, !s.isEmpty else { return nil }
    return s
  }

  static func int(_ value: Any?) -> Int? {
    switch value {
    case let n as Int: return n
    case let n as Double: return Int(n)
    case let n as NSNumber: return n.intValue
    default: return nil
    }
  }

  static func bool(_ value: Any?) -> Bool {
    switch value {
    case let b as Bool: return b
    case let n as Int: return n != 0
    default: return false
    }
  }
}

/// ext/channels.json, which Settings and Claude both edit. Kept as loose JSON so that anything
/// Claude adds survives Settings saving it.
struct SlackChannelsFile {
  var json: [String: Any]

  static func load() -> SlackChannelsFile {
    guard let data = try? Data(contentsOf: SlackDesktop.channelsFile),
      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return SlackChannelsFile(json: [:]) }
    return SlackChannelsFile(json: json)
  }

  func save() throws {
    let url = SlackDesktop.channelsFile
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try JSONSerialization.data(
      withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try (data + Data("\n".utf8)).write(to: url, options: .atomic)
  }

  private var workspaces: [String: Any] { json["workspaces"] as? [String: Any] ?? [:] }

  /// The file's key for a workspace: its team id, else its name or domain.
  func key(for id: String, name: String?, domain: String?) -> String? {
    if workspaces[id] != nil { return id }
    let wanted = [name, domain].compactMap { $0?.lowercased() }
    return workspaces.keys.first { wanted.contains($0.lowercased()) }
  }

  private func entry(_ ws: SlackWorkspace) -> [String: Any] {
    key(for: ws.id, name: ws.name, domain: ws.domain).flatMap { workspaces[$0] as? [String: Any] } ?? [:]
  }

  /// Entries as objects; a bare string is an id or a name.
  private static func channels(_ entry: [String: Any]) -> [[String: Any]] {
    (entry["channels"] as? [Any] ?? []).compactMap { item in
      if let s = item as? String {
        let isId = s.range(of: "^[CGD][A-Z0-9]{6,}$", options: .regularExpression) != nil
        return isId ? ["id": s] : ["name": s]
      }
      return item as? [String: Any]
    }
  }

  private static func matches(_ e: [String: Any], _ c: SlackConversation) -> Bool {
    if let id = e["id"] as? String, !id.isEmpty { return id == c.id }
    return (e["name"] as? String).map { c.matches(name: $0) } ?? false
  }

  func isChosen(_ c: SlackConversation, in ws: SlackWorkspace) -> Bool {
    let e = entry(ws)
    return Self.channels(e).contains { Self.matches($0, c) }
      || (c.isDirect && (e["directMessages"] as? Bool ?? false))
  }

  func isStarred(_ c: SlackConversation, in ws: SlackWorkspace) -> Bool {
    Self.channels(entry(ws)).contains { Self.matches($0, c) && ($0["star"] as? Bool ?? false) }
  }

  func directMessages(in ws: SlackWorkspace) -> Bool {
    entry(ws)["directMessages"] as? Bool ?? false
  }

  /// What's chosen in a workspace, from the file alone (no need to read Slack's cache).
  func summary(for id: String) -> (name: String?, channels: Int, starred: Int, directMessages: Bool)? {
    guard let key = key(for: id, name: nil, domain: nil), let e = workspaces[key] as? [String: Any]
    else { return nil }
    let channels = Self.channels(e)
    return (
      e["name"] as? String, channels.count, channels.filter { $0["star"] as? Bool ?? false }.count,
      e["directMessages"] as? Bool ?? false
    )
  }

  private mutating func update(_ ws: SlackWorkspace, _ change: (inout [String: Any]) -> Void) {
    var all = workspaces
    let key = key(for: ws.id, name: ws.name, domain: ws.domain) ?? ws.id
    var e = all[key] as? [String: Any] ?? [:]
    e["name"] = ws.name
    change(&e)
    all[key] = e
    json["workspaces"] = all
  }

  /// Gives a workspace that was just turned on its entry, so Claude can see it by name.
  mutating func ensure(_ ws: SlackWorkspace) {
    update(ws) { e in if e["channels"] == nil { e["channels"] = [Any]() } }
  }

  mutating func set(_ c: SlackConversation, chosen: Bool, in ws: SlackWorkspace) {
    update(ws) { e in
      var list = Self.channels(e).filter { !Self.matches($0, c) }
      if chosen { list.append(["id": c.id, "name": c.isDirect ? "@\(c.name)" : c.name]) }
      e["channels"] = list
    }
  }

  /// Starring chooses it too: a conversation can't matter most and go unread.
  mutating func setStar(_ c: SlackConversation, _ on: Bool, in ws: SlackWorkspace) {
    update(ws) { e in
      var list = Self.channels(e)
      if let i = list.firstIndex(where: { Self.matches($0, c) }) {
        if on { list[i]["star"] = true } else { list[i].removeValue(forKey: "star") }
      } else if on {
        list.append(["id": c.id, "name": c.isDirect ? "@\(c.name)" : c.name, "star": true])
      }
      e["channels"] = list
    }
  }

  mutating func setDirectMessages(_ on: Bool, in ws: SlackWorkspace) {
    update(ws) { e in
      if on { e["directMessages"] = true } else { e.removeValue(forKey: "directMessages") }
    }
  }
}
