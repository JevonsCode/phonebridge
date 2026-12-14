import CryptoKit
import Foundation
import Network

enum LinkError: Error { case invalid, closed }

// Same mutually authenticated, directional channel as bridge/src/relay-session.ts.
// The XCTest runner only gets a one-session secret. It never holds the Hub credential.
extension Data {
  fileprivate var encoded: String {
    base64EncodedString().replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
  }
  fileprivate init(encoded value: String) throws {
    var s = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    s += String(repeating: "=", count: (4 - s.count % 4) % 4)
    guard let bytes = Data(base64Encoded: s), bytes.encoded == value else {
      throw LinkError.invalid
    }
    self = bytes
  }
}

private func mac(_ key: SymmetricKey, _ text: String) -> Data {
  Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key))
}

struct Invitation {
  let secret: SymmetricKey
  private let nonce = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0).encoded }
  init(secret: String) { self.secret = SymmetricKey(data: Data(secret.utf8)) }
  var proof: String { "p1." + nonce + "." + mac(secret, "p1." + nonce).encoded }
  func accept(_ reply: String) throws -> CipherSession {
    let parts = reply.components(separatedBy: ".")
    guard parts.count == 3, parts[0] == "d1", parts[1].count == 22, parts[2].count == 43 else {
      throw LinkError.invalid
    }
    let root = SymmetricKey(data: mac(secret, "PhoneBridge relay v1\n" + nonce + "\n" + parts[1]))
    guard
      try HMAC<SHA256>.isValidAuthenticationCode(
        Data(encoded: parts[2]), authenticating: Data("desktop".utf8), using: root
      )
    else { throw LinkError.invalid }
    return CipherSession(root: root)
  }
}

final class CipherSession {
  private let sending: SymmetricKey, receiving: SymmetricKey
  private var sent: UInt64 = 0, received: UInt64 = 0
  init(root: SymmetricKey) {
    sending = SymmetricKey(data: mac(root, "to-desktop"))
    receiving = SymmetricKey(data: mac(root, "to-device"))
  }
  private func iv(_ index: UInt64) throws -> AES.GCM.Nonce {
    try AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: index.bigEndian) { Data($0) })
  }
  func seal(_ value: [String: Any]) throws -> String {
    let message = try Data([77]) + JSONSerialization.data(withJSONObject: value)
    guard message.count <= 4 * 1024 * 1024 else { throw LinkError.invalid }
    let sealed = try AES.GCM.seal(message, using: sending, nonce: iv(sent))
    sent += 1
    return "e1." + (sealed.ciphertext + sealed.tag).encoded
  }
  func open(_ value: String) throws -> [String: Any] {
    guard value.hasPrefix("e1."), value.utf8.count <= 131072 else { throw LinkError.invalid }
    let bytes = try Data(encoded: String(value.dropFirst(3)))
    guard bytes.count > 16 else { throw LinkError.invalid }
    let box = try AES.GCM.SealedBox(
      nonce: iv(received), ciphertext: bytes.dropLast(16), tag: bytes.suffix(16))
    let plain = try AES.GCM.open(box, using: receiving)
    guard plain.first == 77,
      let json = try JSONSerialization.jsonObject(with: plain.dropFirst()) as? [String: Any]
    else {
      throw LinkError.invalid
    }
    received += 1
    return json
  }
}

final class PhoneLink {
  private typealias Inbox = AsyncThrowingStream<String, Error>
  private var reader: Inbox.Iterator
  private let connection: NWConnection
  private let queue = DispatchQueue(label: "dev.phonebridge.wifi")
  // Only an explicitly configured TLS relay may use mobile data.
  // Local peer traffic must stay on Wi-Fi even when the mobile route is better.
  static func route(relay: Bool, cellular: Bool) throws -> NWInterface.InterfaceType? {
    if cellular && !relay { throw LinkError.invalid }
    if cellular { return .cellular }
    return relay ? nil : .wifi
  }

  init(url: URL, room: String?, cellular: Bool = false) throws {
    guard (url.scheme == "ws" && room == nil) || (url.scheme == "wss" && room != nil) else {
      throw LinkError.invalid
    }
    let parameters: NWParameters = room == nil ? .tcp : .tls
    let route = try Self.route(relay: room != nil, cellular: cellular)
    #if os(iOS) && !targetEnvironment(simulator)
      if let route { parameters.requiredInterfaceType = route }
    #else
      // A simulator has no mobile interface. Never report cellular success on it.
      if cellular { throw LinkError.invalid }
    #endif
    let ws = NWProtocolWebSocket.Options()
    ws.autoReplyPing = true
    ws.maximumMessageSize = 131072
    if let room { ws.setAdditionalHeaders([("Authorization", "Bearer " + room)]) }
    parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
    connection = NWConnection(to: .url(url), using: parameters)
    // One request, up to two encrypted probes and a stop may be in flight.
    // Never allow a peer to build an unbounded backlog of UI commands.
    let inbox = Inbox.makeStream(bufferingPolicy: .bufferingOldest(4))
    reader = inbox.stream.makeAsyncIterator()
    connection.start(queue: queue)
    Self.readNext(connection, inbox.continuation)
  }
  // Access the watchdog on the same actor as the receive loop. It also
  // bounds a connection that Network.framework leaves in the waiting state.
  private var watchdog: DispatchWorkItem?
  func arm(_ seconds: TimeInterval) {
    watchdog?.cancel()
    let item = DispatchWorkItem { [connection] in connection.cancel() }
    watchdog = item
    queue.asyncAfter(deadline: .now() + seconds, execute: item)
  }
  func close() {
    watchdog?.cancel()
    connection.cancel()
  }
  func send(_ message: String) async throws {
    let context = NWConnection.ContentContext(
      identifier: "envelope", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      connection.send(
        content: Data(message.utf8), contentContext: context, isComplete: true,
        completion: .contentProcessed { error in
          if error != nil { continuation.resume(throwing: LinkError.closed) } else { continuation.resume() }
        })
    }
  }
  // Network.framework needs an outstanding receive to keep replying to
  // WebSocket pings. XCTest can block the main actor while a keyboard opens.
  // Drain frames on the connection queue, leaving decryption and all command
  // handling strictly serial on the caller. Never drop or reorder ciphertext.
  private static func readNext(_ socket: NWConnection, _ inbox: Inbox.Continuation) {
    socket.receiveMessage { data, context, complete, error in
      guard error == nil, complete,
        let info = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
          as? NWProtocolWebSocket.Metadata
      else {
        inbox.finish(throwing: LinkError.closed)
        socket.cancel()
        return
      }
      if info.opcode != .ping && info.opcode != .pong {
        guard info.opcode == .text, let data, data.count <= 131072,
          let value = String(data: data, encoding: .utf8),
          case .enqueued = inbox.yield(value)
        else {
          inbox.finish(throwing: LinkError.closed)
          socket.cancel()
          return
        }
      }
      readNext(socket, inbox)
    }
  }
  func requireOpen() throws {
    guard case .ready = connection.state else { throw LinkError.closed }
  }
  func receive() async throws -> String {
    guard let frame = try await reader.next() else { throw LinkError.closed }
    return frame
  }
}

// Reuse only the invitation while this test is running. Each accepted connection
// builds its own handler, so previous observations and action IDs cannot survive.
extension PhoneLink {
  typealias Handler = @MainActor ([String: Any], PhoneLink) throws -> [String: Any]
  @MainActor static func serve(
    url: URL, key: String, room: String?, cellular: Bool,
    makeHandler: @MainActor () -> Handler
  ) async throws {
    var deadline = ProcessInfo.processInfo.systemUptime + 45
    var delay: UInt64 = 1
    while !Task.isCancelled {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else { return }
      let link = try PhoneLink(url: url, room: room, cellular: cellular)
      do {
        defer { link.close() }
        link.arm(min(remaining, 12))
        let invitation = Invitation(secret: key)
        try await link.send(invitation.proof)
        let cipher = try await invitation.accept(link.receive())
        let respond = makeHandler()
        try await link.send(cipher.seal(["type": "ready", "version": 1, "probes": true]))
        delay = 1
        deadline = 0
        while !Task.isCancelled {
          link.arm(30)
          let request = try await cipher.open(link.receive())
          // The desktop sends stop immediately before closing. Honor a
          // buffered stop, but never dispatch a UI action on a closed link.
          if request["type"] as? String == "stop" { return }
          try link.requireOpen()
          if let kind = request["type"] as? String {
            guard kind == "ping" else { throw LinkError.invalid }
            try await link.send(cipher.seal(["type": "pong"]))
            continue
          }
          guard let id = request["id"] as? String else { throw LinkError.invalid }
          // Receiving the request may have already used part of the idle
          // timeout. A cold keyboard can block the main actor. Keep this
          // watchdog just outside the Hub's 45s typing budget. Ordinary
          // commands and idle connections retain the 30s limit.
          link.arm(request["method"] as? String == "set_text" ? 50 : 30)
          var response = try respond(request, link)
          response["id"] = id
          try await link.send(cipher.seal(response))
        }
      } catch LinkError.closed {
        // Never resend a request or a reply. Invalid authentication, malformed
        // messages and owner stop do not enter this transport-only retry path.
        if deadline == 0 { deadline = ProcessInfo.processInfo.systemUptime + 45 }
        try await Task.sleep(nanoseconds: delay * 1_000_000_000)
        delay = min(delay * 2, 4)
      }
    }
  }
}
