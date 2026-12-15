import AppKit
import Contacts
import CryptoKit
import Foundation

/// Messages on this Mac (iMessage, SMS and RCS): where its database is, and which chats the user
/// lets Tideline read.
enum IMessageApp {
  static let capability = "imessage.messages"

  static var databaseURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Messages/chat.db")
  }

  enum Access: Equatable { case allowed, denied, missing }

  /// Whether Tideline can read Messages' database. macOS guards its folder: reading it takes Full
  /// Disk Access, which macOS never asks for. The user turns it on in System Settings.
  static var access: Access {
    let fd = Darwin.open(databaseURL.path, O_RDONLY)
    if fd >= 0 {
      Darwin.close(fd)
      return .allowed
    }
    return errno == ENOENT ? .missing : .denied
  }

  static let needsAccess =
    "Tideline needs Full Disk Access to read Messages: System Settings → Privacy & Security → "
    + "Full Disk Access."

  static func openFullDiskAccessSettings() {
    show("x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
  }

  static func openContactsSettings() {
    show("x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")
  }

  private static func show(_ link: String) {
    if let url = URL(string: link) { NSWorkspace.shared.open(url) }
  }

  private static let chatsKey = "imessageChats"
  private static let priorityKey = "imessagePriorityChats"

  /// The chats the user chose in Settings, by opaque id. The bridge returns messages from these
  /// only, whatever a current asks for.
  static var chosenChats: [String] {
    get { UserDefaults.standard.stringArray(forKey: chatsKey) ?? [] }
    set { UserDefaults.standard.set(newValue, forKey: chatsKey) }
  }

  /// Chosen chats the user starred as mattering most (a partner, say). The tide is told so.
  static var priorityChats: [String] {
    get { UserDefaults.standard.stringArray(forKey: priorityKey) ?? [] }
    set { UserDefaults.standard.set(newValue, forKey: priorityKey) }
  }
}

/// One chat, as Settings lists it.
struct IMessageChat: Identifiable, Hashable, Sendable {
  let id: String
  /// As the user knows it: a contact's name or the group's, else the number or address. This one
  /// stays in Settings; the names that cross the bridge never hold a number or address.
  let name: String
  let isGroup: Bool
  let isNoteToSelf: Bool
  /// "SMS" or "RCS" when the chat has never been iMessage.
  let textService: String?
  let activeAt: Date?
}

/// Reads Messages' history, read-only.
///
/// What crosses the bridge is a projection. People and chats are opaque ids made from their
/// numbers and addresses, which never cross themselves, and names come from Contacts once the
/// user lets Tideline read it. Since macOS 13, Messages leaves `text` empty on most messages and
/// keeps it only in `attributedBody`, so that's decoded here.
final class IMessageReader: @unchecked Sendable {
  static let shared = IMessageReader()

  /// Serializes database work.
  private let lock = NSLock()
  private let contacts = ContactNames()

  /// One conversation as Messages shows it: the chats that share an identifier, such as a
  /// person's iMessage and SMS threads.
  private struct Conversation {
    let id: String
    /// chat_identifier: a number or address for a direct chat, "chat…" for a group.
    let identifier: String
    let isGroup: Bool
    var rowids: [Int64] = []
    var displayName: String?
    var services = Set<String>()
  }

  // MARK: - What Settings and the bridge ask for

  /// The most recently active chats, for choosing in Settings.
  func recentChats(limit: Int = 80) throws -> [IMessageChat] {
    try withDatabase { db in
      let own = try Self.ownHandles(db)
      let conversations = try Self.conversations(db)
      var lastDate: [Int64: Int64] = [:]
      for row in try db.rows(
        "SELECT chat_id, max(message_date) AS last FROM chat_message_join GROUP BY chat_id")
      {
        if let chat = Self.int(row["chat_id"]), let last = Self.int(row["last"]) {
          lastDate[chat] = last
        }
      }
      let members = try Self.members(db, of: conversations)
      let recent =
        conversations
        .map { c in (c, c.rowids.compactMap { lastDate[$0] }.max() ?? 0) }
        .filter { $0.1 > 0 }
        .sorted { $0.1 > $1.1 }
        .prefix(limit)
        .map { c, last in
          IMessageChat(
            id: c.id, name: name(of: c, members: members, own: own, local: true),
            isGroup: c.isGroup, isNoteToSelf: Self.isNoteToSelf(c, own: own),
            textService: Self.textService(c),
            activeAt: Date(timeIntervalSince1970: Double(Self.unixMs(last)) / 1000))
        }
      return recent
    }
  }

  /// New messages after `afterRowid`, sent at or after `sinceMs`, from the chosen chats, or from
  /// those of `chats` that are chosen: a current can narrow the choice, never widen it. With no
  /// chats chosen it answers without opening the database.
  func messages(_ args: [String: Any]) throws -> [String: Any] {
    let chosen = IMessageApp.chosenChats
    func nothing(_ chosen: [String]) -> [String: Any] {
      ["messages": [Any](), "chats": [Any](), "people": [Any](), "chosen": chosen]
    }
    guard !chosen.isEmpty else { return nothing([]) }
    let asked = Set((args["chats"] as? [String]).map { a in chosen.filter(a.contains) } ?? chosen)
    guard !asked.isEmpty else { return nothing(chosen) }
    let after = Self.int(args["afterRowid"]) ?? 0
    let since = Self.int(args["sinceMs"]) ?? 0
    let limit = min(max(Self.int(args["limit"]) ?? 200, 1), 500)
    let priority = Set(IMessageApp.priorityChats)

    return try withDatabase { db in
      // One snapshot for everything below, while Messages keeps writing.
      try db.exec("BEGIN")
      defer { try? db.exec("COMMIT") }

      let own = try Self.ownHandles(db)
      let conversations = try Self.conversations(db).filter { asked.contains($0.id) }
      var chatOfRow: [Int64: String] = [:]
      for c in conversations { for r in c.rowids { chatOfRow[r] = c.id } }
      let maxRowid = Self.int(try db.rows("SELECT max(ROWID) AS m FROM message").first?["m"]) ?? 0
      let rows =
        chatOfRow.isEmpty
        ? []
        : try Self.messageRows(
          db, after: after, sinceDate: Self.appleDate(unixMs: since),
          chats: Array(chatOfRow.keys), limit: limit)
      let messages = rows.compactMap { row in
        Self.int(row["chat"]).flatMap { chatOfRow[$0] }.flatMap {
          Self.project(row, chat: $0, own: own)
        }
      }

      // Names for whoever wrote these, and for the other person in each direct chat.
      var handles = Set<String>()
      for row in rows where !Self.bool(row["fromMe"]) {
        if let h = Self.string(row["sender"]) { handles.insert(h) }
      }
      for c in conversations where !c.isGroup && !Self.isNoteToSelf(c, own: own) {
        handles.insert(c.identifier)
      }
      let people = handles.sorted().map { h -> [String: Any] in
        var person: [String: Any] = ["handle": Self.opaque(h)]
        person["name"] = contacts.name(for: h)
        return person
      }

      let members = try Self.members(db, of: conversations)
      let chats = conversations.map { c -> [String: Any] in
        let noteToSelf = Self.isNoteToSelf(c, own: own)
        var chat: [String: Any] = [
          "id": c.id,
          "type": noteToSelf ? "note_to_self" : c.isGroup ? "group" : "direct",
          "name": name(of: c, members: members, own: own, local: false),
        ]
        if !c.isGroup, !noteToSelf { chat["handle"] = Self.opaque(c.identifier) }
        chat["service"] = Self.textService(c)
        if priority.contains(c.id) { chat["priority"] = true }
        return chat
      }

      return [
        "messages": messages,
        "chats": chats,
        "people": people,
        "self": [
          "handles": own.map(Self.opaque).sorted(),
          "name": contacts.myName().map { $0 as Any } ?? NSNull(),
        ],
        "maxRowid": maxRowid,
        "chosen": chosen,
      ]
    }
  }

  /// For `Tideline --imessage-check`: what Tideline makes of Messages' database, as counts and
  /// column names. Never message text, names, numbers or addresses.
  func describe() throws -> [String: Any] {
    try withDatabase { db in
      var out: [String: Any] = [:]
      out["contactsAllowed"] = ContactNames.isAllowed
      let started = Date()
      if let counts = contacts.counts {
        out["contacts.numbers"] = counts.numbers
        out["contacts.addresses"] = counts.addresses
        out["contacts.readMs"] = Int(Date().timeIntervalSince(started) * 1000)
      }
      for table in ["message", "chat", "handle"] {
        out["\(table).columns"] = try db.columns(table).sorted()
      }
      let maxRowid = Self.int(try db.rows("SELECT max(ROWID) AS m FROM message").first?["m"]) ?? 0
      out["message.count"] = try db.rows("SELECT count(*) AS n FROM message").first?["n"]
      out["message.maxRowid"] = maxRowid

      let own = try Self.ownHandles(db)
      out["ownHandles"] = own.count
      let conversations = try Self.conversations(db)
      out["conversations"] = conversations.count
      out["conversations.groups"] = conversations.filter(\.isGroup).count
      out["conversations.groupsNamedInMessages"] =
        conversations.filter { $0.isGroup && $0.displayName != nil }.count
      out["conversations.spanningServices"] = conversations.filter { $0.rowids.count > 1 }.count
      out["conversations.noteToSelf"] =
        conversations.filter { Self.isNoteToSelf($0, own: own) }.count
      out["conversations.textOnly"] = conversations.filter { Self.textService($0) != nil }.count
      let direct = conversations.filter { !$0.isGroup && !Self.isNoteToSelf($0, own: own) }
      out["conversations.directWithContactName"] =
        direct.filter { contacts.name(for: $0.identifier) != nil }.count
      let handles = try db.rows("SELECT DISTINCT id FROM handle").compactMap {
        Self.string($0["id"])
      }
      out["handles"] = handles.count
      out["handles.named"] = handles.filter { contacts.name(for: $0) != nil }.count

      // The newest messages, through the same projection the bridge sends.
      var chatOfRow: [Int64: String] = [:]
      for c in conversations { for r in c.rowids { chatOfRow[r] = c.id } }
      let rows = try Self.messageRows(
        db, after: max(0, maxRowid - 5000), sinceDate: Self.appleDate(unixMs: 0),
        chats: Array(chatOfRow.keys), limit: 5000)
      var counts: [String: Int] = [:]
      var keys = Set<String>()
      for row in rows {
        guard let chat = Self.int(row["chat"]).flatMap({ chatOfRow[$0] }),
          let m = Self.project(row, chat: chat, own: own)
        else {
          counts["unprojected", default: 0] += 1
          continue
        }
        keys.formUnion(m.keys)
        counts["projected", default: 0] += 1
        if Self.string(row["text"]) == nil, row["body"] != nil {
          counts[m["text"] == nil ? "bodyUndecoded" : "textFromBody", default: 0] += 1
        }
        if m["text"] == nil { counts["noText", default: 0] += 1 }
        for flag in [
          "audio", "reaction", "event", "retracted", "scheduled", "replyToMe", "mentionsMe",
        ] where m[flag] != nil {
          counts[flag, default: 0] += 1
        }
        if (m["attachments"] as? Int ?? 0) > 0 { counts["withAttachments", default: 0] += 1 }
        if let s = m["service"] as? String { counts["service \(s)", default: 0] += 1 }
      }
      out["recent"] = counts
      out["recent.keys"] = keys.sorted()
      return out
    }
  }

  // MARK: - Reading

  private static func conversations(_ db: ReadOnlySQLite) throws -> [Conversation] {
    var byIdentifier: [String: Conversation] = [:]
    var order: [String] = []
    for row in try db.rows(
      "SELECT ROWID, chat_identifier, style, display_name, service_name FROM chat ORDER BY ROWID")
    {
      guard let rowid = int(row["ROWID"]), let identifier = string(row["chat_identifier"]) else {
        continue
      }
      let key = identifier.lowercased()
      if byIdentifier[key] == nil {
        // 43 is a group; 45 a direct chat.
        let isGroup = int(row["style"]) == 43
        byIdentifier[key] = Conversation(
          id: opaque("chat:" + key), identifier: identifier, isGroup: isGroup)
        order.append(key)
      }
      byIdentifier[key]!.rowids.append(rowid)
      if let name = string(row["display_name"]) { byIdentifier[key]!.displayName = name }
      if let service = string(row["service_name"]) { byIdentifier[key]!.services.insert(service) }
    }
    return order.map { byIdentifier[$0]! }
  }

  private static func messageRows(
    _ db: ReadOnlySQLite, after: Int64, sinceDate: Int64, chats: [Int64], limit: Int64
  ) throws -> [[String: Any]] {
    let have = try db.columns("message")
    // Columns some versions of macOS lack read as 0.
    func column(_ name: String) -> String { have.contains(name) ? "m.\(name)" : "0" }
    let threads = have.contains("thread_originator_guid")
    let marks = Array(repeating: "?", count: chats.count).joined(separator: ",")
    return try db.rows(
      """
      SELECT m.ROWID AS rowid, j.chat_id AS chat, m.date AS date, m.is_from_me AS fromMe,
        h.id AS sender, m.text AS text, m.attributedBody AS body,
        m.cache_has_attachments AS hasAttachments, \(column("is_audio_message")) AS audio,
        \(column("associated_message_type")) AS associated, \(column("item_type")) AS itemType,
        \(column("date_retracted")) AS retracted, \(column("schedule_type")) AS scheduleType,
        m.is_sent AS isSent, m.service AS service,
        \(threads ? "o.is_from_me" : "0") AS replyToMe
      FROM message m
      JOIN chat_message_join j ON j.message_id = m.ROWID
      LEFT JOIN handle h ON h.ROWID = m.handle_id
      \(threads ? "LEFT JOIN message o ON o.guid = m.thread_originator_guid" : "")
      WHERE m.ROWID > ? AND m.date >= ? AND j.chat_id IN (\(marks))
      ORDER BY m.ROWID LIMIT ?
      """, [after, sinceDate] + chats + [limit], blobs: true)
  }

  /// Members of the groups Messages has no name for, by chat row, to name them by who's in them.
  private static func members(_ db: ReadOnlySQLite, of conversations: [Conversation]) throws
    -> [Int64: [String]]
  {
    let rowids = conversations.filter { $0.isGroup && $0.displayName == nil }.flatMap(\.rowids)
    guard !rowids.isEmpty else { return [:] }
    var out: [Int64: [String]] = [:]
    for row in try db.rows(
      """
      SELECT chj.chat_id AS chat, h.id AS handle FROM chat_handle_join chj
      JOIN handle h ON h.ROWID = chj.handle_id
      WHERE chj.chat_id IN (\(Array(repeating: "?", count: rowids.count).joined(separator: ",")))
      """, rowids)
    {
      if let chat = int(row["chat"]), let handle = string(row["handle"]) {
        out[chat, default: []].append(handle)
      }
    }
    return out
  }

  /// The user's own numbers and addresses: what Messages sends from.
  private static func ownHandles(_ db: ReadOnlySQLite) throws -> Set<String> {
    var out = Set<String>()
    for row in try db.rows("SELECT DISTINCT account_login, last_addressed_handle FROM chat") {
      for key in ["account_login", "last_addressed_handle"] {
        guard var handle = string(row[key]) else { continue }
        // account_login is "E:<address>" or "P:<number>".
        if handle.hasPrefix("E:") || handle.hasPrefix("P:") { handle = String(handle.dropFirst(2)) }
        if !handle.isEmpty { out.insert(handle.lowercased()) }
      }
    }
    return out
  }

  // MARK: - Projections

  /// Only what a current needs from a message.
  private static func project(_ row: [String: Any], chat: String, own: Set<String>)
    -> [String: Any]?
  {
    guard let rowid = int(row["rowid"]) else { return nil }
    let fromMe = bool(row["fromMe"])
    let body = row["body"] as? Data
    let text = string(row["text"]) ?? body.flatMap(bodyText)
    var out: [String: Any] = ["rowid": rowid, "chat": chat, "fromMe": fromMe]
    if let date = int(row["date"]), date > 0 { out["sentAt"] = unixMs(date) }
    if !fromMe, let sender = string(row["sender"]) { out["sender"] = opaque(sender) }
    out["text"] = text
    // Each attachment leaves U+FFFC in the text where it was.
    let placeholders = text?.unicodeScalars.filter { $0 == "\u{FFFC}" }.count ?? 0
    out["attachments"] = placeholders > 0 ? placeholders : (bool(row["hasAttachments"]) ? 1 : 0)
    if bool(row["audio"]) { out["audio"] = true }
    // Tapbacks, stickers and taking them back all point at another message.
    if (int(row["associated"]) ?? 0) != 0 { out["reaction"] = true }
    // Joining, leaving, renaming the group, its photo.
    if (int(row["itemType"]) ?? 0) != 0 { out["event"] = true }
    if (int(row["retracted"]) ?? 0) > 0 { out["retracted"] = true }
    if (int(row["scheduleType"]) ?? 0) != 0, !bool(row["isSent"]) { out["scheduled"] = true }
    if !fromMe, bool(row["replyToMe"]) { out["replyToMe"] = true }
    if !fromMe, let body, mentions(body, anyOf: own) { out["mentionsMe"] = true }
    out["service"] = string(row["service"])
    return out
  }

  /// What to call a chat. A `local` name is for Settings on this Mac and may fall back to a number
  /// or address; the others cross the bridge and never do.
  private func name(
    of c: Conversation, members: [Int64: [String]], own: Set<String>, local: Bool
  ) -> String {
    if Self.isNoteToSelf(c, own: own) { return "Note to Self" }
    if !c.isGroup {
      return contacts.name(for: c.identifier) ?? (local ? c.identifier : "Unknown contact")
    }
    if let name = c.displayName { return name }
    var seen = Set<String>()
    let others = c.rowids.flatMap { members[$0] ?? [] }
      .filter { !own.contains($0.lowercased()) && seen.insert($0.lowercased()).inserted }
    // First names, as Messages titles a group.
    let known = others.compactMap { handle in
      contacts.name(for: handle).map { String($0.split(separator: " ").first ?? Substring($0)) }
        ?? (local ? handle : nil)
    }
    guard !known.isEmpty else {
      return others.isEmpty ? "Group chat" : "Group of \(others.count + 1)"
    }
    let shown = known.prefix(3)
    let rest = others.count - shown.count
    return shown.joined(separator: ", ")
      + (rest > 0 ? " and \(rest) other\(rest == 1 ? "" : "s")" : "")
  }

  /// A direct chat with one of the user's own numbers or addresses.
  private static func isNoteToSelf(_ c: Conversation, own: Set<String>) -> Bool {
    !c.isGroup && own.contains(c.identifier.lowercased())
  }

  /// "SMS" or "RCS" for a chat that has never been iMessage.
  private static func textService(_ c: Conversation) -> String? {
    guard !c.services.isEmpty, !c.services.contains("iMessage") else { return nil }
    return c.services.contains("SMS") ? "SMS" : c.services.contains("RCS") ? "RCS" : nil
  }

  // MARK: - Opening the database

  private func withDatabase<T>(_ body: (ReadOnlySQLite) throws -> T) throws -> T {
    lock.lock()
    defer { lock.unlock() }
    switch IMessageApp.access {
    case .missing: throw RPCError("Messages has no history on this Mac yet")
    case .denied: throw RPCError(IMessageApp.needsAccess)
    case .allowed: break
    }
    return try body(
      try ReadOnlySQLite(path: IMessageApp.databaseURL.path, name: "Messages' database"))
  }

  // MARK: - Decoding

  /// The text of an `attributedBody`: an NSAttributedString written with NSArchiver (a
  /// "typedstream"). NSUnarchiver would read it, but it makes whatever classes an archive names,
  /// and this one holds other people's messages. So read just the string: it follows the first
  /// NSString class, after "+" (raw bytes), as a length then UTF-8. The length is one byte below
  /// 0x80, or 0x81 then two bytes, or 0x82 then four, little-endian.
  static func bodyText(_ data: Data) -> String? {
    let bytes = [UInt8](data)
    guard let cls = bytes.firstRange(of: Array("NSString".utf8)) else { return nil }
    let window = bytes[cls.upperBound..<min(cls.upperBound + 16, bytes.count)]
    guard let marker = window.firstRange(of: [0x84, 0x01, 0x2B]) else { return nil }
    var p = marker.upperBound
    func le(_ n: Int) -> Int? {
      guard p + n <= bytes.count else { return nil }
      defer { p += n }
      return (0..<n).reduce(0) { $0 | Int(bytes[p + $1]) << (8 * $1) }
    }
    guard let tag = le(1) else { return nil }
    let length: Int?
    switch tag {
    case 0x81: length = le(2)
    case 0x82: length = le(4)
    case ..<0x80: length = tag
    default: length = nil
    }
    guard let length, p + length <= bytes.count else { return nil }
    return String(bytes: bytes[p..<(p + length)], encoding: .utf8)
  }

  /// Whether an `attributedBody` @-mentions one of `handles`: Messages marks a mention with the
  /// person's number or address after `__kIMMentionConfirmedMention`.
  static func mentions(_ data: Data, anyOf handles: Set<String>) -> Bool {
    let bytes = [UInt8](data)
    guard !handles.isEmpty,
      let key = bytes.firstRange(of: Array("__kIMMentionConfirmedMention".utf8))
    else { return false }
    let rest = bytes[key.upperBound...].map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
    return handles.contains { rest.firstRange(of: Array($0.lowercased().utf8)) != nil }
  }

  /// An id for a number, address or chat that's the same on every Mac. It's a hash, so it hides
  /// the number from whatever reads it, though anyone who already has a number could check it.
  static func opaque(_ s: String) -> String {
    SHA256.hash(data: Data("tideline.imessage:\(s.lowercased())".utf8))
      .prefix(10).map { String(format: "%02x", $0) }.joined()
  }

  /// Messages' dates count from 2001, in nanoseconds (seconds before macOS 10.13).
  static func unixMs(_ date: Int64) -> Int64 {
    let seconds = date > 10_000_000_000 ? Double(date) / 1e9 : Double(date)
    return Int64((seconds + 978_307_200) * 1000)
  }

  static func appleDate(unixMs: Int64) -> Int64 { (unixMs - 978_307_200_000) * 1_000_000 }

  // MARK: - Loose helpers

  static func string(_ value: Any?) -> String? { SignalReader.string(value) }
  static func int(_ value: Any?) -> Int64? { SignalReader.int(value) }
  static func bool(_ value: Any?) -> Bool { SignalReader.bool(value) }
}

/// Names for numbers and addresses, from Contacts. Only once the user has let Tideline read
/// Contacts: nothing here ever asks.
///
/// It reads every contact's name, numbers and addresses once, then matches in memory, again after
/// ten minutes. Never `predicateForContacts(matching: CNPhoneNumber)`: on macOS that fetch reads
/// fields it wasn't asked for and raises an Objective-C exception inside Contacts, which Swift
/// can't catch, so it stopped the app. Each one also took 200–300 ms.
final class ContactNames: @unchecked Sendable {
  private let lock = NSLock()
  private let store = CNContactStore()
  private var book: Book?
  private var readAt = Date.distantPast

  static var isAllowed: Bool { CNContactStore.authorizationStatus(for: .contacts) == .authorized }

  /// Asks the user, the first time only: from Settings, while they choose chats.
  static func requestAccess() async -> Bool {
    // macOS stops an app that asks without a usage description, and `swift run` has no bundle.
    guard Bundle.main.bundleIdentifier != nil,
      CNContactStore.authorizationStatus(for: .contacts) == .notDetermined
    else { return isAllowed }
    return (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
  }

  func name(for handle: String) -> String? { current()?.name(for: handle) }

  /// The user's own name, from their card in Contacts.
  func myName() -> String? { current()?.me }

  /// How many numbers and addresses Contacts has names for, for `--imessage-check`.
  var counts: (numbers: Int, addresses: Int)? {
    current().map { ($0.numbers.values.reduce(0) { $0 + $1.count }, $0.addresses.count) }
  }

  private func current() -> Book? {
    guard Self.isAllowed else { return nil }
    lock.lock()
    defer { lock.unlock() }
    if let book, Date().timeIntervalSince(readAt) < 600 { return book }
    let read = Book(store: store)
    book = read
    readAt = Date()
    return read
  }

  /// Every contact with a name, by address and by number.
  struct Book {
    var addresses: [String: String] = [:]
    /// By the number's last seven digits, which every way of writing it shares.
    var numbers: [String: [(digits: String, name: String)]] = [:]
    var me: String?

    init() {}

    init(store: CNContactStore) {
      let request = CNContactFetchRequest(keysToFetch: Self.keys)
      try? store.enumerateContacts(with: request) { contact, _ in
        guard let name = Self.displayName(contact) else { return }
        for address in contact.emailAddresses {
          let key = (address.value as String).trimmingCharacters(in: .whitespaces).lowercased()
          if !key.isEmpty, addresses[key] == nil { addresses[key] = name }
        }
        for number in contact.phoneNumbers {
          let digits = Self.digits(number.value.stringValue)
          if !digits.isEmpty { numbers[Self.key(digits), default: []].append((digits, name)) }
        }
      }
      me = (try? store.unifiedMeContactWithKeys(toFetch: Self.keys)).flatMap(Self.displayName)
    }

    /// Messages keeps addresses as typed and numbers in international form ("+447700900123");
    /// Contacts has them however the user wrote them ("07700 900123").
    func name(for handle: String) -> String? {
      if handle.contains("@") {
        return addresses[handle.trimmingCharacters(in: .whitespaces).lowercased()]
      }
      // Business chats and the like have ids, not numbers.
      guard handle.allSatisfy({ "+0123456789 ()-.".contains($0) }) else { return nil }
      let digits = Self.digits(handle)
      guard !digits.isEmpty else { return nil }
      return (numbers[Self.key(digits)] ?? [])
        .compactMap { c in Self.sameNumber(digits, c.digits).map { (c.name, $0) } }
        .max { $0.1 < $1.1 }?.0
    }

    /// Only the digits that dial the number: "+44 (0) 20 7946 0000 x12" is 442079460000. The
    /// "(0)" is the trunk prefix, for callers at home; an extension or pause ends the number.
    static func digits(_ number: String) -> String {
      let number = number.replacingOccurrences(of: "(0)", with: "")
      let dialled = number.prefix { !$0.isLetter && $0 != ";" && $0 != "," }
      return String(dialled.filter { $0.isASCII && $0.isNumber })
    }

    static func key(_ digits: String) -> String { String(digits.suffix(7)) }

    /// Whether two numbers are one written two ways, and if so how surely: the more digits they
    /// share, the surer. The shorter must end the longer, once a trunk prefix ("07700…") or
    /// international prefix ("0044…") is dropped, and be at least seven digits: short codes only
    /// match exactly.
    ///
    /// Failing that, ten shared digits are enough, but less sure than any match above. That's a
    /// number saved under the wrong country code, like "+1" added to someone's number abroad. Nine
    /// aren't: numbers in different area codes share them ("212 555 1234", "312 555 1234").
    static func sameNumber(_ a: String, _ b: String) -> Int? {
      if a == b { return a.count }
      let (short, long) = a.count <= b.count ? (a, b) : (b, a)
      guard short.count >= 7 else { return nil }
      if long.hasSuffix(short) { return short.count }
      let local = short.drop { $0 == "0" }
      if local.count >= 7 && long.hasSuffix(local) { return local.count }
      let shared = zip(short.reversed(), long.reversed()).prefix { $0 == $1 }.count
      return shared >= 10 ? 1 : nil
    }

    private static var keys: [CNKeyDescriptor] {
      [
        CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        CNContactOrganizationNameKey as CNKeyDescriptor,
        CNContactPhoneNumbersKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
      ]
    }

    private static func displayName(_ contact: CNContact) -> String? {
      if let full = CNContactFormatter.string(from: contact, style: .fullName), !full.isEmpty {
        return full
      }
      return contact.organizationName.isEmpty ? nil : contact.organizationName
    }
  }
}
