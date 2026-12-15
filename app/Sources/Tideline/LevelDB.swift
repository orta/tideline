import Foundation

/// A small read-only LevelDB reader, for the odd key Tideline needs from an Electron app's Local
/// Storage. It reads the write-ahead logs and the tables, and keeps the newest live value of each
/// key asked for. Every other value is skipped without being copied: Local Storage also holds the
/// app's login token.
enum LevelDB {
  static func values(in folder: URL, keys wanted: Set<[UInt8]>) -> [[UInt8]: [UInt8]] {
    var newest: [[UInt8]: (sequence: UInt64, value: [UInt8]?)] = [:]
    let note: Note = { key, sequence, value in
      guard wanted.contains(key) else { return }
      if let have = newest[key], have.sequence >= sequence { return }
      newest[key] = (sequence, value.map { Array($0) })
    }
    let files =
      (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    for file in files {
      let ext = file.pathExtension
      guard ext == "log" || ext == "ldb" || ext == "sst", let data = try? Data(contentsOf: file) else {
        continue
      }
      let bytes = [UInt8](data)
      if ext == "log" { readLog(bytes, note) } else { try? readTable(bytes, note) }
    }
    return newest.compactMapValues(\.value)
  }

  /// Key, sequence number, and the value (nil for a deletion).
  private typealias Note = ([UInt8], UInt64, ArraySlice<UInt8>?) -> Void

  /// A log is 32 KiB blocks of records, each a whole write batch or a fragment of one.
  private static func readLog(_ b: [UInt8], _ note: Note) {
    let block = 32 * 1024
    var i = 0
    var record: [UInt8] = []
    while i + 7 <= b.count {
      let left = block - i % block
      if left < 7 {
        i += left
        continue
      }
      let length = Int(b[i + 4]) | Int(b[i + 5]) << 8
      let type = b[i + 6]
      i += 7
      if type == 0, length == 0 {
        i += left - 7
        continue
      }
      guard i + length <= b.count else { break }
      switch type {
      case 1:  // a whole batch
        readBatch(Array(b[i..<i + length]), note)
        record.removeAll()
      case 2:  // first fragment
        record = Array(b[i..<i + length])
      case 3:  // middle
        record += b[i..<i + length]
      case 4:  // last
        record += b[i..<i + length]
        readBatch(record, note)
        record.removeAll()
      default:
        record.removeAll()
      }
      i += length
    }
  }

  private static func readBatch(_ r: [UInt8], _ note: Note) {
    guard r.count >= 12 else { return }
    let sequence = Bytes.u64(r, 0)
    let count = Int(Bytes.u32(r, 8))
    var i = 12
    for n in 0..<count {
      guard i < r.count else { return }
      let tag = r[i]
      i += 1
      guard let keyLength = Bytes.varint(r, &i), i + keyLength <= r.count else { return }
      let key = Array(r[i..<i + keyLength])
      i += keyLength
      if tag == 1 {
        guard let valueLength = Bytes.varint(r, &i), i + valueLength <= r.count else { return }
        note(key, sequence + UInt64(n), r[i..<i + valueLength])
        i += valueLength
      } else {
        note(key, sequence + UInt64(n), nil)
      }
    }
  }

  /// A table: a footer pointing at an index block, whose entries point at data blocks. Keys in
  /// tables carry the sequence number and type in their last 8 bytes.
  private static func readTable(_ d: [UInt8], _ note: Note) throws {
    guard d.count >= 48 else { return }
    var i = d.count - 48
    _ = Bytes.varint(d, &i)
    _ = Bytes.varint(d, &i)
    guard let indexOffset = Bytes.varint(d, &i), let indexSize = Bytes.varint(d, &i) else { return }
    let index = try block(d, indexOffset, indexSize)
    for (_, handle) in entries(index) {
      var j = handle.lowerBound
      guard let offset = Bytes.varint(index, &j), let size = Bytes.varint(index, &j) else { continue }
      let data = try block(d, offset, size)
      for (key, value) in entries(data) where key.count >= 8 {
        let tag = Bytes.u64(key, key.count - 8)
        note(Array(key.dropLast(8)), tag >> 8, tag & 0xFF == 1 ? data[value] : nil)
      }
    }
  }

  private static func block(_ d: [UInt8], _ offset: Int, _ size: Int) throws -> [UInt8] {
    guard offset >= 0, size >= 0, offset + size < d.count else {
      throw ChromiumValue.Failure("LevelDB block out of range")
    }
    let raw = Array(d[offset..<offset + size])
    return d[offset + size] == 1 ? try Snappy.decompress(raw) : raw
  }

  /// A block's entries: keys share prefixes with the one before, and a restart table ends it.
  private static func entries(_ blk: [UInt8]) -> [(key: [UInt8], value: Range<Int>)] {
    guard blk.count >= 4 else { return [] }
    let end = blk.count - 4 - 4 * Int(Bytes.u32(blk, blk.count - 4))
    guard end >= 0 else { return [] }
    var out: [(key: [UInt8], value: Range<Int>)] = []
    var key: [UInt8] = []
    var i = 0
    while i < end {
      guard let shared = Bytes.varint(blk, &i), let unshared = Bytes.varint(blk, &i),
        let valueLength = Bytes.varint(blk, &i), shared <= key.count,
        i + unshared + valueLength <= end
      else { break }
      key = Array(key[0..<shared]) + blk[i..<i + unshared]
      i += unshared
      out.append((key, i..<i + valueLength))
      i += valueLength
    }
    return out
  }
}
