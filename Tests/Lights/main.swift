import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Checks the lights' score and the bridge client, against mock_bridge.py. Run by run.sh.

var failed = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok   \(what)" : "  FAIL \(what)")
    if !ok { failed += 1 }
}

// MARK: The score

func settle(_ i: LightInputs, lamps: Int = 8, seconds: Double = 60) -> [LampState] {
    var s = LightScore(lampCount: lamps)
    for _ in 0..<Int(seconds * 2) { s.step(i, dt: 0.5) }
    return s.lamps
}

print("score")
var sky = LightInputs()
sky.bell = 1; sky.day = 1; sky.cloud = 0; sky.wind = 0
sky.tempF = 90
let hot = settle(sky)[0]
sky.tempF = 10
let cold = settle(sky)[0]
check(hot.color.r > hot.color.b * 3, "a hot day is amber")
check(cold.color.b > cold.color.r * 3, "a cold day is blue")

var sat = LightInputs()
sat.orbit = 1
sat.sats = [.init(bearing: 0.25, height: 1, color: LightRGB(r: 1, g: 0.2, b: 0))]
let east = settle(sat)
check(east[2].level > 2 * east[6].level && east[2].color.r > east[2].color.b, "a satellite in the east lights the eastern lamp")

let silent = settle(LightInputs())
check(silent.allSatisfy { $0.level < 0.001 }, "nothing playing, nothing lit")

// The worst the data could do: every input thrown to its extremes at random, for an hour.
var wild = LightScore(lampCount: 6)
var biggest = 0.0, bounded = true, turns = 0, lastDir = 0.0, prev = 0.0
var perSecond: [Int] = [0]
wild.step(LightInputs(), dt: 0.5)
prev = wild.lamps[0].level
for n in 0..<7200 {
    func r() -> Double { [0, 1, .random(in: 0...1), .nan].randomElement()! }
    var i = LightInputs()
    i.bell = r(); i.orbit = r(); i.aether = r(); i.motif = r()
    i.tempF = r() * 200 - 50; i.wind = r() * 200; i.gust = r(); i.cloud = r() * 100; i.day = r()
    i.sats = (0..<40).map { _ in .init(bearing: .random(in: 0..<1), height: r(), color: LightRGB(r: 1, g: 1, b: 1)) }
    i.passes = [.init(bearing: .random(in: 0..<1), age: .random(in: 0...15))]
    i.crew = r(); i.air = r(); i.voice = r()
    wild.step(i, dt: 0.5)
    for l in wild.lamps {
        let xy = l.color.xy
        if !(l.level >= 0 && l.level <= 1 && xy.x >= 0 && xy.x <= 1 && xy.y >= 0 && xy.y <= 1) { bounded = false }
    }
    biggest = max(biggest, abs(wild.lamps[0].level - prev))
    prev = wild.lamps[0].level
    _ = n
}
check(bounded, "every value stays in range, even with NaN coming in")
check(biggest < 0.2, "no jump between steps (largest \(String(format: "%.3f", biggest)))")

var pass = LightInputs()
pass.orbit = 1
var s = LightScore(lampCount: 4)
for _ in 0..<40 { s.step(pass, dt: 0.5) }
let quiet = s.lamps[0].level
var peak = 0.0, peakAt = 0.0
for k in 0..<30 {
    pass.passes = [.init(bearing: 0, age: Double(k) * 0.5)]
    s.step(pass, dt: 0.5)
    if s.lamps[0].level > peak { peak = s.lamps[0].level; peakAt = Double(k) * 0.5 }
}
check(peak > quiet + 0.1 && peakAt >= 1.5, "a pass overhead swells (\(String(format: "%.2f → %.2f at %.1f s", quiet, peak, peakAt)))")

// MARK: The bridge

let host = CommandLine.arguments[1]
let id = "001788fffe123456"

func log(_ b: HueBridge) async throws -> [[Any]] {
    #if canImport(CryptoKit)
    return []
    #else
    let (d, _) = try await URLSession.shared.data(from: URL(string: "http://\(host)/log")!)
    return try JSONSerialization.jsonObject(with: d) as! [[Any]]
    #endif
}

print("bridge")
do {
    let found = try await HueBridge.identify(host: host)
    check(found.bridgeID == id, "a typed address says which bridge it is")

    let b = HueBridge(credentials: HueCredentials(bridgeID: id, host: host, key: ""))
    var waits = 0
    var paired: HueCredentials?
    while paired == nil && waits < 5 {
        do { paired = try await b.pair() } catch HueError.buttonNotPressed { waits += 1 }
    }
    check(waits == 2 && paired?.key == "test-key", "waits for the button, then gets its key")

    let survey = try await b.survey()
    check(survey.areas.map(\.name) == ["Living room", "Downstairs"], "finds rooms and zones that have lamps")
    check(survey.areas[0].lampIDs == ["desk", "floor", "white"], "a room's lamps, not its switches")
    let desk = survey.lamps.first { $0.id == "desk" }!
    let white = survey.lamps.first { $0.id == "white" }!
    check(desk.state.mirek == 366 && desk.state.x == nil && desk.hasColor && !white.hasColor, "reads each lamp's kind and state")

    try await b.fade(lamp: "desk", to: hot.color.xy, brightness: 33.333, seconds: 2.2, turnOn: true)
    try await b.fade(lamp: "floor", to: (0.2, 0.1), brightness: 50, seconds: 2.2, turnOn: true)
    try await b.fade(lamp: "white", to: nil, brightness: 10, seconds: 2.2, turnOn: false)
    let mid = try await b.lamps()
    check(mid.first { $0.id == "desk" }!.state.mirek == nil && mid.first { $0.id == "floor" }!.state.on, "fades change the lamps")
    for (lamp, body) in try await log(b).map({ ($0[0] as! String, $0[1] as! [String: Any]) }) where lamp == "white" {
        check(body["on"] == nil && body["color"] == nil, "no color for a white lamp, and no 'on' after the first command")
    }

    for l in survey.lamps { try await b.restore(lamp: l.id, to: l.state, seconds: 1) }
    let after = try await b.lamps()
    check(after == survey.lamps, "every lamp goes back exactly as it was")

    var wrong = paired!
    wrong.key = "stale"
    do { _ = try await HueBridge(credentials: wrong).lamps(); check(false, "a forgotten key") }
    catch { check(error as? HueError == .unauthorized, "a forgotten key is recognised") }

    #if canImport(CryptoKit)
    check(paired?.fingerprint?.count == 64, "records the bridge's certificate")
    _ = try await HueBridge(credentials: paired!).lamps()
    var imposter = paired!
    imposter.fingerprint = String(repeating: "0", count: 64)
    do { _ = try await HueBridge(credentials: imposter).lamps(); check(false, "a changed certificate is refused") }
    catch { check((error as? URLError)?.code == .cancelled, "a changed certificate is refused") }
    let other = HueCredentials(bridgeID: "aaaaaaaaaaaaaaaa", host: host, key: "")
    do { _ = try await HueBridge(credentials: other).pair(); check(false, "another bridge's certificate is refused") }
    catch { check((error as? URLError)?.code == .cancelled, "another bridge's certificate is refused") }
    #endif
} catch {
    check(false, "bridge calls: \(error)")
}

print(failed == 0 ? "all passed" : "\(failed) failed")
exit(failed == 0 ? 0 : 1)
