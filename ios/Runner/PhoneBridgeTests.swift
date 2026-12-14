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
    try await PhoneLink.serve(
      url: url, key: key, room: env["PB_ROOM"], cellular: env["PB_CELLULAR"] == "1"
    ) {
      let session = PhoneSession(bundle: target, actions: env["PB_ACTIONS"] == "1")
      return { request, link in
        do {
          return ["result": try session.run(request, on: link)]
        } catch let error as LinkError {
          throw error
        } catch let error as PhoneFailure {
          return ["error": ["code": error.code, "message": error.message]]
        } catch {
          return ["error": [
            "code": "WINDOW_CHANGED", "message": "Observe the device again before acting.",
          ]]
        }
      }
    }
  }
}
