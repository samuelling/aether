import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
import Security
#endif

/// Everything needed to talk to one paired bridge. `key` is a credential with full control of
/// the lights, so it lives in the Keychain.
struct HueCredentials: Codable, Equatable {
    var bridgeID: String
    var host: String
    var key: String
    /// SHA-256 of the bridge's TLS certificate, recorded while pairing.
    var fingerprint: String?
}

enum HueError: Error, Equatable {
    case buttonNotPressed
    case notABridge
    case unauthorized          // the bridge no longer knows our key
    case http(Int)
    case bridge(String)
    case badReply
}

struct HueArea: Identifiable, Equatable {
    let id: String
    let name: String
    let isZone: Bool
    let lampIDs: [String]
}

struct HueLamp: Identifiable, Equatable {
    let id: String
    let name: String
    let hasColor: Bool
    let state: HueLampState
}

/// How a lamp was, so it can be put back.
struct HueLampState: Codable, Equatable {
    var on = false
    var brightness: Double?     // %
    var x: Double?
    var y: Double?
    var mirek: Int?             // set only when the lamp was in white mode
}

/// A small client for the bridge's local API (CLIP v2, plus v1's pairing call).
///
/// Everything goes over HTTPS straight to the bridge on the home network. The certificate a
/// bridge presents isn't from a public authority, so it is checked another way: while pairing,
/// its name must be the bridge's own ID; after that it must be the very same certificate.
final class HueBridge: NSObject {
    #if canImport(CryptoKit)
    private static let scheme = "https"
    #else
    private static let scheme = "http"      // only the Linux test build, against a mock bridge
    #endif

    private(set) var credentials: HueCredentials
    private var session: URLSession!
    private let lock = NSLock()
    private var _seenFingerprint: String?

    /// The certificate seen on the last connection.
    var seenFingerprint: String? { lock.withLock { _seenFingerprint } }

    init(credentials: HueCredentials) {
        self.credentials = credentials
        super.init()
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 5
        c.timeoutIntervalForResource = 10
        c.httpMaximumConnectionsPerHost = 2
        #if os(iOS)
        c.allowsCellularAccess = false
        c.waitsForConnectivity = false
        #endif
        session = URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }

    /// Ends the session, which otherwise keeps its delegate (this object) alive.
    func close() { session.finishTasksAndInvalidate() }

    /// The bridge at an address someone typed in: asks it who it is.
    static func identify(host: String) async throws -> HueCredentials {
        let probe = HueBridge(credentials: HueCredentials(bridgeID: "", host: host, key: ""))
        defer { probe.close() }
        let r = try await probe.send("GET", "/api/0/config", body: nil, authorized: false)
        guard let id = (r as? [String: Any])?["bridgeid"] as? String, isBridgeID(id) else {
            throw HueError.notABridge
        }
        return HueCredentials(bridgeID: id.lowercased(), host: host, key: "", fingerprint: probe.seenFingerprint)
    }

    /// Sixteen hex digits.
    static func isBridgeID(_ s: String) -> Bool { s.count == 16 && s.allSatisfy(\.isHexDigit) }

    // MARK: Pairing

    /// Once the bridge's button has been pressed, it hands out a key. Throws
    /// `.buttonNotPressed` until then.
    func pair() async throws -> HueCredentials {
        let body: [String: Any] = ["devicetype": "ambit#iphone"]
        let reply = try await send("POST", "/api", body: body, authorized: false)
        guard let first = (reply as? [[String: Any]])?.first else { throw HueError.badReply }
        if let e = first["error"] as? [String: Any] {
            if (e["type"] as? NSNumber)?.intValue == 101 { throw HueError.buttonNotPressed }
            throw HueError.bridge(e["description"] as? String ?? "Pairing failed")
        }
        guard let ok = first["success"] as? [String: Any], let key = ok["username"] as? String,
              !key.isEmpty else { throw HueError.badReply }
        credentials.key = key
        credentials.fingerprint = seenFingerprint
        return credentials
    }

    // MARK: Reading

    /// The home's rooms and zones that have lamps in them, and every lamp.
    func survey() async throws -> (areas: [HueArea], lamps: [HueLamp]) {
        let lightItems = try await list("light")
        var ownerToLamps: [String: [String]] = [:]
        var lamps: [HueLamp] = []
        for item in lightItems {
            guard let id = item["id"] as? String else { continue }
            if let owner = (item["owner"] as? [String: Any])?["rid"] as? String {
                ownerToLamps[owner, default: []].append(id)
            }
            lamps.append(HueBridge.lamp(id: id, item))
        }
        let known = Set(lamps.map(\.id))
        var areas: [HueArea] = []
        for kind in ["room", "zone"] {
            for item in try await list(kind) {
                guard let id = item["id"] as? String else { continue }
                var ids: [String] = []
                for child in item["children"] as? [[String: Any]] ?? [] {
                    guard let rid = child["rid"] as? String else { continue }
                    // Rooms hold devices; zones hold lights.
                    if child["rtype"] as? String == "light" {
                        if known.contains(rid) { ids.append(rid) }
                    } else {
                        ids += ownerToLamps[rid] ?? []
                    }
                }
                guard !ids.isEmpty else { continue }
                let name = (item["metadata"] as? [String: Any])?["name"] as? String ?? "Room"
                areas.append(HueArea(id: id, name: name, isZone: kind == "zone", lampIDs: ids))
            }
        }
        return (areas, lamps)
    }

    func lamps() async throws -> [HueLamp] {
        try await list("light").compactMap { item in
            (item["id"] as? String).map { HueBridge.lamp(id: $0, item) }
        }
    }

    private static func lamp(id: String, _ item: [String: Any]) -> HueLamp {
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        let color = item["color"] as? [String: Any]
        let xy = color?["xy"] as? [String: Any]
        let white = item["color_temperature"] as? [String: Any]
        let whiteMode = (white?["mirek_valid"] as? Bool) ?? false
        var s = HueLampState()
        s.on = (item["on"] as? [String: Any])?["on"] as? Bool ?? false
        s.brightness = num((item["dimming"] as? [String: Any])?["brightness"])
        if whiteMode, let m = num(white?["mirek"]) {
            s.mirek = Int(m)
        } else {
            s.x = num(xy?["x"])
            s.y = num(xy?["y"])
        }
        let name = (item["metadata"] as? [String: Any])?["name"] as? String ?? "Lamp"
        return HueLamp(id: id, name: name, hasColor: color != nil, state: s)
    }

    // MARK: Playing

    /// Fade a lamp somewhere over `seconds`. `turnOn` is only sent when Ambit first takes the
    /// room: afterwards, a lamp switched off by hand stays off.
    func fade(lamp id: String, to color: (x: Double, y: Double)?, brightness: Double,
              seconds: Double, turnOn: Bool) async throws {
        var body: [String: Any] = [
            "dimming": ["brightness": HueBridge.round(min(100, max(1, brightness)), 2)],
            "dynamics": ["duration": HueBridge.millis(seconds)],
        ]
        if let c = color {
            body["color"] = ["xy": ["x": HueBridge.round(c.x, 4), "y": HueBridge.round(c.y, 4)]]
        }
        if turnOn { body["on"] = ["on": true] }
        _ = try await send("PUT", "/clip/v2/resource/light/\(id)", body: body)
    }

    /// Put a lamp back the way it was.
    func restore(lamp id: String, to s: HueLampState, seconds: Double) async throws {
        var body: [String: Any] = ["dynamics": ["duration": HueBridge.millis(seconds)]]
        if let b = s.brightness { body["dimming"] = ["brightness": HueBridge.round(b, 2)] }
        if let m = s.mirek {
            body["color_temperature"] = ["mirek": m]
        } else if let x = s.x, let y = s.y {
            body["color"] = ["xy": ["x": x, "y": y]]
        }
        if !s.on { body["on"] = ["on": false] }
        _ = try await send("PUT", "/clip/v2/resource/light/\(id)", body: body)
    }

    private static func millis(_ s: Double) -> Int { Int((max(0, s) * 1000).rounded()) }
    private static func round(_ v: Double, _ places: Int) -> Double {
        let p = pow(10, Double(places))
        return (v * p).rounded() / p
    }

    // MARK: Plumbing

    private func list(_ kind: String) async throws -> [[String: Any]] {
        let r = try await send("GET", "/clip/v2/resource/\(kind)", body: nil)
        guard let d = (r as? [String: Any])?["data"] as? [[String: Any]] else { throw HueError.badReply }
        return d
    }

    private func send(_ method: String, _ path: String, body: [String: Any]?,
                      authorized: Bool = true) async throws -> Any {
        guard let url = URL(string: "\(HueBridge.scheme)://\(credentials.host)\(path)") else { throw HueError.notABridge }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if authorized { req.setValue(credentials.key, forHTTPHeaderField: "hue-application-key") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 { throw HueError.unauthorized }
        guard (200..<300).contains(status) else { throw HueError.http(status) }
        return try JSONSerialization.jsonObject(with: data)
    }
}

#if canImport(CryptoKit)
extension HueBridge: URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let print = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
            .map { String(format: "%02x", $0) }.joined()
        let ok: Bool
        if let pinned = credentials.fingerprint {
            ok = print == pinned
        } else {
            var cn: CFString?
            SecCertificateCopyCommonName(leaf, &cn)
            let name = (cn as String?) ?? ""
            // With no ID yet (a typed-in address), anything that names itself like a bridge may
            // answer the one question of who it is; its certificate is held to from then on.
            ok = credentials.bridgeID.isEmpty ? HueBridge.isBridgeID(name)
                : name.lowercased() == credentials.bridgeID.lowercased()
        }
        guard ok else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        lock.withLock { _seenFingerprint = print }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
#else
extension HueBridge: URLSessionDelegate {}
#endif
