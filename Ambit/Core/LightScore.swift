import Foundation

/// What the four instruments are doing right now, as the lights need it.
struct LightInputs {
    // Each instrument's share of the mix, 0…1. Zero when it isn't playing.
    var bell = 0.0, orbit = 0.0, aether = 0.0, motif = 0.0

    // Bellweathered's sky
    var tempF = 56.0
    var wind = 7.0          // mph
    var gust = 0.0          // 0…1
    var cloud = 50.0        // %
    var day = 0.0           // 0 night … 1 full day

    // Orbitakt's sky: the satellites its drums are playing
    struct Sat {
        var bearing: Double // 0…1 clockwise from north
        var height: Double  // 0…1, how near the zenith
        var color: LightRGB
    }
    var sats: [Sat] = []
    /// Satellites that just passed straight overhead.
    struct Pass { var bearing: Double; var age: Double }
    var passes: [Pass] = []
    /// How high the ISS or Tiangong is, 0…1; 0 when neither is up.
    var crew = 0.0

    var air = 0.0           // Aether: how restless the radio room is, 0…1
    var voice = 0.0         // Leitmotif: the soloist's loudness, 0…1
}

/// Linear-light RGB.
struct LightRGB: Equatable {
    var r = 0.0, g = 0.0, b = 0.0

    static func + (a: LightRGB, b: LightRGB) -> LightRGB { LightRGB(r: a.r + b.r, g: a.g + b.g, b: a.b + b.b) }
    static func * (a: LightRGB, k: Double) -> LightRGB { LightRGB(r: a.r * k, g: a.g * k, b: a.b * k) }

    static func mix(_ a: LightRGB, _ b: LightRGB, _ t: Double) -> LightRGB { a * (1 - t) + b * t }

    /// CIE 1931 chromaticity (from linear sRGB, D65), which is what Hue lamps take.
    var xy: (x: Double, y: Double) {
        let X = 0.4124 * r + 0.3576 * g + 0.1805 * b
        let Y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let Z = 0.0193 * r + 0.1192 * g + 0.9505 * b
        let s = X + Y + Z
        guard s > 1e-9 else { return (0.3127, 0.3290) }
        return (X / s, Y / s)
    }
}

/// One lamp's part: a color, and how bright within the range the listener allows.
struct LampState: Equatable {
    var color = LightRGB(r: 1, g: 1, b: 1)
    var level = 0.0         // 0…1
}

/// The lights' part in the ensemble, worked out from the same data the instruments play.
///
///  • Bellweathered is the room's wash: warm air is amber, cold is blue, cloud greys it,
///    night deepens it, and the wind sets how quickly it breathes (the drone's own rate).
///  • Orbitakt puts the sky round the room: each lamp owns a slice of the compass and glows
///    in the color of the drums whose satellites stand there, brighter the higher they are.
///    One passing straight overhead is a slow gold swell; a crewed station warms the room.
///  • Aether is a pale blue drift that quickens with the radio room.
///  • Leitmotif is a rose glow while the piano speaks.
///
/// The pad mixes the lights as it mixes the sound. Everything is smoothed over seconds: there
/// is no path from the data to a flash.
struct LightScore {
    private(set) var lamps: [LampState]

    private var breath = 0.0        // phases, in turns
    private var drift = 0.0
    private var voice = 0.0         // smoothed loudness of the soloist
    private var started = false

    /// Time constant of the smoothing on every lamp, seconds.
    static let glide = 2.5

    init(lampCount: Int) {
        lamps = Array(repeating: LampState(), count: max(0, lampCount))
    }

    mutating func step(_ i: LightInputs, dt rawDt: Double) {
        guard !lamps.isEmpty else { return }
        let dt = min(5, max(0, rawDt))
        let windF = LightScore.unit(i.wind / 40)
        breath = LightScore.wrap(breath + dt * (0.025 + 0.10 * windF))
        drift = LightScore.wrap(drift + dt * (0.02 + 0.06 * LightScore.unit(i.air)))
        voice += (LightScore.unit(i.voice) - voice) * (1 - exp(-dt / 1.5))

        let k = started ? 1 - exp(-dt / LightScore.glide) : 1
        started = true
        for n in lamps.indices {
            let t = target(lamp: n, i, windF: windF)
            lamps[n].color = LightRGB.mix(lamps[n].color, t.color, k)
            lamps[n].level += (t.level - lamps[n].level) * k
        }
    }

    private func target(lamp n: Int, _ i: LightInputs, windF: Double) -> LampState {
        let place = Double(n) / Double(lamps.count)
        var sum = LightRGB()
        var level = 0.0

        func add(_ color: LightRGB, _ amount: Double, _ gain: Double) {
            let a = max(0, amount) * LightScore.unit(gain)
            sum = sum + color * a
            level += a
        }

        if i.bell > 0 {
            let depth = 0.12 + 0.30 * windF
            let swell = 0.5 + 0.5 * sin(2 * .pi * (breath + place * 0.35))
            let base = 0.34 + 0.30 * LightScore.unit(i.day) * (1 - 0.35 * LightScore.unit(i.cloud / 100))
            let amount = base * (1 - depth * swell) + 0.10 * LightScore.unit(i.gust)
            add(LightScore.weatherColor(tempF: i.tempF, cloud: i.cloud, day: i.day), amount, i.bell)
        }

        if i.orbit > 0 {
            let width = max(0.09, 0.5 / Double(lamps.count))
            for s in i.sats {
                let d = LightScore.around(place, s.bearing) / width
                let h = LightScore.unit(s.height)
                add(s.color, 0.55 * h * h * exp(-0.5 * d * d), i.orbit)
            }
            // A floor of deep blue, so an empty slice of sky is dark rather than off.
            add(LightRGB(r: 0.05, g: 0.10, b: 1.0), 0.08, i.orbit)
            for p in i.passes {
                let near = 1 - LightScore.around(place, p.bearing)      // 0.5…1
                add(LightScore.gold, 0.6 * near * LightScore.swell(p.age), i.orbit)
            }
            add(LightScore.gold, 0.25 * LightScore.unit(i.crew), i.orbit)
        }

        if i.aether > 0 {
            let w = 0.5 + 0.5 * sin(2 * .pi * (drift + place))
            add(LightRGB(r: 0.10, g: 0.55, b: 1.0), 0.10 + (0.12 + 0.18 * LightScore.unit(i.air)) * w, i.aether)
        }

        if i.motif > 0 {
            add(LightRGB(r: 1.0, g: 0.12, b: 0.35), 0.06 + 0.40 * voice, i.motif)
        }

        guard level > 1e-6 else { return LampState(color: LightRGB(r: 0.05, g: 0.10, b: 1), level: 0) }
        // Normalise the color to its brightest channel; the level carries the brightness, with
        // a soft knee so several voices together never pin the lamp at full.
        let peak = max(sum.r, sum.g, sum.b, 1e-9)
        return LampState(color: sum * (1 / peak), level: 1 - exp(-1.3 * level))
    }

    static let gold = LightRGB(r: 1.0, g: 0.62, b: 0.18)

    /// Cold blue through a soft white to amber, greyed by cloud and deepened at night.
    static func weatherColor(tempF: Double, cloud: Double, day: Double) -> LightRGB {
        let cold = LightRGB(r: 0.08, g: 0.28, b: 1.0)
        let mild = LightRGB(r: 0.75, g: 0.70, b: 0.62)
        let hot = LightRGB(r: 1.0, g: 0.34, b: 0.05)
        let t = unit((tempF - 15) / 75)
        let c = t < 0.5 ? LightRGB.mix(cold, mild, t * 2) : LightRGB.mix(mild, hot, t * 2 - 1)
        let grey = LightRGB(r: 0.62, g: 0.66, b: 0.75)
        let clouded = LightRGB.mix(c, grey, 0.4 * unit(cloud / 100))
        let night = LightRGB(r: 0.16, g: 0.12, b: 0.75)
        return LightRGB.mix(clouded, night, 0.35 * (1 - unit(day)))
    }

    /// A pass overhead: up over two seconds, gone in about ten.
    static func swell(_ age: Double) -> Double {
        guard age >= 0 else { return 0 }
        if age < 2 { return 0.5 - 0.5 * cos(.pi * age / 2) }
        return exp(-(age - 2) / 3)
    }

    /// The shorter way round the compass between two bearings, in turns (0…0.5).
    static func around(_ a: Double, _ b: Double) -> Double {
        let d = wrap(a - b)
        return min(d, 1 - d)
    }

    private static func unit(_ x: Double) -> Double { x.isFinite ? min(1, max(0, x)) : 0 }
    private static func wrap(_ x: Double) -> Double { x - floor(x) }
}
