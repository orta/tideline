import AppKit
import ApplicationServices
import Foundation

/// Discord Desktop on this Mac: where its data is, and which servers the user lets Tideline read.
///
/// Discord keeps no message database. What it keeps is Chromium's HTTP cache, where each page of
/// messages it fetched (`GET /api/v9/channels/<id>/messages`) sits as JSON. That's what Tideline
/// reads. Discord fetches a page when a channel is opened, so the cache holds what was there then:
/// messages that arrive while it's open come over Discord's websocket and never land on disk.
/// Neither do server or channel names, so Tideline learns those as the user moves around Discord
/// (`DiscordPlaces`).
enum DiscordDesktop {
  static let capability = "discord.messages"
  /// Discord, PTB and Canary, with the folder each keeps its data in and its web origin.
  private static let builds = [
    (bundleId: "com.hnc.Discord", folder: "discord", origin: "https://discord.com"),
    (bundleId: "com.hnc.DiscordPTB", folder: "discordptb", origin: "https://ptb.discord.com"),
    (bundleId: "com.hnc.DiscordCanary", folder: "discordcanary", origin: "https://canary.discord.com"),
  ]
  /// The server key for direct messages, as Discord's own links have it.
  static let directMessages = "@me"

  /// Asks Launch Services, not Discord's folders.
  static var isInstalled: Bool {
    builds.contains { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleId) != nil }
  }

  static var runningApp: NSRunningApplication? {
    builds.lazy.compactMap {
      NSRunningApplication.runningApplications(withBundleIdentifier: $0.bundleId).first
    }.first
  }

  static var origins: [String] { builds.map(\.origin) }

  /// The data folder of the first build that has a cache.
  static var dataFolder: URL? {
    let support = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support", isDirectory: true)
    return builds.map { support.appendingPathComponent($0.folder, isDirectory: true) }
      .first {
        FileManager.default.fileExists(atPath: $0.appendingPathComponent("Cache/Cache_Data").path)
      }
  }

  private static let serversKey = "discordServers"

  /// The servers the user turned on in Settings, by id, with "@me" for direct messages. The bridge
  /// reads these only, whatever a current asks for.
  static var chosenServers: [String] {
    get { UserDefaults.standard.stringArray(forKey: serversKey) ?? [] }
    set { UserDefaults.standard.set(newValue, forKey: serversKey) }
  }

  /// Which channels to read in those servers: the Discord current's ext/channels.json, which
  /// Settings and Claude both edit.
  static var channelsFile: URL {
    Paths.home.appendingPathComponent("currents/discord/ext/channels.json")
  }

  /// The server and channel names Tideline has learned, since Discord doesn't keep them.
  static var placesFile: URL { Paths.home.appendingPathComponent("discord-places.json") }

  /// Discord's own link for a message link, so it opens in the app rather than a browser tab:
  /// https://discord.com/channels/1/2/3 becomes discord://-/channels/1/2/3. Nil when it isn't a
  /// link to a channel or message.
  static func appLink(for url: URL) -> URL? {
    guard url.scheme == "https", let host = url.host?.lowercased(),
      ["discord.com", "ptb.discord.com", "canary.discord.com", "discordapp.com"].contains(host)
    else { return nil }
    let parts = url.pathComponents.filter { $0 != "/" }
    guard (3...4).contains(parts.count), parts[0] == "channels",
      parts[1] == directMessages || isSnowflake(parts[1]), parts.dropFirst(2).allSatisfy({ isSnowflake($0) })
    else { return nil }
    return URL(string: "discord://-/" + parts.joined(separator: "/"))
  }

  static func isSnowflake(_ s: some StringProtocol) -> Bool {
    (15...21).contains(s.count) && s.allSatisfy { $0.isASCII && $0.isNumber }
  }

  /// When a snowflake id was made, as a Unix time.
  static func time(ofSnowflake id: String) -> Double {
    guard let n = UInt64(id) else { return 0 }
    return Double((n >> 22) + 1_420_070_400_000) / 1000
  }
}

/// A channel, thread or DM Discord has cached messages for.
struct DiscordChannel: Identifiable, Hashable, Sendable {
  enum Kind: String, Sendable {
    /// A forum (or media channel) holds no messages of its own: each post in it is a thread.
    case text, thread, direct, group, forum
  }

  let id: String
  /// Its server's id, or "@me" for a DM.
  let server: String
  let kind: Kind
  /// Without "#": "big-crossword", a thread's title, or the person in a DM. Nil until learned.
  let name: String?
  /// For a thread, the channel it's in.
  let parent: String?
  let parentName: String?
  /// For a thread, who started it.
  let owner: String?
  /// For a DM, the other people who wrote, most recent first.
  let people: [String]
  /// Newest cached message, as a Unix time.
  let lastActivity: Double?
  /// Newest cached message the user sent here.
  let lastYours: Double?
  let cachedMessages: Int
  /// When Discord last fetched messages here, which is when the user had it open.
  let fetchedAt: Double?
  /// The newest cached message, "ned: Huge blow to…", to tell channels apart before they're named.
  let preview: String?
  /// For a forum, how many of its posts Tideline knows; for a thread, whether its parent is a forum.
  var posts = 0
  var inForum = false

  var isDirect: Bool { kind == .direct || kind == .group }

  /// "#big-crossword", "“Release plan”", "ned", or "Unnamed channel".
  var label: String {
    switch kind {
    case .text, .forum: return name.map { "#\($0)" } ?? "Unnamed channel"
    case .thread: return name.map { "“\($0)”" } ?? "Unnamed thread"
    case .direct, .group:
      if let name { return name }
      return people.isEmpty ? "Direct message" : people.prefix(3).joined(separator: ", ")
    }
  }

  /// "#big-crossword" names a channel, "@ned" a DM, a bare name either.
  func matches(name query: String) -> Bool {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.hasPrefix("#"), isDirect { return false }
    if q.hasPrefix("@"), !isDirect { return false }
    let wanted = DiscordChannel.normalize(q)
    let names = ([name] + (isDirect ? people.map(Optional.some) : [])).compactMap { $0 }
    return names.contains { DiscordChannel.normalize($0) == wanted }
  }

  static func normalize(_ name: String) -> String {
    var s = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if s.hasPrefix("#") || s.hasPrefix("@") { s.removeFirst() }
    return s
  }
}

struct DiscordServer: Identifiable, Sendable {
  /// A guild id, or "@me" for direct messages.
  let id: String
  let name: String?
  /// Most recently active first, the user's own first of all.
  let channels: [DiscordChannel]

  var isDirectMessages: Bool { id == DiscordDesktop.directMessages }
  var label: String { isDirectMessages ? "Direct Messages" : name ?? "Unnamed server" }
  var lastActivity: Double? { channels.compactMap(\.lastActivity).max() }
  var lastYours: Double? { channels.compactMap(\.lastYours).max() }

  /// The channel a channels.json entry names: by id, else by name.
  func find(id: String?, name: String?) -> DiscordChannel? {
    if let id, let c = channels.first(where: { $0.id == id }) { return c }
    guard let name else { return nil }
    return channels.filter { $0.matches(name: name) }
      .sorted { ($0.kind == .thread ? 1 : 0) < ($1.kind == .thread ? 1 : 0) }
      .first
  }
}

/// One message, cut down to what Tideline reads.
struct DiscordMessage: Sendable {
  struct Reply: Sendable {
    let id: String?
    let author: String?
    let authorName: String?
    let text: String
  }

  let id: String
  let channel: String
  /// Unix time, from the id.
  let time: Double
  let author: String
  let authorName: String
  let bot: Bool
  /// Discord's message type: 0 is a plain message, 19 a reply, 21 a thread's starter.
  let type: Int
  /// Discord's markdown, with <@id> mentions.
  let text: String
  let attachments: Int
  let mentions: [(id: String, name: String)]
  let mentionsEveryone: Bool
  let replyTo: Reply?
  /// The thread this message started.
  let thread: String?
  let edited: Bool
  let forwarded: Bool
  let sticker: String?
  let poll: String?

  /// Plain messages, replies and command output; not joins, pins, boosts and the like.
  var isUsable: Bool {
    [0, 19, 20, 23].contains(type)
      && (!text.isEmpty || attachments > 0 || sticker != nil || poll != nil)
  }
}

/// What Tideline has learned about Discord's servers and channels: names, which server a channel
/// is in, and which channels are threads. Discord itself keeps none of it on disk.
struct DiscordPlaces: Codable {
  struct Channel: Codable, Equatable {
    /// A guild id, or "@me".
    var server: String?
    var name: String?
    var parent: String?
    var thread: Bool?
    var owner: String?
    var group: Bool?
    /// A forum or media channel, whose posts are threads.
    var forum: Bool?
    /// The name came from the window title, where Discord shortens long ones; any other source
    /// replaces it.
    var fromTitle: Bool?
  }

  var servers: [String: String] = [:]
  var channels: [String: Channel] = [:]

  static func load() -> DiscordPlaces {
    guard let data = try? Data(contentsOf: DiscordDesktop.placesFile),
      let places = try? JSONDecoder().decode(DiscordPlaces.self, from: data)
    else { return DiscordPlaces() }
    return places
  }

  func save() throws {
    let url = DiscordDesktop.placesFile
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(self).write(to: url, options: .atomic)
  }

  /// Records what's known; returns whether anything changed.
  @discardableResult
  mutating func note(
    _ id: String, server: String? = nil, name: String? = nil, fromTitle: Bool = false,
    parent: String? = nil, thread: Bool? = nil, owner: String? = nil, group: Bool? = nil,
    forum: Bool? = nil
  ) -> Bool {
    guard DiscordDesktop.isSnowflake(id) else { return false }
    var c = channels[id] ?? Channel()
    let before = c
    if let server, server == DiscordDesktop.directMessages || DiscordDesktop.isSnowflake(server) {
      c.server = server
    }
    if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
      !fromTitle || c.name == nil || c.fromTitle == true
    {
      c.name = name
      c.fromTitle = fromTitle ? true : nil
    }
    if let parent, DiscordDesktop.isSnowflake(parent) { c.parent = parent }
    if let thread {
      // A title names a thread in quotes, and that call marks it a thread too. So a title's name on
      // a channel only now found to be a thread came unquoted: it's what Discord shows for a forum
      // post, the forum's own name.
      if thread, c.thread != true, c.fromTitle == true, name == nil {
        c.name = nil
        c.fromTitle = nil
      }
      c.thread = thread ? true : nil
    }
    if let owner, DiscordDesktop.isSnowflake(owner) { c.owner = owner }
    if let group { c.group = group ? true : nil }
    if let forum { c.forum = forum ? true : nil }
    channels[id] = c
    return c != before
  }

  @discardableResult
  mutating func noteServer(_ id: String, name: String?) -> Bool {
    guard DiscordDesktop.isSnowflake(id),
      let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
      servers[id] != name
    else { return false }
    servers[id] = name
    return true
  }

  /// A channel's server; a thread's is its parent's when it isn't known itself.
  func server(of id: String) -> String? {
    guard let c = channels[id] else { return nil }
    return c.server ?? c.parent.flatMap { channels[$0]?.server }
  }
}

/// Reads Discord Desktop's cache, read-only. What crosses the bridge is a projection: names and
/// message text, never the tokens, emails, billing or webhook secrets the same cache holds.
final class DiscordReader: @unchecked Sendable {
  static let shared = DiscordReader()

  private let lock = NSLock()

  /// One cached page of messages.
  private struct Page {
    let channel: String
    let fetched: Date
    /// Only the last few weeks: nothing older is ever asked for.
    let messages: [DiscordMessage]
    let count: Int
    let newest: Double
  }

  /// Per cache file: when it was read, and the pages in it. A page of messages is one; a forum's
  /// list of posts is one per post, holding its opening message.
  private var files: [String: (modified: Double, pages: [Page])] = [:]
  private var places = DiscordPlaces.load()
  private var placesChanged = false
  /// How far each of Discord's logs has been read.
  private var logMarks: [String: (file: UInt64, offset: Int)] = [:]
  /// The last place Discord's log says it went, and when.
  private var lastRoute: (time: Date, path: String)?
  /// The last window title paired with that place, waiting for a second look before it's trusted.
  private var pendingTitle: (path: String, title: String)?
  private var selfId: String?
  private var selfCheckedAt: Date?

  private static let keepDays: Double = 21

  // MARK: - What Settings and the bridge ask for

  /// Every server with cached channels, direct messages first, for choosing in Settings.
  func allServers() throws -> [DiscordServer] {
    try locked {
      try refresh()
      return build().servers
    }
  }

  /// Looks at Discord's window and names the channel it shows, for Settings to call while the
  /// user clicks around Discord. Returns whether anything new was learned.
  func learnFromWindow() -> Bool {
    (try? locked { () -> Bool in
      guard let folder = DiscordDesktop.dataFolder else { return false }
      readLogs(folder.appendingPathComponent("logs", isDirectory: true))
      let learned = lookAtWindow()
      savePlaces()
      return learned
    }) ?? false
  }

  /// Messages since `sinceMs` from the channels `want` names, in servers the user turned on.
  /// `want` is keyed by guild id or server name ("@me" for DMs), as ext/channels.json is:
  /// { channels: [{ id?, name?, star? }], all? }. With no servers turned on it answers without
  /// reading anything.
  func messages(_ args: [String: Any]) throws -> [String: Any] {
    let chosen = DiscordDesktop.chosenServers
    guard !chosen.isEmpty else { return ["servers": [Any](), "chosen": [String]()] }
    let want = args["want"] as? [String: Any] ?? [:]
    let since = (Self.double(args["sinceMs"]) ?? 0) / 1000
    let limit = min(max(Self.int(args["limit"]) ?? 2000, 1), 5000)
    let (servers, byChannel, me, myName) = try locked { () -> ([DiscordServer], [String: [DiscordMessage]], String?, String?) in
      try refresh()
      let built = build()
      return (built.servers, built.messages, selfId, built.selfName)
    }
    let allowed = servers.filter { chosen.contains($0.id) }

    var out: [[String: Any]] = []
    var skipped: [String] = []
    for (key, raw) in want.sorted(by: { $0.key < $1.key }) {
      let lower = key.lowercased()
      guard
        let server = allowed.first(where: {
          $0.id == key || $0.name?.lowercased() == lower
            || ($0.isDirectMessages && ["direct messages", "dms"].contains(lower))
        })
      else {
        skipped.append(key)
        continue
      }
      out.append(
        project(server, raw as? [String: Any] ?? [:], byChannel, since: since, limit: limit))
    }
    var result: [String: Any] = ["servers": out, "chosen": chosen, "skipped": skipped]
    if let me { result["self"] = ["id": me, "name": myName.map { $0 as Any } ?? NSNull()] }
    return result
  }

  /// For `Tideline --discord-check`: what Tideline finds in Discord's cache, as counts and key
  /// names, never names or message text.
  func describe() throws -> [String: Any] {
    try locked {
      var out: [String: Any] = ["folder": DiscordDesktop.dataFolder?.path ?? "missing"]
      let started = Date()
      try refresh()
      out["readSeconds"] = (Date().timeIntervalSince(started) * 100).rounded() / 100
      let again = Date()
      try refresh()
      out["rereadSeconds"] = (Date().timeIntervalSince(again) * 100).rounded() / 100
      let built = build()
      let pages = files.values.flatMap(\.pages)
      let week = Date().timeIntervalSince1970 - 7 * 86_400
      let channels = built.servers.flatMap(\.channels)
      out["cacheFiles"] = files.count
      out["messagePages"] = pages.count
      out["channelsWithPages"] = Set(pages.map(\.channel)).count
      out["channelsWithServer"] = channels.count
      out["channelsNamed"] = channels.filter { $0.name != nil }.count
      out["threads"] = channels.filter { $0.kind == .thread }.count
      out["directMessages"] = channels.filter(\.isDirect).count
      out["forums"] = channels.filter { $0.kind == .forum }.count
      out["forumPosts"] = channels.filter(\.inForum).count
      out["servers"] = built.servers.filter { !$0.isDirectMessages }.count
      out["serversNamed"] = built.servers.filter { !$0.isDirectMessages && $0.name != nil }.count
      out["messagesKept"] = built.messages.values.map(\.count).reduce(0, +)
      out["fetchedLast7Days"] = Set(pages.filter { $0.fetched.timeIntervalSince1970 >= week }.map(\.channel)).count
      out["talkedInLast7Days"] = channels.filter { ($0.lastYours ?? 0) >= week }.count
      out["selfFound"] = selfId != nil
      out["placesLearned"] = places.channels.count
      out["lastRouteSecondsAgo"] = lastRoute.map { Int(Date().timeIntervalSince($0.time)) } ?? -1
      out["accessibility"] = AXIsProcessTrusted()
      if let title = Self.windowTitle() {
        out["windowTitleParses"] = Self.parseTitle(title) != nil
      }
      // Key names and encodings, for when a Discord update moves things.
      var keys: [String: Int] = [:]
      var encodings: [String: Int] = [:]
      var types: [String: Int] = [:]
      let newest = files.filter { !$0.value.pages.isEmpty }.sorted { $0.value.modified > $1.value.modified }
      let folder = DiscordDesktop.dataFolder?.appendingPathComponent("Cache/Cache_Data")
      for (name, _) in newest.prefix(40) {
        guard let folder, let entry = ChromiumCache.entry(folder.appendingPathComponent(name)) else {
          continue
        }
        encodings[entry.headers["content-encoding"] ?? "none", default: 0] += 1
        for case let m as [String: Any] in (try? JSONSerialization.jsonObject(with: Data(entry.body))) as? [Any] ?? [] {
          for k in m.keys { keys[k, default: 0] += 1 }
          types["\(Self.int(m["type"]) ?? -1)", default: 0] += 1
        }
      }
      out["message.keys"] = keys.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
      out["message.types"] = types.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
      out["encodings"] = encodings
      return out
    }
  }

  // MARK: - The projection

  private func project(
    _ server: DiscordServer, _ spec: [String: Any], _ byChannel: [String: [DiscordMessage]],
    since: Double, limit: Int
  ) -> [String: Any] {
    var priority: [String: Bool] = [:]
    var unresolved: [String] = []
    for entry in spec["channels"] as? [[String: Any]] ?? [] {
      let id = Self.string(entry["id"])
      let name = Self.string(entry["name"])
      guard let c = server.find(id: id, name: name) else {
        unresolved.append(name ?? id ?? "?")
        continue
      }
      let star = Self.bool(entry["star"])
      priority[c.id] = (priority[c.id] ?? false) || star
      // Choosing a forum chooses every post in it.
      if c.kind == .forum {
        for post in server.channels where post.parent == c.id {
          priority[post.id] = (priority[post.id] ?? false) || star
        }
      }
    }
    if Self.bool(spec["all"]) {
      for c in server.channels { priority[c.id] = priority[c.id] ?? false }
    }

    let channels = server.channels.filter { priority[$0.id] != nil }
    let messages = Array(
      channels.flatMap { byChannel[$0.id] ?? [] }
        .filter { $0.time >= since }
        .sorted { ($0.time, $0.id) < ($1.time, $1.id) }
        .suffix(limit))
    let iso = ISO8601DateFormatter()
    var out: [String: Any] = [
      "id": server.id,
      "channels": channels.map { c -> [String: Any] in
        var o: [String: Any] = ["id": c.id, "kind": c.kind.rawValue]
        if let v = c.name { o["name"] = v }
        if let v = c.parent { o["parent"] = v }
        if let v = c.parentName { o["parentName"] = v }
        if c.inForum { o["forum"] = true }
        if let v = c.owner { o["owner"] = v }
        if !c.people.isEmpty { o["people"] = Array(c.people.prefix(10)) }
        if let v = c.fetchedAt { o["fetchedAt"] = iso.string(from: Date(timeIntervalSince1970: v)) }
        if priority[c.id] == true { o["priority"] = true }
        return o
      },
      "messages": messages.map { Self.project($0, iso) },
    ]
    if let name = server.name { out["name"] = name }
    if !unresolved.isEmpty { out["unresolved"] = unresolved }
    return out
  }

  private static func project(_ m: DiscordMessage, _ iso: ISO8601DateFormatter) -> [String: Any] {
    var o: [String: Any] = [
      "id": m.id, "channel": m.channel, "at": iso.string(from: Date(timeIntervalSince1970: m.time)),
      "author": m.author, "authorName": m.authorName, "text": m.text,
    ]
    if m.bot { o["bot"] = true }
    if m.type != 0 { o["type"] = m.type }
    if m.attachments > 0 { o["attachments"] = m.attachments }
    if !m.mentions.isEmpty { o["mentions"] = m.mentions.map { ["id": $0.id, "name": $0.name] } }
    if m.mentionsEveryone { o["mentionsEveryone"] = true }
    if let r = m.replyTo {
      var reply: [String: Any] = ["text": r.text]
      if let v = r.id { reply["id"] = v }
      if let v = r.author { reply["author"] = v }
      if let v = r.authorName { reply["authorName"] = v }
      o["replyTo"] = reply
    }
    if let v = m.thread { o["thread"] = v }
    if m.edited { o["edited"] = true }
    if m.forwarded { o["forwarded"] = true }
    if let v = m.sticker { o["sticker"] = v }
    if let v = m.poll { o["poll"] = v }
    return o
  }

  // MARK: - Servers and channels from pages and places

  private func build() -> (
    servers: [DiscordServer], messages: [String: [DiscordMessage]], selfName: String?
  ) {
    var pagesByChannel: [String: [Page]] = [:]
    for page in files.values.flatMap(\.pages) { pagesByChannel[page.channel, default: []].append(page) }

    var messages: [String: [DiscordMessage]] = [:]
    var byServer: [String: [DiscordChannel]] = [:]
    var selfName: String?
    var selfNameTime = 0.0
    for (id, pages) in pagesByChannel {
      var seen = Set<String>()
      let list = pages.flatMap(\.messages).filter { seen.insert($0.id).inserted }
        .sorted { ($0.time, $0.id) < ($1.time, $1.id) }
      if let me = selfId, let mine = list.last(where: { $0.author == me }), mine.time > selfNameTime {
        selfName = mine.authorName
        selfNameTime = mine.time
      }
      guard let server = places.server(of: id) else { continue }
      messages[id] = list

      let place = places.channels[id]
      let others = list.reversed().filter { $0.author != selfId && !$0.bot }.map(\.authorName)
      var people: [String] = []
      for name in others where !people.contains(name) { people.append(name) }
      let kind: DiscordChannel.Kind =
        server == DiscordDesktop.directMessages
        ? (place?.group == true || people.count > 1 ? .group : .direct)
        : place?.thread == true ? .thread : .text
      let latest = list.last(where: \.isUsable)
      byServer[server, default: []].append(
        DiscordChannel(
          id: id, server: server, kind: kind, name: place?.name, parent: place?.parent,
          parentName: place?.parent.flatMap { places.channels[$0]?.name }, owner: place?.owner,
          people: kind == .text || kind == .thread ? [] : people,
          lastActivity: [list.last?.time, pages.map(\.newest).max()].compactMap { $0 }.max(),
          lastYours: selfId.flatMap { me in list.last(where: { $0.author == me })?.time },
          cachedMessages: pages.map(\.count).max() ?? 0,
          fetchedAt: pages.map(\.fetched.timeIntervalSince1970).max(),
          preview: latest.map { "\($0.authorName): \(Self.preview($0))" },
          inForum: kind == .thread && place?.parent.flatMap { places.channels[$0]?.forum } == true))
    }

    // A forum has no messages of its own, so it's listed from its posts, to choose them all at
    // once. One Tideline knows of but has no recent posts for is listed too.
    for (id, place) in places.channels where place.forum == true && messages[id] == nil {
      guard let server = places.server(of: id), server != DiscordDesktop.directMessages else {
        continue
      }
      let posts = (byServer[server] ?? []).filter { $0.parent == id }
      byServer[server, default: []].append(
        DiscordChannel(
          id: id, server: server, kind: .forum, name: place.name, parent: nil, parentName: nil,
          owner: nil, people: [], lastActivity: posts.compactMap(\.lastActivity).max(),
          lastYours: posts.compactMap(\.lastYours).max(), cachedMessages: 0,
          fetchedAt: posts.compactMap(\.fetchedAt).max(), preview: nil, posts: posts.count))
    }

    let servers = byServer.map { id, channels in
      DiscordServer(
        id: id, name: places.servers[id],
        channels: channels.sorted {
          ($0.lastYours ?? 0, $0.lastActivity ?? 0, $1.id) > ($1.lastYours ?? 0, $1.lastActivity ?? 0, $0.id)
        })
    }
    .sorted {
      if $0.isDirectMessages != $1.isDirectMessages { return $0.isDirectMessages }
      return ($0.lastYours ?? 0, $0.lastActivity ?? 0) > ($1.lastYours ?? 0, $1.lastActivity ?? 0)
    }
    return (servers, messages, selfName)
  }

  private static func preview(_ m: DiscordMessage) -> String {
    let flat = m.text.replacingOccurrences(of: "\n", with: " ")
    let text = flat.isEmpty ? (m.attachments > 0 ? "[attachment]" : "…") : flat
    return text.count > 70 ? String(text.prefix(69)) + "…" : text
  }

  // MARK: - Reading Discord's files

  private func locked<T>(_ body: () throws -> T) throws -> T {
    lock.lock()
    defer { lock.unlock() }
    guard DiscordDesktop.isInstalled else { throw RPCError("Discord isn't installed") }
    return try body()
  }

  /// Reads what changed since the last time: new cache files, new log lines, and the window.
  private func refresh() throws {
    guard let folder = DiscordDesktop.dataFolder else {
      throw RPCError("Discord hasn't cached anything on this Mac. Open Discord and sign in first.")
    }
    let cache = folder.appendingPathComponent("Cache/Cache_Data", isDirectory: true)
    // Plain POSIX calls: Foundation's per-file URLs cost several times more over 100,000 files.
    guard let dir = opendir(cache.path) else {
      throw RPCError(
        "Tideline couldn't read Discord's cache. Give it Full Disk Access in System Settings → "
          + "Privacy & Security if macOS blocked it.")
    }
    defer { closedir(dir) }
    let fd = dirfd(dir)
    var present = Set<String>()
    present.reserveCapacity(files.count)
    let cutoff = Date().timeIntervalSince1970 - Self.keepDays * 86_400
    while let entry = readdir(dir) {
      let length = Int(entry.pointee.d_namlen)
      let name = withUnsafeBytes(of: entry.pointee.d_name) {
        String(decoding: $0.prefix(length), as: UTF8.self)
      }
      guard name.hasSuffix("_0") else { continue }
      var info = stat()
      guard fstatat(fd, name, &info, 0) == 0 else { continue }
      present.insert(name)
      let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
      if let known = files[name], known.modified == modified { continue }
      // A page Discord fetched weeks ago says nothing about new messages: not even opened.
      let pages = modified >= cutoff ? read(fd, cache, name, modified: modified, cutoff: cutoff) : []
      files[name] = (modified, pages)
    }
    files = files.filter { present.contains($0.key) }

    readLogs(folder.appendingPathComponent("logs", isDirectory: true))
    if selfId == nil || Date().timeIntervalSince(selfCheckedAt ?? .distantPast) > 600 {
      selfId = Self.readSelf(folder) ?? selfId
      selfCheckedAt = Date()
    }
    lookAtWindow()
    savePlaces()
  }

  /// One cache file: a page of messages is kept, and so are the posts in a forum's list; channel,
  /// server, invite and search responses are mined for names; anything else is skipped and never
  /// opened again until it changes.
  private func read(_ dir: Int32, _ folder: URL, _ name: String, modified: Double, cutoff: Double)
    -> [Page]
  {
    guard let key = ChromiumCache.url(in: dir, name: name, containing: Self.apiMarker),
      let path = Self.apiPath(key)
    else { return [] }
    let url = folder.appendingPathComponent(name)
    let route = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
    let parts = route.split(separator: "/").map(String.init)
    guard parts.count >= 2 else { return [] }

    let isMessages = parts.count == 3 && parts[0] == "channels" && parts[2] == "messages"
    let isChannel = parts.count == 2 && parts[0] == "channels"
    let isProfile = parts.count == 3 && parts[0] == "guilds" && parts[2] == "profile"
    let isSearch = parts.count == 4 && parts[0] == "guilds" && parts[2] == "messages" && parts[3] == "search"
    let isInvite = parts.count == 2 && parts[0] == "invites"
    // What Discord fetches when a forum is opened: its archived posts, newest activity first, each
    // with its opening message. Live posts come over its websocket instead.
    let isForum = parts.count == 4 && parts[0] == "channels" && parts[2] == "threads" && parts[3] == "search"
    guard isMessages || isChannel || isProfile || isSearch || isInvite || isForum,
      let entry = ChromiumCache.entry(url), entry.ok,
      let json = try? JSONSerialization.jsonObject(with: Data(entry.body))
    else { return [] }

    if isMessages, DiscordDesktop.isSnowflake(parts[1]), let list = json as? [[String: Any]] {
      var kept: [DiscordMessage] = []
      var newest = 0.0
      for raw in list {
        learn(fromMessage: raw)
        guard let m = Self.message(raw) else { continue }
        newest = max(newest, m.time)
        if m.time >= cutoff { kept.append(m) }
      }
      return [
        Page(
          channel: parts[1], fetched: Date(timeIntervalSince1970: modified), messages: kept,
          count: list.count, newest: newest)
      ]
    }
    if isForum, DiscordDesktop.isSnowflake(parts[1]), let result = json as? [String: Any] {
      return readForum(parts[1], result, modified: modified, cutoff: cutoff)
    }
    if isChannel, let c = json as? [String: Any] { learn(fromChannel: c) }
    if isProfile, let g = json as? [String: Any] {
      placesChanged = places.noteServer(parts[1], name: Self.string(g["name"])) || placesChanged
    }
    if isInvite, let invite = json as? [String: Any],
      let guild = invite["guild"] as? [String: Any], let gid = Self.string(guild["id"])
    {
      placesChanged = places.noteServer(gid, name: Self.string(guild["name"])) || placesChanged
      if var channel = invite["channel"] as? [String: Any] {
        channel["guild_id"] = gid
        learn(fromChannel: channel)
      }
    }
    if isSearch, let result = json as? [String: Any] {
      for group in result["messages"] as? [[Any]] ?? [] {
        for case let m as [String: Any] in group {
          if let channel = Self.string(m["channel_id"]) {
            placesChanged = places.note(channel, server: parts[1]) || placesChanged
          }
        }
      }
      for case let thread as [String: Any] in result["threads"] as? [Any] ?? [] {
        learn(fromChannel: thread)
      }
    }
    return []
  }

  /// A forum's list of archived posts: names each post and marks the forum as one, and keeps each
  /// post's opening message as a page of its own. The post's newest activity comes from its last
  /// message's id, a snowflake. Live posts never appear here: they're read once opened.
  private func readForum(_ forum: String, _ result: [String: Any], modified: Double, cutoff: Double)
    -> [Page]
  {
    let threads = (result["threads"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    let guild = threads.lazy.compactMap { Self.string($0["guild_id"]) }.first
    placesChanged = places.note(forum, server: guild, forum: true) || placesChanged
    var lastActive: [String: Double] = [:]
    for thread in threads {
      learn(fromChannel: thread)
      if let id = Self.string(thread["id"]), let last = Self.string(thread["last_message_id"]) {
        lastActive[id] = DiscordDesktop.time(ofSnowflake: last)
      }
    }
    let fetched = Date(timeIntervalSince1970: modified)
    return (result["first_messages"] as? [Any] ?? []).compactMap { raw in
      guard let raw = raw as? [String: Any], let m = Self.message(raw) else { return nil }
      return Page(
        channel: m.channel, fetched: fetched, messages: m.time >= cutoff ? [m] : [], count: 1,
        newest: max(m.time, lastActive[m.channel] ?? 0))
    }
  }

  private static let apiMarker = Array("discord.com/api/".utf8)

  /// "/channels/1/messages?limit=13" from "https://discord.com/api/v9/channels/1/messages?limit=13".
  static func apiPath(_ url: String) -> String? {
    guard let api = url.range(of: "discord.com/api/") else { return nil }
    let host = url[url.startIndex..<api.lowerBound]
    guard host.hasSuffix("://") || host.hasSuffix("ptb.") || host.hasSuffix("canary.") else { return nil }
    var rest = url[api.upperBound...]
    if rest.hasPrefix("v"), let slash = rest.firstIndex(of: "/") { rest = rest[slash...] }
    return rest.hasPrefix("/") ? String(rest) : "/" + rest
  }

  private func learn(fromChannel c: [String: Any]) {
    guard let id = Self.string(c["id"]) else { return }
    let type = Self.int(c["type"]) ?? -1
    let isThread = [10, 11, 12].contains(type)
    let isDM = type == 1 || type == 3
    let isForum = type == 15 || type == 16
    placesChanged =
      places.note(
        id, server: isDM ? DiscordDesktop.directMessages : Self.string(c["guild_id"]),
        name: isDM ? nil : Self.string(c["name"]), parent: isThread ? Self.string(c["parent_id"]) : nil,
        thread: isThread ? true : nil, owner: isThread ? Self.string(c["owner_id"]) : nil,
        group: type == 3 ? true : nil, forum: isForum ? true : nil) || placesChanged
  }

  /// Messages say which server their channel is in when they reply to something, which threads
  /// they started, and, for a thread's first message, which channel the thread is in.
  private func learn(fromMessage m: [String: Any]) {
    guard let channel = Self.string(m["channel_id"]) else { return }
    let ref = m["message_reference"] as? [String: Any]
    let refChannel = Self.string(ref?["channel_id"])
    let refGuild = Self.string(ref?["guild_id"])
    var changed = false
    if let refGuild, refChannel == channel { changed = places.note(channel, server: refGuild) || changed }
    // A forum post's opening message has the post's own id; nothing else shares a channel's id.
    if Self.string(m["id"]) == channel { changed = places.note(channel, thread: true) || changed }
    if let thread = m["thread"] as? [String: Any] {
      learn(fromChannel: thread)
    }
    switch Self.int(m["type"]) {
    case 18:  // "started a thread": the content is its name
      if let refChannel {
        changed =
          places.note(
            refChannel, server: refGuild, name: Self.string(m["content"]), parent: channel,
            thread: true, owner: Self.string((m["author"] as? [String: Any])?["id"])) || changed
      }
    case 21:  // a thread's starter message, pointing at the channel it's in
      if let refChannel, refChannel != channel {
        changed = places.note(channel, server: refGuild, parent: refChannel, thread: true) || changed
      }
    case 3:  // calls happen in DMs
      changed = places.note(channel, server: DiscordDesktop.directMessages) || changed
    default: break
    }
    placesChanged = changed || placesChanged
  }

  static func message(_ m: [String: Any]) -> DiscordMessage? {
    guard let id = string(m["id"]), let channel = string(m["channel_id"]),
      let author = m["author"] as? [String: Any], let authorId = string(author["id"])
    else { return nil }
    let name = string(author["global_name"]) ?? string(author["username"]) ?? "Someone"
    var reply: DiscordMessage.Reply?
    if let r = m["referenced_message"] as? [String: Any] {
      let a = r["author"] as? [String: Any]
      reply = DiscordMessage.Reply(
        id: string(r["id"]), author: string(a?["id"]),
        authorName: string(a?["global_name"]) ?? string(a?["username"]),
        text: clip(r["content"] as? String ?? "", 600))
    }
    var text = m["content"] as? String ?? ""
    var forwarded = false
    if text.isEmpty, let snapshot = (m["message_snapshots"] as? [[String: Any]])?.first,
      let inner = snapshot["message"] as? [String: Any]
    {
      text = inner["content"] as? String ?? ""
      forwarded = true
    }
    let mentions: [(id: String, name: String)] = (m["mentions"] as? [[String: Any]] ?? []).compactMap {
      guard let id = string($0["id"]) else { return nil }
      return (id, string($0["global_name"]) ?? string($0["username"]) ?? "someone")
    }
    let poll = ((m["poll"] as? [String: Any])?["question"] as? [String: Any]).flatMap { string($0["text"]) }
    return DiscordMessage(
      id: id, channel: channel, time: DiscordDesktop.time(ofSnowflake: id), author: authorId,
      authorName: name, bot: bool(author["bot"]) || string(m["webhook_id"]) != nil,
      type: int(m["type"]) ?? 0, text: clip(text, 4000),
      attachments: (m["attachments"] as? [Any])?.count ?? 0, mentions: mentions,
      mentionsEveryone: bool(m["mention_everyone"]), replyTo: reply,
      thread: string((m["thread"] as? [String: Any])?["id"]),
      edited: string(m["edited_timestamp"]) != nil, forwarded: forwarded,
      sticker: (m["sticker_items"] as? [[String: Any]])?.first.flatMap { string($0["name"]) },
      poll: poll)
  }

  private static func clip(_ s: String, _ max: Int) -> String {
    s.count <= max ? s : String(s.prefix(max - 1)) + "…"
  }

  // MARK: - Discord's log: which server each channel is in

  private static let routePattern = try! NSRegularExpression(
    pattern: #"^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)\][^\n]*?Transitioning to (\S+)"#,
    options: [.anchorsMatchLines])
  private static let logTime: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f
  }()

  /// Discord logs every move between channels ("Transitioning to /channels/<server>/<channel>"),
  /// which is the only place on disk that says which server a channel is in. Only new lines are
  /// read; a log that was rotated is read from the start.
  private func readLogs(_ folder: URL) {
    for name in ["renderer_js.old.log", "renderer_js.log"] {
      let url = folder.appendingPathComponent(name)
      guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
        let size = (attrs[.size] as? NSNumber)?.intValue,
        let fileId = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
      else { continue }
      var mark = logMarks[name] ?? (fileId, 0)
      if mark.file != fileId || size < mark.offset { mark = (fileId, 0) }
      defer { logMarks[name] = mark }
      guard size > mark.offset, let handle = try? FileHandle(forReadingFrom: url) else { continue }
      defer { try? handle.close() }
      guard (try? handle.seek(toOffset: UInt64(mark.offset))) != nil,
        let data = try? handle.readToEnd(), let lastLine = data.lastIndex(of: 0x0A)
      else { continue }
      let chunk = data[data.startIndex...lastLine]
      mark.offset += chunk.count
      scanLog(String(decoding: chunk, as: UTF8.self), current: name == "renderer_js.log")
    }
  }

  private func scanLog(_ text: String, current: Bool) {
    let range = NSRange(text.startIndex..., in: text)
    var last: (Date, String)?
    for match in Self.routePattern.matches(in: text, range: range) {
      guard let timeRange = Range(match.range(at: 1), in: text),
        let pathRange = Range(match.range(at: 2), in: text)
      else { continue }
      let path = String(text[pathRange])
      if let (server, parent, thread) = Self.threadRoute(path) {
        // A thread opened beside its channel, or a post opened from its forum. Live posts reach
        // Discord over its websocket, so this is how a forum's open posts are known to be in it.
        placesChanged = places.note(thread, server: server, parent: parent, thread: true) || placesChanged
      } else if let (server, channel) = Self.channelRoute(path) {
        placesChanged = places.note(channel, server: server) || placesChanged
      }
      if current, let time = Self.logTime.date(from: String(text[timeRange])) { last = (time, path) }
    }
    if let last { lastRoute = (last.0, last.1) }
  }

  /// ("123", "456", "789") for "/channels/123/456/threads/789": a thread and the channel or forum
  /// it was opened from. Nil for anything else.
  static func threadRoute(_ path: String) -> (server: String, parent: String, thread: String)? {
    let parts = path.split(separator: "?").first?.split(separator: "/") ?? []
    guard parts.count >= 5, parts[0] == "channels", DiscordDesktop.isSnowflake(parts[1]),
      DiscordDesktop.isSnowflake(parts[2]), parts[3] == "threads", DiscordDesktop.isSnowflake(parts[4])
    else { return nil }
    return (String(parts[1]), String(parts[2]), String(parts[4]))
  }

  /// ("123", "456") for "/channels/123/456" (or a message in it), ("@me", "456") for a DM, and the
  /// thread for "/channels/123/456/threads/789". Nil for anything else.
  static func channelRoute(_ path: String) -> (server: String, channel: String)? {
    let parts = path.split(separator: "?").first?.split(separator: "/") ?? []
    guard parts.count >= 3, parts[0] == "channels",
      parts[1] == DiscordDesktop.directMessages || DiscordDesktop.isSnowflake(parts[1]),
      DiscordDesktop.isSnowflake(parts[2])
    else { return nil }
    if parts.count >= 5, parts[3] == "threads", DiscordDesktop.isSnowflake(parts[4]) {
      return (String(parts[1]), String(parts[4]))
    }
    guard parts.count == 3 || (parts.count == 4 && DiscordDesktop.isSnowflake(parts[3])) else {
      return nil
    }
    return (String(parts[1]), String(parts[2]))
  }

  // MARK: - Discord's window: names

  /// Discord's window title names the channel and server it shows ("#general | Puzzmo - Discord").
  /// Paired with the last place its log went, that names a channel. A pair is trusted only when
  /// two looks in a row agree, since the title and the log can each lag the other. Needs
  /// Accessibility; without it this does nothing, and it never asks.
  @discardableResult
  private func lookAtWindow() -> Bool {
    guard let route = lastRoute, Date().timeIntervalSince(route.time) > 1.5,
      let title = Self.windowTitle()
    else {
      pendingTitle = nil
      return false
    }
    defer { pendingTitle = (route.path, title) }
    guard let pending = pendingTitle, pending == (route.path, title),
      let (server, channel) = Self.channelRoute(route.path), let parsed = Self.parseTitle(title)
    else { return false }
    let isDM = server == DiscordDesktop.directMessages
    // A DM's title has no server; a server channel's does. A thread's is quoted, a channel's isn't.
    guard isDM == (parsed.server == nil) else { return false }
    if let known = places.channels[channel]?.thread, known != parsed.quoted { return false }
    var changed = places.note(
      channel, server: server, name: parsed.channel, fromTitle: true,
      thread: parsed.quoted ? true : nil)
    if !isDM, let name = parsed.server { changed = places.noteServer(server, name: name) || changed }
    placesChanged = changed || placesChanged
    return changed
  }

  private static func windowTitle() -> String? {
    guard AXIsProcessTrusted(), let app = DiscordDesktop.runningApp else { return nil }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(ax, 0.5)
    var windows: CFTypeRef?
    guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &windows) == .success
    else { return nil }
    for window in windows as? [AXUIElement] ?? [] {
      var title: CFTypeRef?
      if AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) == .success,
        let text = title as? String, text.contains("Discord")
      {
        return text
      }
    }
    return nil
  }

  /// "#general | Puzzmo - Discord" → ("general", "Puzzmo"); "\"Thread\" | Puzzmo - Discord" →
  /// ("Thread", "Puzzmo", quoted); "@ned - Discord" → ("ned", nil). Nil for titles that name no
  /// channel.
  static func parseTitle(_ raw: String) -> (channel: String, server: String?, quoted: Bool)? {
    var t = raw.trimmingCharacters(in: .whitespaces)
    t = t.replacingOccurrences(of: #"^((\(\d+\)|•)\s*)+"#, with: "", options: .regularExpression)
    for suffix in [" - Discord Canary", " - Discord PTB", " - Discord"] where t.hasSuffix(suffix) {
      t.removeLast(suffix.count)
      break
    }
    if t.hasPrefix("Discord | ") { t.removeFirst("Discord | ".count) }
    guard !t.isEmpty, t != "Discord" else { return nil }

    func split(_ pattern: String) -> (String, String?)? {
      guard let re = try? NSRegularExpression(pattern: pattern),
        let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
        let a = Range(m.range(at: 1), in: t)
      else { return nil }
      let b = Range(m.range(at: 2), in: t).map { String(t[$0]) }
      return (String(t[a]), b)
    }
    let thread = split(#"^["“](.+)["”](?: \| (.+))?$"#)
    let parsed =
      split(#"^#(\S+)(?: \| (.+))?$"#)  // a text channel
      ?? thread  // a thread or forum post, quoted
      ?? split(#"^@(.+?)()$"#)  // a DM
      ?? split(#"^(.+?) \| (.+)$"#)  // a voice channel or the like
    guard let (channel, server) = parsed, !channel.isEmpty else { return nil }
    let s = server?.trimmingCharacters(in: .whitespaces)
    return (channel, s?.isEmpty == false ? s : nil, thread != nil)
  }

  private func savePlaces() {
    guard placesChanged else { return }
    do {
      try places.save()
      placesChanged = false
    } catch {
      NSLog("Tideline: couldn't save Discord's names: \(error)")
    }
  }

  // MARK: - Who the user is

  /// The signed-in user's id: Local Storage's `user_id_cache`. Only that key is kept; the login
  /// token in the same store is never decoded.
  static func readSelf(_ folder: URL) -> String? {
    let storage = folder.appendingPathComponent("Local Storage/leveldb", isDirectory: true)
    let keys = DiscordDesktop.origins.map { Array("_\($0)\u{0}\u{1}user_id_cache".utf8) }
    let values = LevelDB.values(in: storage, keys: Set(keys))
    for key in keys {
      guard let v = values[key], let kind = v.first else { continue }
      // Local Storage starts each value with its encoding: 1 for Latin-1, 0 for UTF-16.
      let text =
        kind == 0
        ? String(bytes: v.dropFirst(), encoding: .utf16LittleEndian)
        : String(bytes: v.dropFirst(), encoding: .isoLatin1)
      let digits = text?.filter { $0.isASCII && $0.isNumber } ?? ""
      if DiscordDesktop.isSnowflake(digits) { return digits }
    }
    return nil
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

  static func double(_ value: Any?) -> Double? {
    switch value {
    case let n as Double: return n
    case let n as Int: return Double(n)
    case let n as NSNumber: return n.doubleValue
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
struct DiscordChannelsFile {
  var json: [String: Any]

  static func load() -> DiscordChannelsFile {
    guard let data = try? Data(contentsOf: DiscordDesktop.channelsFile),
      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return DiscordChannelsFile(json: [:]) }
    return DiscordChannelsFile(json: json)
  }

  func save() throws {
    let url = DiscordDesktop.channelsFile
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try JSONSerialization.data(
      withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try (data + Data("\n".utf8)).write(to: url, options: .atomic)
  }

  private var servers: [String: Any] { json["servers"] as? [String: Any] ?? [:] }

  /// The file's key for a server: its id, else its name.
  func key(for id: String, name: String?) -> String? {
    if servers[id] != nil { return id }
    guard let name = name?.lowercased() else { return nil }
    return servers.keys.first { $0.lowercased() == name }
  }

  private func entry(_ s: DiscordServer) -> [String: Any] {
    key(for: s.id, name: s.name).flatMap { servers[$0] as? [String: Any] } ?? [:]
  }

  /// Entries as objects; a bare string is an id or a name.
  private static func channels(_ entry: [String: Any]) -> [[String: Any]] {
    (entry["channels"] as? [Any] ?? []).compactMap { item in
      if let s = item as? String { return DiscordDesktop.isSnowflake(s) ? ["id": s] : ["name": s] }
      return item as? [String: Any]
    }
  }

  private static func matches(_ e: [String: Any], _ c: DiscordChannel) -> Bool {
    if let id = e["id"] as? String, !id.isEmpty { return id == c.id }
    return (e["name"] as? String).map { c.matches(name: $0) } ?? false
  }

  func isChosen(_ c: DiscordChannel, in s: DiscordServer) -> Bool {
    let e = entry(s)
    return (e["all"] as? Bool ?? false) || Self.channels(e).contains { Self.matches($0, c) }
  }

  func isStarred(_ c: DiscordChannel, in s: DiscordServer) -> Bool {
    Self.channels(entry(s)).contains { Self.matches($0, c) && ($0["star"] as? Bool ?? false) }
  }

  func all(in s: DiscordServer) -> Bool { entry(s)["all"] as? Bool ?? false }

  /// What's chosen in a server, from the file alone (no need to read Discord's cache).
  func summary(for id: String) -> (channels: Int, starred: Int, all: Bool)? {
    guard let key = key(for: id, name: nil), let e = servers[key] as? [String: Any] else { return nil }
    let channels = Self.channels(e)
    return (
      channels.count, channels.filter { $0["star"] as? Bool ?? false }.count, e["all"] as? Bool ?? false
    )
  }

  private mutating func update(_ s: DiscordServer, _ change: (inout [String: Any]) -> Void) {
    var all = servers
    let key = key(for: s.id, name: s.name) ?? s.id
    var e = all[key] as? [String: Any] ?? [:]
    if s.isDirectMessages || s.name != nil { e["name"] = s.label }
    change(&e)
    all[key] = e
    json["servers"] = all
  }

  /// Gives a server that was just turned on its entry, so Claude can see it by name.
  mutating func ensure(_ s: DiscordServer) {
    update(s) { e in if e["channels"] == nil { e["channels"] = [Any]() } }
  }

  /// The entry Settings writes: the id, and the name when it's known, for Claude to read.
  private static func entry(for c: DiscordChannel) -> [String: Any] {
    var e: [String: Any] = ["id": c.id]
    if c.name != nil || c.isDirect { e["name"] = c.isDirect ? "@\(c.label)" : c.label }
    return e
  }

  mutating func set(_ c: DiscordChannel, chosen: Bool, in s: DiscordServer) {
    update(s) { e in
      var list = Self.channels(e).filter { !Self.matches($0, c) }
      if chosen { list.append(Self.entry(for: c)) }
      e["channels"] = list
    }
  }

  /// Starring chooses it too: a channel can't matter most and go unread.
  mutating func setStar(_ c: DiscordChannel, _ on: Bool, in s: DiscordServer) {
    update(s) { e in
      var list = Self.channels(e)
      if let i = list.firstIndex(where: { Self.matches($0, c) }) {
        if on { list[i]["star"] = true } else { list[i].removeValue(forKey: "star") }
      } else if on {
        var entry = Self.entry(for: c)
        entry["star"] = true
        list.append(entry)
      }
      e["channels"] = list
    }
  }

  mutating func setAll(_ on: Bool, in s: DiscordServer) {
    update(s) { e in
      if on { e["all"] = true } else { e.removeValue(forKey: "all") }
    }
  }
}
