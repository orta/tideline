import Compression
import Foundation

/// Chromium's HTTP disk cache, as Electron apps such as Discord keep it ("simple" backend): one
/// file per response, named `<hash>_0`. A file holds a header, the request's key (its URL), the
/// response body as it came off the wire, and the response headers at the end.
enum ChromiumCache {
  struct Entry {
    let url: String
    /// "HTTP/1.1 200" and the like.
    let status: String?
    /// Lowercased names.
    let headers: [String: String]
    /// The body, decompressed.
    let body: [UInt8]

    var ok: Bool { status?.split(separator: " ").dropFirst().first == "200" }
  }

  private static let initialMagic: UInt64 = 0xFCFB_6D1B_A772_5C30
  private static let finalMagic: UInt64 = 0xF4FA_6F45_970D_41D8
  /// u64 magic, u32 version, u32 key length, u32 key hash, padding.
  private static let headerSize = 24
  /// u64 magic, u32 flags, u32 crc, u32 stream size, padding.
  private static let eofSize = 24
  private static let hasKeySHA256: UInt32 = 2

  /// The key an entry caches, from the file's first bytes only, so a large image costs no more to
  /// skip than a small one. Keys look like "1/0/https://…", sometimes with a network isolation key
  /// before the URL; this returns the URL. With `containing`, a key without those bytes is nil
  /// before any string is made: a cache holds a hundred thousand entries, nearly all images.
  /// `name` is relative to the directory `dir` (an open descriptor).
  static func url(in dir: Int32, name: String, containing needle: [UInt8]? = nil) -> String? {
    let fd = openat(dir, name, O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var bytes = [UInt8](repeating: 0, count: 1024)
    let n = read(fd, &bytes, bytes.count)
    guard n >= headerSize, Bytes.u64(bytes, 0) == initialMagic else { return nil }
    let length = Int(Bytes.u32(bytes, 12))
    guard length > 0, length < 64 * 1024 else { return nil }
    if headerSize + length > n {
      bytes = [UInt8](repeating: 0, count: headerSize + length)
      guard pread(fd, &bytes, bytes.count, 0) == bytes.count else { return nil }
    }
    let key = bytes[headerSize..<headerSize + length]
    if let needle, !contains(key, needle) { return nil }
    return url(fromKey: key)
  }

  private static func contains(_ hay: ArraySlice<UInt8>, _ needle: [UInt8]) -> Bool {
    hay.withUnsafeBytes { h in
      needle.withUnsafeBytes { n in
        memmem(h.baseAddress, h.count, n.baseAddress, n.count) != nil
      }
    }
  }

  private static func url(fromKey key: ArraySlice<UInt8>) -> String? {
    guard let text = String(bytes: key, encoding: .utf8) else { return nil }
    let last = text.split(separator: " ").last.map(String.init) ?? text
    guard let start = last.range(of: "https://") ?? last.range(of: "http://") else { return nil }
    return String(last[start.lowerBound...])
  }

  /// A whole entry, body decoded. Nil when the file isn't an entry or its body can't be decoded.
  static func entry(_ file: URL) -> Entry? {
    guard let data = try? Data(contentsOf: file) else { return nil }
    let b = [UInt8](data)
    guard b.count >= headerSize + 2 * eofSize, Bytes.u64(b, 0) == initialMagic else { return nil }
    let keyLength = Int(Bytes.u32(b, 12))
    let keyEnd = headerSize + keyLength
    guard keyLength > 0, keyEnd <= b.count, let url = url(fromKey: b[headerSize..<keyEnd]) else {
      return nil
    }

    // Stream 0 (the headers) is last, sized by the final EOF record; stream 1 (the body) runs from
    // the key to the EOF record before stream 0.
    let finalEOF = b.count - eofSize
    guard Bytes.u64(b, finalEOF) == finalMagic else { return nil }
    let flags = Bytes.u32(b, finalEOF + 8)
    let headersSize = Int(Bytes.u32(b, finalEOF + 16))
    let headersEnd = finalEOF - (flags & hasKeySHA256 != 0 ? 32 : 0)
    let headersStart = headersEnd - headersSize
    let bodyEOF = headersStart - eofSize
    guard headersSize >= 0, bodyEOF >= keyEnd, Bytes.u64(b, bodyEOF) == finalMagic else { return nil }

    // The headers are inside a pickle, as one block with a NUL after each line.
    var status: String?
    var headers: [String: String] = [:]
    for line in b[headersStart..<headersEnd].split(separator: 0) {
      guard let text = String(bytes: line, encoding: .isoLatin1) else { continue }
      if text.hasPrefix("HTTP/") {
        status = text
      } else if let colon = text.firstIndex(of: ":"), text.count < 1000 {
        let name = text[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        headers[name] = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      }
    }
    guard let body = decode(Array(b[keyEnd..<bodyEOF]), encoding: headers["content-encoding"])
    else { return nil }
    return Entry(url: url, status: status, headers: headers, body: body)
  }

  /// A body as the server encoded it. zstd isn't something macOS can decode, so that's nil.
  static func decode(_ body: [UInt8], encoding: String?) -> [UInt8]? {
    switch encoding?.lowercased() {
    case nil, "", "identity": return body
    case "gzip": return gzipStart(body).flatMap { inflate(Array(body[$0...]), COMPRESSION_ZLIB) }
    case "deflate": return body.count > 2 ? inflate(Array(body.dropFirst(2)), COMPRESSION_ZLIB) : nil
    case "br": return inflate(body, COMPRESSION_BROTLI)
    default: return nil
    }
  }

  /// Where a gzip member's deflate data starts, past its header and optional fields.
  private static func gzipStart(_ b: [UInt8]) -> Int? {
    guard b.count > 18, b[0] == 0x1F, b[1] == 0x8B, b[2] == 8 else { return nil }
    let flags = b[3]
    var i = 10
    if flags & 4 != 0 {
      guard i + 2 <= b.count else { return nil }
      i += 2 + (Int(b[i]) | Int(b[i + 1]) << 8)
    }
    for bit: UInt8 in [8, 16] where flags & bit != 0 {
      while i < b.count, b[i] != 0 { i += 1 }
      i += 1
    }
    if flags & 2 != 0 { i += 2 }
    return i < b.count ? i : nil
  }

  /// Decodes a raw deflate (COMPRESSION_ZLIB) or brotli stream. Stops at the end of the stream, so
  /// a gzip trailer after it is ignored.
  private static func inflate(_ input: [UInt8], _ algorithm: compression_algorithm) -> [UInt8]? {
    guard !input.isEmpty else { return [] }
    let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
    defer { stream.deallocate() }
    guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK
    else { return nil }
    defer { compression_stream_destroy(stream) }

    let chunk = 64 * 1024
    let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
    defer { dst.deallocate() }
    var out: [UInt8] = []
    return input.withUnsafeBufferPointer { src -> [UInt8]? in
      stream.pointee.src_ptr = src.baseAddress!
      stream.pointee.src_size = src.count
      while true {
        stream.pointee.dst_ptr = dst
        stream.pointee.dst_size = chunk
        let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
        guard status != COMPRESSION_STATUS_ERROR else { return nil }
        out.append(contentsOf: UnsafeBufferPointer(start: dst, count: chunk - stream.pointee.dst_size))
        // Nothing Tideline reads is this big; a bomb isn't worth decoding.
        guard out.count <= 64 << 20 else { return nil }
        if status == COMPRESSION_STATUS_END { return out }
        // Out of input before the end: the stream is cut short.
        if stream.pointee.src_size == 0, stream.pointee.dst_size > 0 { return nil }
      }
    }
  }
}

/// Little-endian reads and LevelDB-style varints over byte arrays.
enum Bytes {
  static func u32(_ b: [UInt8], _ at: Int) -> UInt32 {
    guard at >= 0, at + 4 <= b.count else { return 0 }
    var v: UInt32 = 0
    for k in 0..<4 { v |= UInt32(b[at + k]) << (8 * k) }
    return v
  }

  static func u64(_ b: [UInt8], _ at: Int) -> UInt64 {
    guard at >= 0, at + 8 <= b.count else { return 0 }
    var v: UInt64 = 0
    for k in 0..<8 { v |= UInt64(b[at + k]) << (8 * k) }
    return v
  }

  static func varint(_ b: [UInt8], _ i: inout Int) -> Int? {
    var v = 0
    var shift = 0
    while i < b.count, shift < 63 {
      let c = Int(b[i])
      i += 1
      v |= (c & 0x7F) << shift
      if c < 0x80 { return v }
      shift += 7
    }
    return nil
  }
}
