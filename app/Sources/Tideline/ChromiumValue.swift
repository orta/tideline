import Foundation

/// Values Chromium keeps in IndexedDB, as Electron apps such as Slack write them: Blink's envelope
/// around V8's structured-clone format, usually Snappy-compressed.
enum ChromiumValue {
  struct Failure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }

  /// Decodes a blob file's bytes and returns the top-level object's properties named in `keys`;
  /// every other property is skipped without being built. Stops once all of `keys` are read.
  static func topLevel(_ file: [UInt8], keys: Set<String>) throws -> [String: Any] {
    var reader = V8Reader(try unwrap(file))
    return try reader.topLevel(keys: keys)
  }

  /// Blink's IndexedDB wrapper: 0xFF 0x11 then 0x02 for Snappy-compressed, or a plain value.
  static func unwrap(_ file: [UInt8]) throws -> [UInt8] {
    if file.count >= 3, file[0] == 0xFF, file[1] == 0x11 {
      guard file[2] == 0x02 else {
        throw Failure("unknown IndexedDB value wrapper \(file[2])")
      }
      return try Snappy.decompress(file, from: 3)
    }
    guard file.first == 0xFF else { throw Failure("not an IndexedDB value") }
    return file
  }
}

/// Snappy's raw block format, no framing.
enum Snappy {
  static func decompress(_ input: [UInt8], from start: Int = 0) throws -> [UInt8] {
    var i = start
    func byte() throws -> Int {
      guard i < input.count else { throw ChromiumValue.Failure("Snappy data ends early") }
      defer { i += 1 }
      return Int(input[i])
    }
    func little(_ n: Int) throws -> Int {
      var v = 0
      for k in 0..<n { v |= try byte() << (8 * k) }
      return v
    }
    var length = 0
    var shift = 0
    while true {
      let c = try byte()
      length |= (c & 0x7F) << shift
      shift += 7
      if c < 0x80 { break }
      guard shift < 35 else { throw ChromiumValue.Failure("bad Snappy length") }
    }
    guard length <= 1 << 30 else { throw ChromiumValue.Failure("Snappy value too large") }

    var out = [UInt8](repeating: 0, count: length)
    var o = 0
    try out.withUnsafeMutableBufferPointer { dst in
      while i < input.count {
        let tag = try byte()
        var len: Int
        var offset = 0
        switch tag & 3 {
        case 0:
          len = tag >> 2
          if len >= 60 { len = try little(len - 59) }
          len += 1
          guard i + len <= input.count, o + len <= length else {
            throw ChromiumValue.Failure("bad Snappy literal")
          }
          for k in 0..<len { dst[o + k] = input[i + k] }
          i += len
          o += len
          continue
        case 1:
          len = ((tag >> 2) & 7) + 4
          offset = ((tag >> 5) << 8) | (try byte())
        case 2:
          len = (tag >> 2) + 1
          offset = try little(2)
        default:
          len = (tag >> 2) + 1
          offset = try little(4)
        }
        guard offset > 0, offset <= o, o + len <= length else {
          throw ChromiumValue.Failure("bad Snappy copy")
        }
        // Byte by byte: a copy may overlap what it is writing.
        for k in 0..<len { dst[o + k] = dst[o - offset + k] }
        o += len
      }
    }
    guard o == length else { throw ChromiumValue.Failure("Snappy data is short") }
    return out
  }
}

/// V8's ValueSerializer format (v8/src/objects/value-serializer.cc), behind Blink's header.
/// Builds Foundation values: [String: Any], [Any], String, Double, Int, Bool and NSNull.
struct V8Reader {
  private let b: [UInt8]
  private var i = 0
  private var version = 0
  /// Objects by id, for back-references. Skipped objects are NSNull.
  private var objects: [Any] = []
  private var depth = 0

  init(_ bytes: [UInt8]) { b = bytes }

  private typealias Failure = ChromiumValue.Failure

  mutating func topLevel(keys: Set<String>) throws -> [String: Any] {
    try header()
    guard try tag() == UInt8(ascii: "o") else { throw Failure("the value isn't an object") }
    objects.append(NSNull())
    var out: [String: Any] = [:]
    while try peek() != UInt8(ascii: "{") {
      let key = try propertyKey()
      if keys.contains(key) {
        out[key] = try value(build: true)
        if out.count == keys.count { break }
      } else {
        _ = try value(build: false)
      }
    }
    return out
  }

  // MARK: - Bytes

  private mutating func header() throws {
    guard try byte() == 0xFF else { throw Failure("no Blink version") }
    let blink = try varint()
    // Blink 21 and later: a trailer offset (tag, u64 offset, u32 size) before V8's own header.
    if blink >= 21, try peek() == 0xFE { i += 13 }
    guard try byte() == 0xFF else { throw Failure("no V8 version") }
    version = try varint()
    guard version >= 13 else { throw Failure("V8 serializer version \(version) is too old") }
  }

  private mutating func byte() throws -> UInt8 {
    guard i < b.count else { throw Failure("value ends early") }
    defer { i += 1 }
    return b[i]
  }

  private func peek() throws -> UInt8 {
    var j = i
    while j < b.count, b[j] == 0 { j += 1 }  // padding
    guard j < b.count else { throw Failure("value ends early") }
    return b[j]
  }

  private mutating func tag() throws -> UInt8 {
    var t = try byte()
    while t == 0 { t = try byte() }  // padding before aligned strings
    return t
  }

  private mutating func varint() throws -> Int {
    var r = 0
    var shift = 0
    while true {
      let c = Int(try byte())
      r |= (c & 0x7F) << shift
      if c < 0x80 { return r }
      shift += 7
      guard shift < 64 else { throw Failure("bad varint") }
    }
  }

  private mutating func double() throws -> Double {
    guard i + 8 <= b.count else { throw Failure("value ends early") }
    var bits: UInt64 = 0
    for k in 0..<8 { bits |= UInt64(b[i + k]) << (8 * k) }
    i += 8
    return Double(bitPattern: bits)
  }

  private mutating func skip(_ n: Int) throws {
    guard n >= 0, i + n <= b.count else { throw Failure("value ends early") }
    i += n
  }

  private mutating func bytes(_ n: Int) throws -> ArraySlice<UInt8> {
    guard n >= 0, i + n <= b.count else { throw Failure("value ends early") }
    defer { i += n }
    return b[i..<(i + n)]
  }

  // MARK: - Values

  /// An object's property key: a string, or a number for index-like keys.
  private mutating func propertyKey() throws -> String {
    switch try value(build: true) {
    case let s as String: return s
    case let n as Int: return String(n)
    case let d as Double: return d == d.rounded() ? String(Int(d)) : String(d)
    default: throw Failure("unexpected property key")
    }
  }

  private mutating func newObject() -> Int {
    objects.append(NSNull())
    return objects.count - 1
  }

  /// Reads one value; with `build` false it only moves past it and returns nil.
  private mutating func value(build: Bool) throws -> Any? {
    depth += 1
    defer { depth -= 1 }
    guard depth < 256 else { throw Failure("value nests too deeply") }

    let t = try tag()
    switch t {
    case UInt8(ascii: "_"), UInt8(ascii: "0"), UInt8(ascii: "-"): return build ? NSNull() : nil
    case UInt8(ascii: "T"): return build ? true : nil
    case UInt8(ascii: "F"): return build ? false : nil
    case UInt8(ascii: "I"):
      let v = try varint()
      return build ? (v >> 1) ^ -(v & 1) : nil
    case UInt8(ascii: "U"):
      let v = try varint()
      return build ? v : nil
    case UInt8(ascii: "N"):
      let d = try double()
      return build ? d : nil
    case UInt8(ascii: "Z"):
      try skip(try varint() >> 1)
      return build ? NSNull() : nil
    case UInt8(ascii: "\""):  // Latin-1
      let s = try bytes(try varint())
      guard build else { return nil }
      if s.allSatisfy({ $0 < 0x80 }) { return String(decoding: s, as: UTF8.self) }
      return String(bytes: s, encoding: .isoLatin1) ?? ""
    case UInt8(ascii: "S"):
      let s = try bytes(try varint())
      return build ? String(decoding: s, as: UTF8.self) : nil
    case UInt8(ascii: "c"):  // UTF-16LE
      let s = try bytes(try varint())
      return build ? (String(bytes: s, encoding: .utf16LittleEndian) ?? "") : nil
    case UInt8(ascii: "^"):
      let id = try varint()
      guard id < objects.count else { throw Failure("reference to an unknown object") }
      return build ? objects[id] : nil
    case UInt8(ascii: "?"):
      _ = try varint()
      return try value(build: build)
    case UInt8(ascii: "D"):
      let id = newObject()
      let d = try double()
      if build { objects[id] = d }
      return build ? d : nil
    case UInt8(ascii: "y"), UInt8(ascii: "x"):
      _ = newObject()
      return build ? (t == UInt8(ascii: "y")) : nil
    case UInt8(ascii: "n"):
      _ = newObject()
      let d = try double()
      return build ? d : nil
    case UInt8(ascii: "z"):
      _ = newObject()
      try skip(try varint() >> 1)
      return build ? NSNull() : nil
    case UInt8(ascii: "s"):
      _ = newObject()
      return try value(build: build)
    case UInt8(ascii: "R"):
      _ = newObject()
      let pattern = try value(build: build)
      _ = try varint()
      return pattern
    case UInt8(ascii: "o"):
      let id = newObject()
      var out: [String: Any] = [:]
      while try peek() != UInt8(ascii: "{") {
        if build {
          let k = try propertyKey()
          out[k] = try value(build: true)
        } else {
          _ = try value(build: false)
          _ = try value(build: false)
        }
      }
      _ = try tag()
      _ = try varint()
      if build { objects[id] = out }
      return build ? out : nil
    case UInt8(ascii: "A"):
      let n = try varint()
      let id = newObject()
      var out: [Any] = []
      if build { out.reserveCapacity(min(n, 100_000)) }
      for _ in 0..<n {
        let v = try value(build: build)
        if build { out.append(v ?? NSNull()) }
      }
      while try peek() != UInt8(ascii: "$") {  // extra named properties: ignored
        _ = try value(build: false)
        _ = try value(build: false)
      }
      _ = try tag()
      _ = try varint()
      _ = try varint()
      if build { objects[id] = out }
      return build ? out : nil
    case UInt8(ascii: "a"):
      let n = try varint()
      let id = newObject()
      var props: [Int: Any] = [:]
      while try peek() != UInt8(ascii: "@") {
        let k = try value(build: true)
        let v = try value(build: build)
        if build, let index = k as? Int { props[index] = v ?? NSNull() }
      }
      _ = try tag()
      _ = try varint()
      _ = try varint()
      guard build else { return nil }
      let out: Any =
        n <= 100_000
        ? (0..<n).map { props[$0] ?? NSNull() } as [Any]
        : Dictionary(uniqueKeysWithValues: props.map { (String($0.key), $0.value) })
      objects[id] = out
      return out
    case UInt8(ascii: ";"):
      let id = newObject()
      var out: [String: Any] = [:]
      while try peek() != UInt8(ascii: ":") {
        let k = try value(build: build)
        let v = try value(build: build)
        if build, let k { out["\(k)"] = v ?? NSNull() }
      }
      _ = try tag()
      _ = try varint()
      if build { objects[id] = out }
      return build ? out : nil
    case UInt8(ascii: "'"):
      let id = newObject()
      var out: [Any] = []
      while try peek() != UInt8(ascii: ",") {
        let v = try value(build: build)
        if build { out.append(v ?? NSNull()) }
      }
      _ = try tag()
      _ = try varint()
      if build { objects[id] = out }
      return build ? out : nil
    case UInt8(ascii: "B"):
      _ = newObject()
      try skip(try varint())
      try arrayBufferView()
      return build ? NSNull() : nil
    case UInt8(ascii: "~"):
      _ = newObject()
      let length = try varint()
      _ = try varint()
      try skip(length)
      try arrayBufferView()
      return build ? NSNull() : nil
    case UInt8(ascii: "r"):
      _ = newObject()
      try error()
      return build ? NSNull() : nil
    default:
      throw Failure("unsupported V8 tag 0x\(String(t, radix: 16)) at \(i - 1)")
    }
  }

  /// A typed array or DataView may follow its buffer.
  private mutating func arrayBufferView() throws {
    guard i < b.count, b[i] == UInt8(ascii: "V") else { return }
    i += 1
    _ = try byte()  // subtag
    _ = try varint()  // offset
    _ = try varint()  // length
    if version >= 14 { _ = try varint() }  // flags
    _ = newObject()
  }

  private mutating func error() throws {
    while true {
      let t = try byte()
      switch t {
      case UInt8(ascii: "."): return
      case UInt8(ascii: "E"), UInt8(ascii: "F"), UInt8(ascii: "R"), UInt8(ascii: "S"),
        UInt8(ascii: "T"), UInt8(ascii: "U"):
        continue
      case UInt8(ascii: "m"), UInt8(ascii: "s"), UInt8(ascii: "c"):
        _ = try value(build: false)
      default:
        throw Failure("unsupported error tag 0x\(String(t, radix: 16))")
      }
    }
  }
}
