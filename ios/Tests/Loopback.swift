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
        let link = try PhoneLink(url: URL(string: env["PB_URL"]!)!, room: nil)
        defer { link.close() }
        let invitation = Invitation(secret: env["PB_SESSION"]!)
        try await link.send(invitation.proof)
        let channel = try await invitation.accept(link.receive())
        try await link.send(channel.seal(["type":"ready","version":1]))
        while true {
            let input = try await channel.open(link.receive())
            guard let key = input["id"] as? String, let method = input["method"] as? String else { throw LinkError.invalid }
            var result: [String:Any]
            switch method {
            case "state":
                result = ["packageName":"example.app","nodes":[],"truncated":false]
            case "tap":
                guard let params = input["params"] as? [String:Any], params["x"] as? Int == 25,
                    (input["scope"] as? String)?.isEmpty == false else { throw LinkError.invalid }
                result = ["performed":true]
            default: throw LinkError.invalid
            }
            try await link.send(channel.seal(["id":key,"result":result]))
        }
    }
}
