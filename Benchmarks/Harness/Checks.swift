//  Old-vs-new equivalence. The baseline build records what the original code produces for every
//  dummy drive (`suite=expect`); the optimized build recomputes the same facts (`suite=check`) and
//  compares them exactly. Doubles are compared by bit pattern.
import CoreLocation
import Foundation
import SwiftData

struct Digest {
    private var h: UInt64 = 0xcbf29ce484222325, n = 0
    mutating func add(_ x: UInt64) { h = (h ^ x) &* 0x100000001b3; h ^= h >> 29; n += 1 }
    static func of(_ a: [Double]) -> String { var d = Digest(); a.forEach { d.add($0.bitPattern) }; return d.text }
    static func of(_ a: [Float]) -> String { var d = Digest(); a.forEach { d.add(UInt64($0.bitPattern)) }; return d.text }
    static func of(_ a: [Int]) -> String { var d = Digest(); a.forEach { d.add(UInt64(bitPattern: Int64($0))) }; return d.text }
    static func of(_ a: [String]) -> String { var d = Digest(); a.forEach { $0.utf8.forEach { d.add(UInt64($0)) }; d.add(999) }; return d.text }
    static func of(_ a: [CLLocationCoordinate2D]) -> String { of(a.flatMap { [$0.latitude, $0.longitude] }) }
    var text: String { "\(n):\(String(h, radix: 16))" }
}

/// Every scalar the app shows for a drive.
@MainActor func scalars(_ d: DriveSession) -> String {
    let v: [Double] = [d.startDate.timeIntervalSinceReferenceDate, d.durationSeconds, d.stoppingTimeSeconds, d.totalDistanceM, d.maxSpeedMps, d.avgSpeedMps,
        d.avgMovingSpeedMps, d.smoothnessScore, d.peakForward, d.peakBraking, d.peakRight, d.peakLeft, d.peakUp, d.peakDown, d.peakNetAccel,
        d.rmsForward, d.rmsLateral, d.rmsVertical, d.rmsNet, d.avgLongitudinalAbs, d.avgLateralAbs, d.avgVerticalAbs, d.avgNetAccel,
        d.peakJerkForward, d.peakJerkBraking, d.peakJerkRight, d.peakJerkLeft, d.peakNetJerk]
    let i = [d.stopCount, d.hardAccelCount, d.hardBrakingCount, d.hardCorneringCount, d.surfaceEventCount, d.driveModeRaw]
    return Digest.of(v) + "|" + i.map(String.init).joined(separator: ",") + "|" + (d.startPlaceName ?? "-") + ">" + (d.endPlaceName ?? "-") + "|" + Digest.of(d.lapSplitSeconds)
        + "|" + (benchOutline(d).map { Digest.of($0.map(Int.init)) } ?? "nil")
}

let checkConfigs: [(hard: Double, surface: Double, smooth: Bool, window: Double, suppress: Bool)] =
    [(0.3, 0.4, true, 0.5, true), (0.2, 0.25, false, 0.5, false), (0.15, 0.3, true, 1.0, false)]
let checkQueries = ["a", "ST", "→", "2025", "pm", "am", "zzz", "é", "park", " "]

@MainActor func expectURL() throws -> URL {
    let dir = URL.applicationSupportDirectory; try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appending(path: "bench-expected.json")
}

@MainActor func compare(_ got: [String: String]) throws {
    let want = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: expectURL()))
    var groups: [String: (ok: Int, bad: [String])] = [:]
    for key in Set(want.keys).union(got.keys).sorted() {
        let g = key.split(separator: "/").first.map(String.init) ?? key
        if want[key] == got[key] { groups[g, default: (0, [])].ok += 1 } else { groups[g, default: (0, [])].bad.append(key) }
    }
    for (g, r) in groups.sorted(by: { $0.key < $1.key }) {
        print("CHECK|\(g)|\(r.ok) identical|\(r.bad.count) different")
        for k in r.bad.prefix(3) { print("CHECK|  \(k)|old \(want[k] ?? "missing")|new \(got[k] ?? "missing")") }
    }
    fflush(stdout)
}
