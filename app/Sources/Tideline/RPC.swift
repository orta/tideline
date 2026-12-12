import Foundation

struct RPCError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

/// Line-delimited JSON-RPC over a Unix socket: the same protocol as daemon/rpc.ts. Either side
/// can call the other, so the daemon can ask the app for native features on this connection.
/// All mutable state is touched only on `queue`, hence @unchecked Sendable.
final class RPCConnection: @unchecked Sendable {
  typealias Handler = (Any?) async throws -> Any?

  private let fd: Int32
  private let handle: FileHandle
  private let queue = DispatchQueue(label: "tideline.rpc")
  private var buffer = Data()
  private var nextId = 1
  private var pending: [Int: CheckedContinuation<Any?, Error>] = [:]
  private var handlers: [String: Handler] = [:]
  private var closed = false
  /// Called on the main queue when the connection ends, from either side.
  var onClose: (() -> Void)?

  private init(fd: Int32) {
    self.fd = fd
    handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
  }

  static func connect(to path: String) throws -> RPCConnection {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw RPCError("socket() failed") }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
      Darwin.close(fd)
      throw RPCError("socket path is too long: \(path)")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      raw.copyBytes(from: bytes)
      raw[bytes.count] = 0
    }
    let result = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result == 0 else {
      let reason = String(cString: strerror(errno))
      Darwin.close(fd)
      throw RPCError("can't reach the daemon: \(reason)")
    }
    let connection = RPCConnection(fd: fd)
    connection.startReading()
    return connection
  }

  /// Is a daemon listening at path?
  static func isLive(_ path: String) -> Bool {
    guard let c = try? connect(to: path) else { return false }
    c.close()
    return true
  }

  func handle(_ method: String, _ handler: @escaping Handler) {
    queue.sync { handlers[method] = handler }
  }

  func call(_ method: String, _ params: Any? = nil) async throws -> Any? {
    try await withCheckedThrowingContinuation { cont in
      queue.async {
        if self.closed {
          cont.resume(throwing: RPCError("not connected to the daemon"))
          return
        }
        let id = self.nextId
        self.nextId += 1
        self.pending[id] = cont
        var msg: [String: Any] = ["id": id, "method": method]
        if let params { msg["params"] = params }
        self.write(msg)
      }
    }
  }

  func call<T: Decodable>(_ method: String, _ params: Any? = nil, as: T.Type) async throws -> T {
    let result = try await call(method, params)
    let data = try JSONSerialization.data(
      withJSONObject: result ?? NSNull(), options: [.fragmentsAllowed])
    return try JSONDecoder().decode(T.self, from: data)
  }

  func close() {
    queue.async { self.shutdown() }
  }

  // MARK: - On the queue

  private func startReading() {
    handle.readabilityHandler = { [weak self] h in
      let data = h.availableData
      guard let self else { return }
      self.queue.async {
        if data.isEmpty {
          self.shutdown()
          return
        }
        self.buffer.append(data)
        while let newline = self.buffer.firstIndex(of: 0x0A) {
          let line = self.buffer.subdata(in: self.buffer.startIndex..<newline)
          self.buffer.removeSubrange(self.buffer.startIndex...newline)
          self.receive(line)
        }
      }
    }
  }

  private func receive(_ line: Data) {
    guard !line.isEmpty,
      let msg = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    else { return }

    if let method = msg["method"] as? String {
      let id = msg["id"] as? Int
      let params = msg["params"]
      let handler = handlers[method]
      Task {
        do {
          guard let handler else { throw RPCError("unknown method \(method)") }
          let result = try await handler(params is NSNull ? nil : params)
          if let id { self.send(["id": id, "result": result ?? NSNull()]) }
        } catch {
          if let id { self.send(["id": id, "error": ["message": error.localizedDescription]]) }
        }
      }
    } else if let id = msg["id"] as? Int, let cont = pending.removeValue(forKey: id) {
      if let error = msg["error"] as? [String: Any] {
        cont.resume(throwing: RPCError(error["message"] as? String ?? "daemon error"))
      } else {
        let result = msg["result"]
        cont.resume(returning: result is NSNull ? nil : result)
      }
    }
  }

  private func send(_ msg: [String: Any]) {
    queue.async { self.write(msg) }
  }

  private func write(_ msg: [String: Any]) {
    guard !closed, var data = try? JSONSerialization.data(withJSONObject: msg) else { return }
    data.append(0x0A)
    do { try handle.write(contentsOf: data) } catch { shutdown() }
  }

  private func shutdown() {
    guard !closed else { return }
    closed = true
    handle.readabilityHandler = nil
    Darwin.close(fd)
    for (_, cont) in pending { cont.resume(throwing: RPCError("lost the connection to the daemon")) }
    pending.removeAll()
    let callback = onClose
    DispatchQueue.main.async { callback?() }
  }
}
