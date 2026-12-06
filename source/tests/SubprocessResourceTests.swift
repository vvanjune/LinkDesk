import Foundation
import Darwin

@main struct SubprocessResourceTests {
    static func descriptors() -> Int {
        (0..<4096).reduce(0) { $0 + (fcntl(Int32($1), F_GETFD) == -1 ? 0 : 1) }
    }
    static func main() {
        let done = DispatchSemaphore(value: 0)
        var failure: String?
        // A single long-running dispatch item matches the discovery worker. An outer
        // autorelease pool here would hide the production leak being tested.
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("linkdesk-resource-test-" + UUID().uuidString)
            defer { try? fm.removeItem(at: root); done.signal() }
            do {
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                let invalid = root.appendingPathComponent("invalid.pem")
                try Data("not a certificate".utf8).write(to: invalid)
                let baseline = descriptors()
                for _ in 0..<120 {
                    let responder = DiscoveryResponder()
                    guard !responder.start(name: "Resource-Test", identity: invalid, port: 0) else {
                        throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid certificate accepted"])
                    }
                }
                print("Failed discovery helpers: before=\(baseline) after=\(descriptors())")
                guard descriptors() <= baseline + 4 else {
                    throw NSError(domain: "Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "Discovery subprocess descriptors accumulate"])
                }
                for _ in 0..<120 {
                    _ = try LinkIdentity.openssl(["version"])
                    do { _ = try LinkIdentity.openssl(["x509", "-in", invalid.path, "-noout"]); throw NSError(domain: "Test", code: 3) }
                    catch let e as NSError { guard e.domain == "LinkDesk.Identity" else { throw e } }
                }
                print("Identity success/failure helpers: fd=\(descriptors())")
                guard descriptors() <= baseline + 4 else { throw NSError(domain: "Test", code: 4) }
                let pin = try LinkIdentity.prepare(at: root.appendingPathComponent("identity"))
                let identity = root.appendingPathComponent("identity/tls/deskflow.pem")
                for _ in 0..<40 {
                    let responder = DiscoveryResponder()
                    guard responder.start(name: "Resource-Test", identity: identity, port: 0) else { throw NSError(domain: "Test", code: 5) }
                    responder.stop()
                }
                guard try LinkIdentity.fingerprint(identity) == pin else { throw NSError(domain: "Test", code: 6) }
                print("Successful discovery helpers: fd=\(descriptors())")
                guard descriptors() <= baseline + 4 else { throw NSError(domain: "Test", code: 7) }
                print("Subprocess resource regression passed; identity unchanged.")
            } catch { failure = String(describing: error); print("FAIL: \(error)") }
        }
        done.wait()
        if failure != nil { exit(1) }
    }
}
