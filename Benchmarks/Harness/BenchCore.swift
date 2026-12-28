//  Shared by both benchmark variants: timing, memory, and the drive generator.
import CoreLocation
import Foundation
import os

struct Scenario: Decodable {
    let id: Int; let name: String; let category: String
    let startLat, startLon, headingDeg: Double
    let startOffsetSeconds, durationSeconds: Int
    let avgSpeedKph, maxSpeedKph: Double
    let stops: Int
    let curviness, aggressiveness, roughness, elevationStartM, elevationGainM: Double
    let driveMode, laps: Int
    let startPlace, endPlace, trip: String?
    let edgeCase: String
    static func load() -> [Scenario] {
        let url = Bundle.main.url(forResource: "scenarios", withExtension: "json")!
        return try! JSONDecoder().decode([Scenario].self, from: Data(contentsOf: url))
    }
}

/// SplitMix64, so every run and both variants see identical drives.
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func gauss() -> Double {
        (-2 * log(max(unit(), 1e-12))).squareRoot() * cos(2 * .pi * unit())
    }
}

/// The arrays a real recording produces: GPS at 1 Hz, raw IMU at 10 Hz, g-g scatter at 2 Hz.
struct GeneratedDrive {
    var start = Date(); var duration = 0.0
    var lats: [Double] = [], lons: [Double] = [], speeds: [Double] = [], alts: [Double] = []
    var fwd: [Float] = [], lat: [Float] = [], vert: [Float] = []
    var ggLat: [Double] = [], ggFwd: [Double] = []
    var evTypes: [Int] = [], evLats: [Double] = [], evLons: [Double] = [], evText: [String] = []
    var laps: [Double] = []

    static let reference = Date(timeIntervalSinceReferenceDate: 820_000_000)

    init(_ s: Scenario, maxSeconds: Int = .max) {
        var rng = SeededRNG(state: UInt64(s.id) &* 7919 &+ 17)
        let secs = min(s.durationSeconds, maxSeconds)
        start = Self.reference.addingTimeInterval(-Double(s.startOffsetSeconds))
        duration = Double(secs)
        let avg = s.avgSpeedKph / 3.6, top = s.maxSpeedKph / 3.6
        var la = s.startLat, lo = s.startLon, head = s.headingDeg * .pi / 180, v = 0.0
        let stopEvery = s.stops > 0 ? max(20, secs / (s.stops + 1)) : Int.max
        lats.reserveCapacity(secs); lons.reserveCapacity(secs)
        for t in 0..<secs {
            let stopped = s.stops > 0 && t % stopEvery < 8 && t > 8
            let target = stopped || s.edgeCase == "all_zero_speed" ? 0 : min(top, max(0, avg * (1 + 0.35 * sin(Double(t) / 47)) + rng.gauss()))
            let dv = target - v; v += dv * 0.35
            if s.laps > 0 { head += 2 * .pi * Double(s.laps) / Double(max(1, secs)) }
            let turn = s.curviness * 0.05 * sin(Double(t) / 11) + s.curviness * 0.01 * rng.gauss(); head += turn
            la += v * cos(head) / 111_320
            lo += v * sin(head) / (111_320 * max(0.05, cos(la * .pi / 180)))
            if lo > 180 { lo -= 360 } else if lo < -180 { lo += 360 }
            if s.edgeCase == "gps_gap" && t > secs / 3 && t < secs / 2 { continue }
            lats.append(la); lons.append(lo); speeds.append(max(0, v))
            alts.append(s.elevationStartM + s.elevationGainM * Double(t) / Double(max(1, secs)) + 3 * sin(Double(t) / 60))
            for k in 0..<10 {
                let i = t * 10 + k
                let f = dv * 0.35 / 9.81 + s.aggressiveness * 0.18 * sin(Double(i) / 19) + 0.02 * rng.gauss()
                let l = v * turn / 9.81 + s.aggressiveness * 0.16 * cos(Double(i) / 27) + 0.02 * rng.gauss()
                let z = s.roughness * 0.12 * rng.gauss() + (rng.unit() < s.roughness * 0.002 ? 0.6 : 0)
                fwd.append(Float(f)); lat.append(Float(l)); vert.append(Float(z))
                if k % 5 == 0 { ggLat.append(l); ggFwd.append(f) }
            }
        }
        switch s.edgeCase {
        case "empty_route": lats = []; lons = []; speeds = []; alts = []
        case "single_point": lats = Array(lats.prefix(1)); lons = Array(lons.prefix(1)); speeds = Array(speeds.prefix(1)); alts = Array(alts.prefix(1))
        case "no_raw_samples": fwd = []; lat = []; vert = []
        case "mismatched_altitudes": alts = Array(alts.dropLast(min(3, alts.count)))
        default: break
        }
        if s.laps > 0 { laps = Array(repeating: duration / Double(s.laps), count: s.laps) }
        if let m = speeds.indices.max(by: { speeds[$0] < speeds[$1] }) {
            evTypes = [0]; evLats = [lats[m]]; evLons = [lons[m]]
            evText = [String(format: "%.0f km/h", speeds[m] * 3.6)]
        }
    }
}

struct BenchResult: Encodable { let name: String; let medianMs, minMs, maxMs: Double; let samples: Int; let note: String }

@MainActor enum Bench {
    static var results: [BenchResult] = []
    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    static func record(_ name: String, _ t: [Double], note: String = "") {
        let s = t.sorted()
        let r = BenchResult(name: name, medianMs: s[s.count / 2], minMs: s[0], maxMs: s[s.count - 1], samples: s.count, note: note)
        results.append(r)
        print("BENCH|\(name)|\(String(format: "%.4f", r.medianMs))|\(String(format: "%.4f", r.minMs))|\(String(format: "%.4f", r.maxMs))|\(s.count)|\(note)")
        fflush(stdout)
    }
    /// `prepare` runs untimed before every sample.
    static func run<T>(_ name: String, reps: Int = 7, note: String = "", prepare: () throws -> T, _ body: (T) async throws -> Void) async {
        var t: [Double] = []
        do {
            for _ in 0..<reps {
                // Very slow cases stop repeating after 15 s total, but always get two samples.
                if t.count >= 2, t.reduce(0, +) > 15_000 { break }
                let x = try prepare()
                let a = now(); try await body(x); t.append(Double(now() - a) / 1e6)
            }
            record(name, t, note: note)
        } catch { print("BENCHFAIL|\(name)|\(error)"); fflush(stdout) }
    }
    static func run(_ name: String, reps: Int = 7, note: String = "", _ body: () async throws -> Void) async {
        await run(name, reps: reps, note: note, prepare: {}, { _ in try await body() })
    }
    nonisolated static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
        return Double(info.phys_footprint) / 1_048_576
    }
    /// Keeps the optimizer from deleting work whose result is otherwise unused.
    @inline(never) nonisolated static func use<T>(_ x: T) { withExtendedLifetime(x) {} }

    /// Prints footprint and remaining allowance from a side thread, so a memory kill is visible in the log.
    nonisolated static func startMemoryLog() {
        Thread.detachNewThread {
            var peak = 0.0
            while true {
                let used = footprintMB()
                if used > peak + 100 { peak = used; print("PEAK|\(Int(used)) MB|left \(os_proc_available_memory() / 1_048_576) MB"); fflush(stdout) }
                usleep(20_000)
            }
        }
    }
    static func memory(_ name: String, _ body: () async throws -> Any?) async {
        let before = footprintMB()
        do { let keep = try await body(); let after = footprintMB()
            print("MEMORY|\(name)|\(String(format: "%.1f", after - before))"); fflush(stdout); withExtendedLifetime(keep) {}
        } catch { print("BENCHFAIL|\(name)|\(error)") }
    }
}
