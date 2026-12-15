import Foundation
import SQLCipher

/// A read-only connection to another app's SQLite database (Signal's, Messages'), used only inside
/// its reader's lock. SQLCipher's SQLite opens plain databases too: without a key it never
/// decrypts.
final class ReadOnlySQLite {
  private var db: OpaquePointer?
  /// "Signal's database", for errors.
  private let name: String

  init(path: String, name: String, hexKey: String? = nil) throws {
    self.name = name
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
      let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
      sqlite3_close(db)
      throw RPCError("Couldn't open \(name): \(message)")
    }
    sqlite3_busy_timeout(db, 3000)
    // hexKey is checked by the caller to be 64 hex digits, so it's safe inside the pragma.
    if let hexKey { try exec("PRAGMA key = \"x'\(hexKey)'\"") }
  }

  deinit { sqlite3_close(db) }

  func exec(_ sql: String) throws {
    var err: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
      let message = err.map { String(cString: $0) } ?? "unknown error"
      sqlite3_free(err)
      throw RPCError("\(name): \(message)")
    }
  }

  func columns(_ table: String) throws -> Set<String> {
    Set(try rows("PRAGMA table_info(\(table))").compactMap { $0["name"] as? String })
  }

  /// Rows as dictionaries. Blobs are left out unless asked for, as `Data`: a row with one can't
  /// be turned into JSON.
  func rows(_ sql: String, _ args: [Any] = [], blobs: Bool = false) throws -> [[String: Any]] {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
      throw RPCError("\(name): \(String(cString: sqlite3_errmsg(db)))")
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
        throw RPCError("\(name): \(String(cString: sqlite3_errmsg(db)))")
      }
      var row: [String: Any] = [:]
      for c in 0..<sqlite3_column_count(stmt) {
        let name = String(cString: sqlite3_column_name(stmt, c))
        switch sqlite3_column_type(stmt, c) {
        case SQLITE_INTEGER: row[name] = sqlite3_column_int64(stmt, c)
        case SQLITE_FLOAT: row[name] = sqlite3_column_double(stmt, c)
        case SQLITE_TEXT:
          if let text = sqlite3_column_text(stmt, c) { row[name] = String(cString: text) }
        case SQLITE_BLOB where blobs:
          let count = Int(sqlite3_column_bytes(stmt, c))
          if let bytes = sqlite3_column_blob(stmt, c), count > 0 {
            row[name] = Data(bytes: bytes, count: count)
          }
        default: break
        }
      }
      out.append(row)
    }
    return out
  }
}
