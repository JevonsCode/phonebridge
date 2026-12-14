// Non-UI transport fixture. Runs on macOS against an isolated loopback Hub,
// using the exact Network.framework / CryptoKit implementation from the phone.
import Foundation

@main
struct Loopback {
    static func main() async throws {
        let local = try PhoneLink.route(relay: false, cellular: false)
        let automatic = try PhoneLink.route(relay: true, cellular: false)
        let mobile = try PhoneLink.route(relay: true, cellular: true)
        precondition(local == .wifi && automatic == nil && mobile == .cellular)
        do {
            _ = try PhoneLink.route(relay: false, cellular: true)
            preconditionFailure("Unencrypted transport over mobile must be rejected")
        } catch LinkError.invalid {}
        let env = ProcessInfo.processInfo.environment
        var actions = 0
        try await PhoneLink.serve(url: URL(string: env["PB_URL"]!)!, key: env["PB_SESSION"]!,
                                  room: env["PB_ROOM"], cellular: false) {
            var observations = 0
            return { input, _ in
                guard let method = input["method"] as? String else { throw LinkError.invalid }
                switch method {
                case "state":
                    observations += 1
                    return ["result": ["packageName":"example.app","nodes":[],"truncated":false,
                                      "actions":actions, "observations":observations] as [String:Any]]
                case "set_text":
                    // Stand in for XCTest waiting synchronously for the keyboard.
                    Thread.sleep(forTimeInterval: 2)
                    return ["result":["performed":true]]
                case "tap":
                    guard let params = input["params"] as? [String:Any], params["x"] as? Int == 25,
                        (input["scope"] as? String)?.isEmpty == false else { throw LinkError.invalid }
                    actions += 1
                    // Simulate losing the path after performing the action but before its reply.
                    if params["y"] as? Int == 13 { throw LinkError.closed }
                    return ["result": ["performed":true]]
                default: throw LinkError.invalid
                }
            }
        }
    }
}
