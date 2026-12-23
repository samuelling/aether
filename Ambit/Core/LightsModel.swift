import SwiftUI

/// The room's Hue lights as a fifth player: finds and pairs with a bridge, then, while the music
/// plays, fades the chosen room's lamps along with `LightScore`.
///
/// Manners: it's off until asked for; brightness has a ceiling; every change is a fade of two
/// seconds or more; a lamp switched off by hand is left off; and when the music stops, the lamps
/// go back to how they were.
@MainActor
final class LightsModel: ObservableObject {
    enum Setup: Equatable {
        case start
        case searching
        case choose([HueFinder.Found])
        case pressButton
        case pickRoom
        case done
    }

    @Published private(set) var setup = Setup.start
    @Published private(set) var note: String?            // what went wrong, in plain words
    @Published private(set) var status = "Not connected"
    @Published private(set) var areas: [HueArea] = []
    @Published private(set) var area: HueArea?
    /// What the score is doing, lamp by lamp, for the screen. Four stand-ins with no room chosen.
    @Published private(set) var shown: [LampState] = []
    /// Lamps were left mid-song (Ambit was closed while playing).
    @Published private(set) var leftOver = false

    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: "lights.on"); update() } }
    /// The brightest a lamp may go, %.
    @Published var ceiling: Double { didSet { defaults.set(ceiling, forKey: "lights.ceiling") } }

    /// Set by the ensemble.
    var source: () -> LightInputs = { LightInputs() }

    private let defaults = UserDefaults.standard
    private let finder = HueFinder()
    private var credentials: HueCredentials?
    private var bridge: HueBridge?
    private var setupTask: Task<Void, Never>?

    private var playing = false
    private var watching = false
    private var score = LightScore(lampCount: 4)
    private var scoreTimer: Timer?
    private var lastStep: TimeInterval = 0

    private var driver: Task<Void, Never>?
    private var before: [String: HueLampState] = [:]

    var connected: Bool { credentials != nil && area != nil }

    init() {
        enabled = defaults.bool(forKey: "lights.on")
        ceiling = defaults.object(forKey: "lights.ceiling") as? Double ?? 70
        // Lamps abandoned mid-song are worth putting back for a while, not next week.
        if let d = defaults.data(forKey: "lights.before"),
           Date().timeIntervalSince1970 - defaults.double(forKey: "lights.beforeAt") < 12 * 3600,
           let b = try? JSONDecoder().decode([String: HueLampState].self, from: d) {
            before = b
            leftOver = !b.isEmpty
        }
        if let c = HueVault.load(), let id = defaults.string(forKey: "lights.area"),
           let lamps = defaults.stringArray(forKey: "lights.lamps"), !lamps.isEmpty {
            credentials = c
            bridge = HueBridge(credentials: c)
            area = HueArea(id: id, name: defaults.string(forKey: "lights.areaName") ?? "Room",
                           isZone: false, lampIDs: lamps)
            setup = .done
        }
        resetScore()
        refreshStatus()
    }

    // MARK: Step 1: find the bridge

    func findBridge() {
        note = nil
        setup = .searching
        setupTask?.cancel()
        setupTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Long enough to answer iOS's question about the local network first.
                let hits = try await self.finder.search(seconds: 20)
                if hits.count == 1 {
                    self.askForButton(HueCredentials(bridgeID: hits[0].id, host: hits[0].host, key: ""))
                } else if hits.isEmpty {
                    self.setup = .start
                    self.note = "No Hue Bridge answered. Check that the phone is on the same Wi-Fi as the bridge, or type in its address below."
                } else {
                    self.setup = .choose(hits)
                }
            } catch is CancellationError {
            } catch {
                self.setup = .start
                self.note = "Ambit isn't allowed on the local network. Turn it on in the iPhone's Settings › Apps › Ambit › Local Network, then look again."
            }
        }
    }

    func choose(_ f: HueFinder.Found) {
        askForButton(HueCredentials(bridgeID: f.id, host: f.host, key: ""))
    }

    /// For networks where Bonjour doesn't get through.
    func connect(address: String) {
        let host = address.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        note = nil
        setup = .searching
        setupTask?.cancel()
        setupTask = Task { [weak self] in
            do {
                let c = try await HueBridge.identify(host: host)
                guard !Task.isCancelled else { return }
                self?.askForButton(c)
            } catch {
                guard !Task.isCancelled else { return }
                self?.setup = .start
                self?.note = "There's no Hue Bridge at \(host)."
            }
        }
    }

    // MARK: Step 2: press its button

    private func askForButton(_ c: HueCredentials) {
        setup = .pressButton
        note = nil
        setupTask?.cancel()
        setupTask = Task { [weak self] in
            let b = HueBridge(credentials: c)
            defer { b.close() }
            let end = Date().addingTimeInterval(90)
            var misses = 0
            while Date() < end, !Task.isCancelled {
                do {
                    let paired = try await b.pair()
                    guard !Task.isCancelled else { return }
                    self?.paired(paired)
                    return
                } catch HueError.buttonNotPressed {
                    misses = 0
                } catch {
                    if Task.isCancelled { return }
                    misses += 1
                    if misses >= 4 {
                        self?.setup = .start
                        self?.note = "The bridge stopped answering. Look for it again."
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            guard !Task.isCancelled else { return }
            self?.setup = .start
            self?.note = "The button wasn't pressed in time. No harm done: look again when you're next to the bridge."
        }
    }

    private func paired(_ c: HueCredentials) {
        HueVault.save(c)
        credentials = c
        bridge?.close()
        bridge = HueBridge(credentials: c)
        loadRooms()
    }

    // MARK: Step 3: choose a room

    func loadRooms() {
        guard let bridge else { return }
        note = nil
        setup = .pickRoom
        setupTask?.cancel()
        setupTask = Task { [weak self] in
            do {
                let s = try await bridge.survey()
                guard !Task.isCancelled else { return }
                self?.areas = s.areas
                if s.areas.isEmpty {
                    self?.note = "The bridge has no rooms with lamps yet. Set one up in the Hue app, then try again."
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.note = "Couldn't read the rooms from the bridge. Try again."
            }
        }
    }

    func pick(_ a: HueArea) {
        let wasFirst = area == nil
        release()
        area = a
        defaults.set(a.id, forKey: "lights.area")
        defaults.set(a.name, forKey: "lights.areaName")
        defaults.set(a.lampIDs, forKey: "lights.lamps")
        resetScore()
        note = nil
        setup = .done
        // Someone who has just walked through setup wants to see it work.
        if wasFirst { enabled = true } else { update() }
    }

    func cancelSetup() {
        setupTask?.cancel()
        note = nil
        setup = connected ? .done : .start
        refreshStatus()
    }

    func forget() {
        setupTask?.cancel()
        enabled = false          // lets the lamps go first
        HueVault.clear()
        for k in ["lights.area", "lights.areaName", "lights.lamps"] { defaults.removeObject(forKey: k) }
        credentials = nil
        area = nil
        areas = []
        note = nil
        setup = .start
        resetScore()
        refreshStatus()
    }

    // MARK: Following the music

    func musicChanged(playing p: Bool) {
        guard p != playing else { return }
        playing = p
        update()
    }

    /// The lights page is open, so keep its picture of the lamps moving.
    func watch(_ on: Bool) {
        watching = on
        runScore()
    }

    private func update() {
        let want = enabled && playing && connected
        if want, driver == nil, let bridge, let area {
            take(area, with: bridge)
        } else if !want {
            release()
        }
        runScore()
        refreshStatus()
    }

    private func refreshStatus() {
        guard connected, let area else { status = "Not connected"; return }
        if !enabled { status = "\(area.name) · off" }
        else if driver != nil { status = "Playing in \(area.name)" }
        else { status = "\(area.name) · waiting for the music" }
    }

    // MARK: The score, twice a second

    private func resetScore() {
        score = LightScore(lampCount: area?.lampIDs.count ?? 4)
        shown = score.lamps
    }

    private func runScore() {
        let needed = watching || driver != nil
        if needed, scoreTimer == nil {
            lastStep = ProcessInfo.processInfo.systemUptime
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.stepScore() }
            }
            RunLoop.main.add(t, forMode: .common)
            scoreTimer = t
            stepScore()
        } else if !needed {
            scoreTimer?.invalidate()
            scoreTimer = nil
        }
    }

    private func stepScore() {
        let now = ProcessInfo.processInfo.systemUptime
        score.step(source(), dt: now - lastStep)
        lastStep = now
        if watching { shown = score.lamps }
    }

    // MARK: Driving the lamps

    /// The bridge takes about ten lamp commands a second in all. This uses at most four, and
    /// each fade lasts until that lamp's next turn, so the light never stops moving in between.
    private func take(_ area: HueArea, with bridge: HueBridge) {
        let ids = area.lampIDs
        let previous = letGo
        driver = Task { [weak self] in
            await previous?.value            // the last room's lamps go back first
            await self?.drive(ids, bridge)
        }
    }

    /// The running hand-back, if any.
    private var letGo: Task<Void, Never>?

    /// Stop, and fade the lamps back to how they were. Runs to the end even if the music's end
    /// lets iOS suspend the app.
    private func release() {
        guard let d = driver else { return }
        driver = nil
        d.cancel()
        let bridge = self.bridge
        var hold = UIBackgroundTaskIdentifier.invalid
        hold = UIApplication.shared.beginBackgroundTask {
            UIApplication.shared.endBackgroundTask(hold)
            hold = .invalid
        }
        letGo = Task { [weak self] in
            await d.value
            if let bridge { await self?.putBack(bridge) }
            if hold != .invalid { UIApplication.shared.endBackgroundTask(hold) }
        }
    }

    private func drive(_ ids: [String], _ first: HueBridge) async {
        var bridge = first
        var colorful: Set<String> = []
        var ready = false
        var taken: Set<String> = []
        var sent: [String: LampState] = [:]
        var failures = 0
        var n = 0
        let turn = max(2.0, Double(ids.count) * 0.25)
        let gap = turn / Double(max(1, ids.count))

        while !Task.isCancelled {
            let began = Date()
            do {
                if !ready {
                    let lamps = try await bridge.lamps().filter { ids.contains($0.id) }
                    if Task.isCancelled { return }
                    remember(lamps)
                    colorful = Set(lamps.filter(\.hasColor).map(\.id))
                    ready = true
                }
                let i = n % ids.count
                n += 1
                let id = ids[i]
                if score.lamps.indices.contains(i) {
                    let s = score.lamps[i]
                    let old = sent[id]
                    if old == nil || LightsModel.differs(old!, s) {
                        try await bridge.fade(lamp: id, to: colorful.contains(id) ? s.color.xy : nil,
                                              brightness: 2 + s.level * max(0, ceiling - 2),
                                              seconds: turn * 1.1, turnOn: !taken.contains(id))
                        taken.insert(id)
                        sent[id] = s
                    }
                }
                if failures > 0 { failures = 0; note = nil }
            } catch HueError.unauthorized {
                if Task.isCancelled { return }
                lostKey()
                return
            } catch {
                if Task.isCancelled { return }
                failures += 1
                if (error as? URLError)?.code == .cancelled {
                    // Our own certificate check turned the connection down.
                    note = "Something at the bridge's address isn't the bridge Ambit paired with. If you replaced or reset it, forget it below and connect again."
                } else if failures >= 3 {
                    note = "Can't reach the bridge. Ambit keeps trying while the music plays."
                }
                if failures >= 3 {
                    if let moved = await relocate(from: bridge) { bridge = moved }
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                }
            }
            let rest = gap - Date().timeIntervalSince(began)
            try? await Task.sleep(nanoseconds: UInt64(max(0.05, rest) * 1e9))
        }
    }

    private static func differs(_ a: LampState, _ b: LampState) -> Bool {
        abs(a.level - b.level) > 0.004 || abs(a.color.xy.x - b.color.xy.x) > 0.002
            || abs(a.color.xy.y - b.color.xy.y) > 0.002
    }

    /// Routers hand out new addresses now and then; look for the same bridge at another one.
    private func relocate(from old: HueBridge) async -> HueBridge? {
        guard var c = credentials,
              let hit = try? await finder.search(seconds: 4, id: c.bridgeID).first,
              hit.host != c.host, !Task.isCancelled else { return nil }
        c.host = hit.host
        HueVault.save(c)
        credentials = c
        let b = HueBridge(credentials: c)
        bridge = b
        old.close()
        return b
    }

    private func lostKey() {
        driver = nil
        HueVault.clear()
        credentials = nil
        area = nil
        setup = .start
        note = "The bridge no longer knows Ambit. Connect it again."
        forgetBefore()
        runScore()
        refreshStatus()
    }

    // MARK: Leaving things as they were

    private func remember(_ lamps: [HueLamp]) {
        // A lamp still holding Ambit's color from a session that was cut off keeps the older memory.
        for l in lamps where before[l.id] == nil { before[l.id] = l.state }
        if let d = try? JSONEncoder().encode(before) {
            defaults.set(d, forKey: "lights.before")
            defaults.set(Date().timeIntervalSince1970, forKey: "lights.beforeAt")
        }
        leftOver = false
    }

    private func forgetBefore() {
        before = [:]
        leftOver = false
        defaults.removeObject(forKey: "lights.before")
    }

    private func putBack(_ bridge: HueBridge) async {
        guard !before.isEmpty else { return }
        guard let now = try? await bridge.lamps() else {
            leftOver = true         // out of reach just now; offer it on the lights page
            return
        }
        for l in now {
            // Off now means someone switched it off while the music played. Leave it.
            guard let was = before[l.id], l.state.on else { continue }
            try? await bridge.restore(lamp: l.id, to: was, seconds: 3)
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        forgetBefore()
    }

    func putLeftOversBack() {
        guard let bridge, driver == nil else { return }
        leftOver = false
        Task { await putBack(bridge) }
    }
}
