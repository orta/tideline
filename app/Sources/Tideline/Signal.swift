import CommonCrypto
import Foundation
import SQLCipher
import Security

/// Signal Desktop on this Mac: where its database is, and which chats the user lets Tideline read.
enum SignalDesktop {
  static let capability = "signal.messages"

  static var folder: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Signal", isDirectory: true)
  }
  static var databaseURL: URL { folder.appendingPathComponent("sql/db.sqlite") }
  static var configURL: URL { folder.appendingPathComponent("config.json") }

  static var isInstalled: Bool {
    let fm = FileManager.default
    return fm.fileExists(atPath: databaseURL.path) && fm.fileExists(atPath: configURL.path)
  }

  private static let chatsKey = "signalChats"
  private static let priorityKey = "signalPriorityChats"

  /// The conversations the user chose in Settings. The bridge returns messages from these only,
  /// whatever a current asks for.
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
struct SignalChat: Identifiable, Hashable, Sendable {
  let id: String
  let name: String
  let isGroup: Bool
  let isNoteToSelf: Bool
  let activeAt: Date?
}

/// Reads Signal Desktop's message history, read-only.
///
/// The database is SQLCipher. Its key is in Signal's config.json, encrypted with a password Signal
/// keeps in the login Keychain ("Signal Safe Storage", Electron's safeStorage). Reading that item
/// makes macOS ask the user. The key stays in this process's memory and is never written anywhere.
///
/// What crosses the bridge is a projection, not raw rows: Signal's JSON also holds attachment and
/// profile keys, which no current needs.
final class SignalReader: @unchecked Sendable {
  static let shared = SignalReader()

  /// Serializes database work and guards the cached key.
  private let lock = NSLock()
  private var hexKey: String?

  // MARK: - What Settings and the bridge ask for

  /// The most recently active chats, for choosing in Settings.
  func recentChats(limit: Int = 60) throws -> [SignalChat] {
    try withDatabase { db in
      let me = try Self.selfIdentity(db)
      let rows = try db.rows(
        "SELECT * FROM conversations WHERE active_at IS NOT NULL ORDER BY active_at DESC LIMIT ?",
        [limit])
      return rows.compactMap { row -> SignalChat? in
        guard let id = row["id"] as? String else { return nil }
        let json = Self.json(row["json"])
        let serviceId = Self.string(row["serviceId"] ?? json["serviceId"] ?? row["uuid"])
        let isMe = serviceId != nil && serviceId == me.serviceId
        return SignalChat(
          id: id,
          name: isMe ? "Note to Self" : Self.chatName(row, json),
          isGroup: (row["type"] as? String ?? json["type"] as? String) == "group",
          isNoteToSelf: isMe,
          activeAt: Self.int(row["active_at"]).map { Date(timeIntervalSince1970: Double($0) / 1000) })
      }
    }
  }

  /// New messages after `afterRowid`, sent at or after `sinceMs`, from the chosen chats, or from
  /// those of `chats` that are chosen: a current can narrow the choice, never widen it. With no
  /// chats chosen it answers without opening the database, so polling never prompts for the key.
  func messages(_ args: [String: Any]) throws -> [String: Any] {
    let chosen = SignalDesktop.chosenChats
    guard !chosen.isEmpty else {
      return ["messages": [Any](), "chats": [Any](), "people": [Any](), "chosen": [String]()]
    }
    let chats = (args["chats"] as? [String]).map { asked in chosen.filter(asked.contains) } ?? chosen
    let priority = Set(SignalDesktop.priorityChats)
    guard !chats.isEmpty else {
      return ["messages": [Any](), "chats": [Any](), "people": [Any](), "chosen": chosen]
    }
    let after = Self.int(args["afterRowid"]) ?? 0
    let since = Self.int(args["sinceMs"]) ?? 0
    let limit = min(max(Self.int(args["limit"]) ?? 200, 1), 500)

    return try withDatabase { db in
      // One snapshot for everything below, while Signal keeps writing.
      try db.exec("BEGIN")
      defer { try? db.exec("COMMIT") }

      let marks = Array(repeating: "?", count: chats.count).joined(separator: ",")
      let rows = try db.rows(
        """
        SELECT rowid AS _rowid, * FROM messages
        WHERE rowid > ? AND sent_at >= ? AND conversationId IN (\(marks))
        ORDER BY rowid LIMIT ?
        """, [after, since] + chats + [limit])
      let maxRowid = Self.int(try db.rows("SELECT max(rowid) AS m FROM messages").first?["m"]) ?? 0
      let messages = rows.map(Self.project)

      let me = try Self.selfIdentity(db)
      let chatRows = try db.rows("SELECT * FROM conversations WHERE id IN (\(marks))", chats)

      // Names for whoever sent or was mentioned in these messages.
      var ids = Set<String>()
      for m in messages {
        if let s = m["sender"] as? String { ids.insert(s) }
        for r in m["bodyRanges"] as? [[String: Any]] ?? [] {
          if let s = r["mention"] as? String { ids.insert(s) }
        }
      }
      let column = try db.columns("conversations").contains("serviceId") ? "serviceId" : "uuid"
      let idList = Array(ids)
      let people: [[String: Any]] =
        idList.isEmpty
        ? []
        : try db.rows(
          "SELECT * FROM conversations WHERE \(column) IN (\(Array(repeating: "?", count: idList.count).joined(separator: ",")))",
          idList)

      return [
        "messages": messages,
        "chats": chatRows.map { row -> [String: Any] in
          var chat = Self.projectChat(row, me: me)
          if let id = row["id"] as? String, priority.contains(id) { chat["priority"] = true }
          return chat
        },
        "people": people.map { Self.projectChat($0, me: me) },
        "self": [
          "serviceId": me.serviceId.map { $0 as Any } ?? NSNull(),
          "name": me.name.map { $0 as Any } ?? NSNull(),
        ],
        "maxRowid": maxRowid,
        "chosen": chosen,
      ]
    }
  }

  /// For `Tideline --signal-check`: the database's shape, with no message text, names or numbers.
  func describe() throws -> [String: Any] {
    try withDatabase { db in
      var out: [String: Any] = [:]
      out["cipherVersion"] = try db.rows("PRAGMA cipher_version").first?.values.first
      out["tables"] = try db.rows("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
        .compactMap { $0["name"] as? String }
      for table in ["messages", "conversations", "items"] {
        out["\(table).columns"] = try db.rows("PRAGMA table_info(\(table))").map {
          "\($0["name"] ?? "?") \($0["type"] ?? "")"
        }
      }
      out["messages.indexes"] = try db.rows(
        "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'messages'"
      ).compactMap { $0["name"] as? String }
      out["messages.count"] = try db.rows("SELECT count(*) AS n FROM messages").first?["n"]
      out["messages.maxRowid"] = try db.rows("SELECT max(rowid) AS m FROM messages").first?["m"]
      out["messages.types"] = try db.rows(
        "SELECT type, count(*) AS n FROM messages GROUP BY type ORDER BY n DESC"
      ).map { "\($0["type"] ?? "null"): \($0["n"] ?? 0)" }
      out["conversations.types"] = try db.rows(
        "SELECT type, count(*) AS n FROM conversations GROUP BY type"
      ).map { "\($0["type"] ?? "null"): \($0["n"] ?? 0)" }
      out["items.ids"] = try db.rows("SELECT id FROM items ORDER BY id").compactMap {
        $0["id"] as? String
      }

      // Key names only, from the newest messages and all conversations.
      var messageKeys: [String: Int] = [:]
      var rangeKeys = Set<String>()
      var quoteKeys = Set<String>()
      var styles: [String: Int] = [:]
      for row in try db.rows("SELECT json FROM messages ORDER BY rowid DESC LIMIT 2000") {
        let json = Self.json(row["json"])
        for k in json.keys { messageKeys[k, default: 0] += 1 }
        for r in json["bodyRanges"] as? [[String: Any]] ?? [] {
          rangeKeys.formUnion(r.keys)
          if let s = r["style"] { styles["\(s)", default: 0] += 1 }
        }
        if let q = json["quote"] as? [String: Any] { quoteKeys.formUnion(q.keys) }
      }
      out["messages.json.keys"] = messageKeys.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
      out["messages.json.bodyRanges.keys"] = rangeKeys.sorted()
      out["messages.json.bodyRanges.styles"] = styles
      out["messages.json.quote.keys"] = quoteKeys.sorted()
      var conversationKeys = Set<String>()
      for row in try db.rows("SELECT json FROM conversations") {
        conversationKeys.formUnion(Self.json(row["json"]).keys)
      }
      out["conversations.json.keys"] = conversationKeys.sorted()
      let me = try Self.selfIdentity(db)
      out["self.found"] = me.serviceId != nil
      out["self.hasName"] = me.name != nil
      // An opaque id, so a test can choose the user's own notes without reading any names.
      if let aci = me.serviceId {
        out["noteToSelf.id"] = try db.rows(
          "SELECT id FROM conversations WHERE serviceId = ?", [aci]
        ).first?["id"]
      }
      return out
    }
  }

  // MARK: - Projections

  /// Only what a current needs from a message. Signal's names stay, so the TypeScript side reads
  /// like Signal's own code.
  private static func project(_ row: [String: Any]) -> [String: Any] {
    let json = Self.json(row["json"])
    var out: [String: Any] = [:]
    out["rowid"] = row["_rowid"]
    out["id"] = row["id"] ?? json["id"]
    out["conversationId"] = row["conversationId"] ?? json["conversationId"]
    out["type"] = row["type"] ?? json["type"]
    out["sentAt"] = row["sent_at"] ?? json["sent_at"]
    out["sender"] = string(row["sourceServiceId"] ?? json["sourceServiceId"] ?? row["sourceUuid"])
    out["body"] = string(row["body"] ?? json["body"])
    out["bodyRanges"] = (json["bodyRanges"] as? [[String: Any]] ?? []).map { r -> [String: Any] in
      var range: [String: Any] = [:]
      range["start"] = r["start"]
      range["length"] = r["length"]
      range["style"] = r["style"]
      range["mention"] = string(r["mentionAci"] ?? r["mentionUuid"])
      return range
    }
    if let quote = json["quote"] as? [String: Any] {
      out["quoteAuthor"] = string(quote["authorAci"] ?? quote["authorUuid"])
    }
    // Signal 7.x keeps attachments in their own table; the row only says whether there are any.
    out["attachments"] = (json["attachments"] as? [Any])?.count ?? (bool(row["hasAttachments"]) ? 1 : 0)
    out["mentionsMe"] = bool(row["mentionsMe"])
    out["expireTimer"] = int(json["expireTimer"] ?? row["expireTimer"]) ?? 0
    out["isViewOnce"] = bool(json["isViewOnce"]) || bool(row["isViewOnce"])
    // Stories, and replies to them.
    out["isStory"] = (out["type"] as? String) == "story" || string(row["storyId"]) != nil
    out["deleted"] = bool(json["deletedForEveryone"]) || bool(json["isErased"])
    return out
  }

  private static func projectChat(_ row: [String: Any], me: (serviceId: String?, name: String?))
    -> [String: Any]
  {
    let json = Self.json(row["json"])
    let serviceId = string(row["serviceId"] ?? json["serviceId"] ?? row["uuid"])
    let isMe = serviceId != nil && serviceId == me.serviceId
    var out: [String: Any] = [
      "id": row["id"] ?? "",
      "type": isMe ? "note_to_self" : (string(row["type"] ?? json["type"]) ?? "private"),
      "name": isMe ? "Note to Self" : chatName(row, json),
    ]
    out["serviceId"] = serviceId
    return out
  }

  /// The name Signal would show. Never a phone number: those don't go to the tide.
  private static func chatName(_ row: [String: Any], _ json: [String: Any]) -> String {
    func join(_ a: Any?, _ b: Any?) -> String? {
      let parts = [string(a), string(b)].compactMap { $0 }.filter { !$0.isEmpty }
      return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
    let candidates: [String?] = [
      join(json["nicknameGivenName"], json["nicknameFamilyName"]),
      string(row["name"] ?? json["name"]),
      join(json["systemGivenName"], json["systemFamilyName"]),
      string(row["profileFullName"]),
      join(row["profileName"] ?? json["profileName"], row["profileFamilyName"] ?? json["profileFamilyName"]),
      string(json["username"]),
    ]
    return candidates.compactMap { $0 }.first { !$0.isEmpty } ?? "Unknown"
  }

  /// The user's own ACI and profile name, from Signal's items table.
  private static func selfIdentity(_ db: SignalDatabase) throws -> (serviceId: String?, name: String?) {
    let rows = try db.rows("SELECT json FROM items WHERE id = 'uuid_id'")
    // "<aci>.<device id>"
    let value = string(json(rows.first?["json"])["value"])
    guard let aci = value?.split(separator: ".").first.map(String.init) else { return (nil, nil) }
    let column = try db.columns("conversations").contains("serviceId") ? "serviceId" : "uuid"
    let me = try db.rows("SELECT * FROM conversations WHERE \(column) = ?", [aci]).first
    return (aci, me.map { chatName($0, json($0["json"])) })
  }

  // MARK: - Opening the database

  private func withDatabase<T>(_ body: (SignalDatabase) throws -> T) throws -> T {
    lock.lock()
    defer { lock.unlock() }
    guard SignalDesktop.isInstalled else { throw RPCError("Signal Desktop isn't installed") }
    let db = try SignalDatabase(path: SignalDesktop.databaseURL.path, hexKey: try key())
    return try body(db)
  }

  /// Signal's database key: decrypted once per launch, then kept in memory.
  private func key() throws -> String {
    if let hexKey { return hexKey }
    let data = try Data(contentsOf: SignalDesktop.configURL)
    let config = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    let key: String
    if let plain = config["key"] as? String {
      key = plain  // Signal before mid-2024 kept it in the clear
    } else if let encrypted = config["encryptedKey"] as? String {
      key = try Self.decrypt(encrypted, password: try Self.keychainPassword())
    } else {
      throw RPCError("Signal's config.json has no database key")
    }
    guard key.count == 64, key.allSatisfy(\.isHexDigit) else {
      throw RPCError("Signal's database key isn't in the format Tideline expects")
    }
    hexKey = key
    return key
  }

  private static func keychainPassword() throws -> Data {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "Signal Safe Storage",
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var out: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &out)
    switch status {
    case errSecSuccess:
      guard let data = out as? Data else { throw RPCError("Signal's Keychain item is empty") }
      return data
    case errSecItemNotFound:
      throw RPCError("Signal's key isn't in your Keychain. Open Signal once, then try again.")
    case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
      throw RPCError("Tideline wasn't allowed to read Signal's key from the Keychain")
    default:
      throw RPCError("Couldn't read Signal's key from the Keychain (\(status))")
    }
  }

  /// Electron safeStorage on macOS (Chromium's OSCrypt): "v10", then AES-128-CBC with a key from
  /// PBKDF2-SHA1(Keychain password, "saltysalt", 1003 rounds) and an IV of sixteen spaces.
  static func decrypt(_ hex: String, password: Data) throws -> String {
    guard let blob = Data(hexString: hex), blob.starts(with: Array("v10".utf8)) else {
      throw RPCError("Signal's encrypted key isn't in a format Tideline knows")
    }
    let ciphertext = blob.dropFirst(3)
    var derived = [UInt8](repeating: 0, count: kCCKeySizeAES128)
    let salt = Array("saltysalt".utf8)
    let derivation = password.withUnsafeBytes { pw in
      CCKeyDerivationPBKDF(
        CCPBKDFAlgorithm(kCCPBKDF2), pw.bindMemory(to: CChar.self).baseAddress, pw.count,
        salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
        &derived, derived.count)
    }
    guard derivation == kCCSuccess else { throw RPCError("Couldn't derive Signal's key") }

    let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
    var plain = [UInt8](repeating: 0, count: ciphertext.count + kCCBlockSizeAES128)
    var moved = 0
    let status = ciphertext.withUnsafeBytes { input in
      CCCrypt(
        CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
        derived, derived.count, iv, input.baseAddress, input.count, &plain, plain.count, &moved)
    }
    guard status == kCCSuccess, let key = String(bytes: plain[0..<moved], encoding: .utf8) else {
      throw RPCError("Couldn't decrypt Signal's key")
    }
    return key
  }

  // MARK: - Loose JSON helpers

  static func json(_ value: Any?) -> [String: Any] {
    guard let s = value as? String, let data = s.data(using: .utf8) else { return [:] }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
  }

  static func string(_ value: Any?) -> String? {
    guard let s = value as? String, !s.isEmpty else { return nil }
    return s
  }

  static func int(_ value: Any?) -> Int64? {
    switch value {
    case let n as Int64: return n
    case let n as Int: return Int64(n)
    case let n as NSNumber: return n.int64Value
    case let n as Double: return Int64(n)
    default: return nil
    }
  }

  static func bool(_ value: Any?) -> Bool {
    switch value {
    case let b as Bool: return b
    case let n as NSNumber: return n.boolValue
    case let n as Int64: return n != 0
    default: return false
    }
  }
}

/// A read-only SQLCipher connection, used only inside SignalReader's lock.
final class SignalDatabase {
  private var db: OpaquePointer?

  init(path: String, hexKey: String) throws {
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
      let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
      sqlite3_close(db)
      throw RPCError("Couldn't open Signal's database: \(message)")
    }
    sqlite3_busy_timeout(db, 3000)
    // hexKey is checked to be 64 hex digits, so it's safe inside the pragma.
    try exec("PRAGMA key = \"x'\(hexKey)'\"")
    // A wrong key only shows up on the first read.
    do {
      _ = try rows("SELECT count(*) FROM sqlite_master")
    } catch {
      throw RPCError("Couldn't unlock Signal's database. Has Signal changed how it stores its key?")
    }
  }

  deinit { sqlite3_close(db) }

  func exec(_ sql: String) throws {
    var err: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
      let message = err.map { String(cString: $0) } ?? "unknown error"
      sqlite3_free(err)
      throw RPCError("Signal database: \(message)")
    }
  }

  func columns(_ table: String) throws -> Set<String> {
    Set(try rows("PRAGMA table_info(\(table))").compactMap { $0["name"] as? String })
  }

  /// Rows as dictionaries. Blobs are left out: nothing Tideline reads is stored as one.
  func rows(_ sql: String, _ args: [Any] = []) throws -> [[String: Any]] {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
      throw RPCError("Signal database: \(String(cString: sqlite3_errmsg(db)))")
    }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (i, arg) in args.enumerated() {
      let index = Int32(i + 1)
      switch arg {
      case let s as String: sqlite3_bind_text(stmt, index, s, -1, transient)
      case let n as Int64: sqlite3_bind_int64(stmt, index, n)
      case let n as Int: sqlite3_bind_int64(stmt, index, Int64(n))
      default: sqlite3_bind_null(stmt, index)
      }
    }
    var out: [[String: Any]] = []
    while true {
      let step = sqlite3_step(stmt)
      if step == SQLITE_DONE { break }
      guard step == SQLITE_ROW else {
        throw RPCError("Signal database: \(String(cString: sqlite3_errmsg(db)))")
      }
      var row: [String: Any] = [:]
      for c in 0..<sqlite3_column_count(stmt) {
        let name = String(cString: sqlite3_column_name(stmt, c))
        switch sqlite3_column_type(stmt, c) {
        case SQLITE_INTEGER: row[name] = sqlite3_column_int64(stmt, c)
        case SQLITE_FLOAT: row[name] = sqlite3_column_double(stmt, c)
        case SQLITE_TEXT:
          if let text = sqlite3_column_text(stmt, c) { row[name] = String(cString: text) }
        default: break
        }
      }
      out.append(row)
    }
    return out
  }
}

extension Data {
  init?(hexString: String) {
    guard hexString.count % 2 == 0 else { return nil }
    var bytes = [UInt8]()
    bytes.reserveCapacity(hexString.count / 2)
    var index = hexString.startIndex
    while index < hexString.endIndex {
      let next = hexString.index(index, offsetBy: 2)
      guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
      bytes.append(byte)
      index = next
    }
    self.init(bytes)
  }
}
