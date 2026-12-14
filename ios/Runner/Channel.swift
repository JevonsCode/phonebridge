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
    connection.start(queue: queue)
  }
  func close() { connection.cancel() }
  func send(_ message: String) async throws {
    let context = NWConnection.ContentContext(
      identifier: "envelope", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      connection.send(
        content: Data(message.utf8), contentContext: context, isComplete: true,
        completion: .contentProcessed { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        })
    }
  }
  func receive() async throws -> String {
    while true {
      let value: String? = try await withCheckedThrowingContinuation { continuation in
        connection.receiveMessage { data, context, complete, error in
          guard error == nil, complete,
            let info = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
              as? NWProtocolWebSocket.Metadata
          else {
            return continuation.resume(throwing: LinkError.closed)
          }
          if info.opcode == .ping || info.opcode == .pong {
            return continuation.resume(returning: nil)
          }
          guard info.opcode == .text, let data, data.count <= 131072,
            let value = String(data: data, encoding: .utf8)
          else {
            return continuation.resume(throwing: LinkError.closed)
          }
          continuation.resume(returning: value)
        }
      }
      if let value { return value }
    }
  }
}
