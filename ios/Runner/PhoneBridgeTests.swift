import XCTest

final class PhoneBridgeTests: XCTestCase {
  @MainActor func testWirelessSession() async throws {
    continueAfterFailure = false
    let env = ProcessInfo.processInfo.environment
    guard let endpoint = env["PB_URL"], let url = URL(string: endpoint),
      let key = env["PB_SESSION"], key.count == 43,
      let target = env["PB_APP"], !target.isEmpty
    else {
      throw XCTSkip("Start the session in PhoneBridge on the Mac.")
    }
    let session = PhoneSession(bundle: target, actions: env["PB_ACTIONS"] == "1")
    let invitation = Invitation(secret: key)
    let link = try PhoneLink(url: url, room: env["PB_ROOM"], cellular: env["PB_CELLULAR"] == "1")
    defer { link.close() }
    try await link.send(invitation.proof)
    let cipher = try await invitation.accept(link.receive())
    try await link.send(cipher.seal(["type": "ready", "version": 1]))
    while !Task.isCancelled {
      let request: [String: Any]
      do { request = try await cipher.open(link.receive()) } catch LinkError.closed { return }
      guard let id = request["id"] as? String else { throw LinkError.invalid }
      var reply: [String: Any] = ["id": id]
      do {
        reply["result"] = try session.run(request)
      } catch let error as PhoneFailure {
        reply["error"] = ["code": error.code, "message": error.message]
      } catch {
        reply["error"] = [
          "code": "WINDOW_CHANGED", "message": "Observe the device again before acting.",
        ]
      }
      try await link.send(cipher.seal(reply))
    }
  }
}
