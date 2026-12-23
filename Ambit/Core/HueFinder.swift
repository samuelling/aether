import Foundation
import Network
import Security

/// Looks for Hue Bridges on the Wi-Fi with Bonjour. Nothing leaves the home network.
@MainActor
final class HueFinder {
    struct Found: Identifiable, Equatable {
        let id: String          // the bridge's ID, lowercase
        let host: String
    }

    enum Failure: Error { case denied }

    private var browser: NWBrowser?
    private var resolving: [String: NWConnection] = [:]
    private var found: [Found] = []
    private var denied = false

    /// Search until something turns up (then a second more, for a second bridge), or time runs
    /// out. With `id`, only that bridge counts.
    func search(seconds: Double, id: String? = nil) async throws -> [Found] {
        stop()
        found = []
        denied = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_hue._tcp", domain: nil), using: .tcp)
        browser = b
        b.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                // Refused local network access shows up as a browser that waits on policy. It
                // also does while the question is still on screen, so only the end result counts.
                if case .waiting(.dns(let code)) = state, Int(code) == -65570 {
                    self?.denied = true
                } else if case .ready = state {
                    self?.denied = false
                }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { results.forEach { self?.resolve($0) } }
        }
        b.start(queue: .main)
        defer { stop() }

        let end = Date().addingTimeInterval(seconds)
        var firstSeen: Date?
        while Date() < end {
            try await Task.sleep(nanoseconds: 200_000_000)
            if let id, let hit = found.first(where: { $0.id == id }) { return [hit] }
            if id == nil, !found.isEmpty {
                if firstSeen == nil { firstSeen = Date() }
                if Date().timeIntervalSince(firstSeen!) > 1 { return found }
            }
        }
        if found.isEmpty && denied { throw Failure.denied }
        return id == nil ? found : []
    }

    private func stop() {
        browser?.cancel()
        browser = nil
        resolving.values.forEach { $0.cancel() }
        resolving = [:]
    }

    /// Bonjour gives a service name; connecting to it once gives the address behind it.
    private func resolve(_ r: NWBrowser.Result) {
        guard case .bonjour(let txt) = r.metadata,
              let id = txt.dictionary["bridgeid"]?.lowercased(), HueBridge.isBridgeID(id),
              resolving[id] == nil, !found.contains(where: { $0.id == id }) else { return }
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let c = NWConnection(to: r.endpoint, using: params)
        resolving[id] = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            MainActor.assumeIsolated {
                guard let self, let c else { return }
                switch state {
                case .ready:
                    if case .hostPort(let host, _)? = c.currentPath?.remoteEndpoint {
                        // An address can carry its interface ("192.168.1.2%en0").
                        let text = "\(host)".components(separatedBy: "%")[0]
                        if !self.found.contains(where: { $0.id == id }) {
                            self.found.append(Found(id: id, host: text))
                        }
                    }
                    c.cancel()
                case .failed:
                    c.cancel()
                    self.resolving[id] = nil
                default:
                    break
                }
            }
        }
        c.start(queue: .main)
    }
}

/// The bridge's key, kept in the Keychain on this device only. Readable after the first unlock,
/// so the lights can carry on while the phone is locked.
enum HueVault {
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "ambit.hue",
        kSecAttrAccount: "bridge",
    ]

    static func load() -> HueCredentials? {
        var q = query
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(HueCredentials.self, from: d)
    }

    static func save(_ c: HueCredentials) {
        guard let d = try? JSONEncoder().encode(c) else { return }
        SecItemDelete(query as CFDictionary)
        var q = query
        q[kSecValueData] = d
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func clear() { SecItemDelete(query as CFDictionary) }
}
