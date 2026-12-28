//  Saving a finished drive, and the map, with every drive in one city. Uses the app's real screens.
import CoreLocation
import MapKit
import SwiftData
import SwiftUI

/// Drives of 10 to 40 minutes that all start within about 6 km of downtown Vancouver.
let cityScenarios: [Scenario] = {
    var rng = SeededRNG(state: 2026)
    return (0..<300).map { i in
        Scenario(id: 5000 + i, name: "City \(i)", category: "city",
                 startLat: 49.255 + (rng.unit() - 0.5) * 0.09, startLon: -123.10 + (rng.unit() - 0.5) * 0.14, headingDeg: rng.unit() * 360,
                 startOffsetSeconds: i * 30_000, durationSeconds: 600 + Int(rng.unit() * 1800), avgSpeedKph: 30, maxSpeedKph: 70,
                 stops: 12, curviness: 0.7, aggressiveness: 0.4, roughness: 0.4, elevationStartM: 40, elevationGainM: 10,
                 driveMode: 0, laps: 0, startPlace: "Vancouver", endPlace: "Burnaby", trip: nil, edgeCase: "none")
    }
}()

/// What the recorder hands over at Stop, for a drive that has just ended.
@MainActor func finishedDrive(seconds: Int, seed: Int) -> SessionResult {
    let c = cityScenarios[seed % 300]
    let g = GeneratedDrive(Scenario(id: 9000 + seed, name: "", category: "", startLat: c.startLat, startLon: c.startLon, headingDeg: c.headingDeg,
        startOffsetSeconds: 0, durationSeconds: seconds, avgSpeedKph: 30, maxSpeedKph: 70, stops: 12, curviness: 0.7, aggressiveness: 0.4,
        roughness: 0.4, elevationStartM: 40, elevationGainM: 10, driveMode: 0, laps: 0, startPlace: nil, endPlace: nil, trip: nil, edgeCase: "none"))
    var stats = SessionStats(); stats.startDate = Date().addingTimeInterval(-Double(seconds)); stats.totalDistanceM = g.speeds.reduce(0, +); stats.end()
    let track = g.lats.indices.map { RoutePoint(coordinate: .init(latitude: g.lats[$0], longitude: g.lons[$0]), speedMps: g.speeds[$0], altitudeM: g.alts[$0]) }
    return SessionResult(stats: stats, track: track, peakEvents: [PeakEvent(type: .maxSpeed, coordinate: track[track.count / 2].coordinate, formatted: "60 km/h")],
                         ggSamples: zip(g.ggLat, g.ggFwd).map { GGPoint(lat: $0, fwd: $1) }, rawFwd: g.fwd, rawLat: g.lat, rawVert: g.vert)
}

/// Time between display frames on the main thread. A long gap is a freeze the user can see.
@MainActor final class FrameMonitor: NSObject {
    private var link: CADisplayLink?, last = 0.0
    private(set) var gaps: [Double] = []
    func start() { gaps = []; last = 0; link = CADisplayLink(target: self, selector: #selector(tick)); link?.add(to: .main, forMode: .common) }
    @objc private func tick() { let now = CACurrentMediaTime(); if last > 0 { gaps.append((now - last) * 1000) }; last = now }
    @discardableResult func stop() -> Double { if last > 0 { gaps.append((CACurrentMediaTime() - last) * 1000) }; link?.invalidate(); link = nil; return gaps.max() ?? 0 }
}

/// Removes drives an interrupted run left behind. The city's own drives are all older than the reference date.
@MainActor func removeLeftovers(_ c: ModelContext) throws {
    let end = GeneratedDrive.reference.addingTimeInterval(1)
    for d in try c.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate > end })) { c.delete(d) }
    try c.save()
}

/// Watches the stats file from another thread: the original code writes it last, and History may overwrite it right away.
final class StatsFileWatch: @unchecked Sendable {
    private let lock = NSLock(); private var found = false
    var seen: Bool { lock.withLock { found } }
    init(containing key: String) {
        let url = URL.applicationSupportDirectory.appending(path: "aggregateStats.json"), needle = Data(key.utf8)
        Thread.detachNewThread { [weak self] in
            while let self, !self.seen { if let d = try? Data(contentsOf: url), d.range(of: needle) != nil { self.lock.withLock { self.found = true } }; usleep(500) }
        }
    }
}

@Observable final class Stage { var result: SessionResult? }

struct SaveStage<Background: View>: View {
    @Bindable var stage: Stage
    @ViewBuilder let background: Background
    var body: some View { NavigationStack { background }.sheet(item: $stage.result) { SessionResultsView(result: $0) } }
}

@MainActor func until(within seconds: Double = 45, _ done: () -> Bool) async -> Bool {
    let end = Bench.now() + UInt64(seconds * 1e9)
    while !done() { if Bench.now() > end { return false }; try? await Task.sleep(for: .milliseconds(4)) }
    return true
}

struct SaveSteps { let begin: () throws -> SessionRecorder; let totalsReady, allDone: () -> Bool; let cleanUp: () async throws -> Void }

/// Presents the real summary screen over History, the way Stop does, and times what follows.
@MainActor func timeSave<V: View>(_ name: String, seconds: Int, reps: Int, screen: (Stage, SessionRecorder) -> V, steps: (SessionResult) throws -> SaveSteps) async throws {
    var totals: [Double] = [], all: [Double] = [], freeze: [Double] = [], frozen: [Double] = []
    for rep in 0..<reps {
        let result = finishedDrive(seconds: seconds, seed: rep), s = try steps(result), recorder = try s.begin()
        let stage = Stage(), window = UIWindow(windowScene: UIApplication.shared.connectedScenes.first as! UIWindowScene)
        window.rootViewController = UIHostingController(rootView: screen(stage, recorder)); window.isHidden = false
        try await Task.sleep(for: .seconds(1.5))   // History settles
        let frames = FrameMonitor(); frames.start(); let t = Bench.now()
        stage.result = result
        guard await until(s.totalsReady) else { print("BENCHFAIL|\(name)|totals never updated"); return }
        totals.append(Double(Bench.now() - t) / 1e6)
        guard await until(s.allDone) else { print("BENCHFAIL|\(name)|never finished"); return }
        all.append(Double(Bench.now() - t) / 1e6)
        try await Task.sleep(for: .milliseconds(300))
        freeze.append(frames.stop()); frozen.append(frames.gaps.reduce(0) { $0 + max(0, $1 - 50) })
        window.isHidden = true; window.rootViewController = nil
        try await s.cleanUp(); try await Task.sleep(for: .milliseconds(500))
    }
    print("EACH|\(name)|\(freeze.map { Int($0) }) ms")
    Bench.record("\(name): longest freeze", freeze); Bench.record("\(name): frozen in total", frozen, note: "sum of gaps over 50 ms")
    Bench.record("\(name): totals include the drive", totals); Bench.record("\(name): everything finished", all, note: "with network lookups")
}

/// Zooms and pans the real map over the whole city and watches the main thread.
@MainActor func timeMap<V: View>(_ name: String, _ view: V) async {
    func find(_ v: UIView) -> MKMapView? { (v as? MKMapView) ?? v.subviews.lazy.compactMap(find).first }
    let window = UIWindow(windowScene: UIApplication.shared.connectedScenes.first as! UIWindowScene), frames = FrameMonitor()
    frames.start(); let t = Bench.now()
    window.rootViewController = UIHostingController(rootView: view); window.isHidden = false
    guard await until({ (find(window)?.overlays.count ?? 0) >= 290 }), let map = find(window) else { print("BENCHFAIL|\(name)|no lines: \(find(window)?.overlays.count ?? -1)"); return }
    Bench.record("\(name): lines on the map", [Double(Bench.now() - t) / 1e6]); try? await Task.sleep(for: .seconds(3))
    Bench.record("\(name): opening, longest freeze", [frames.stop()])
    func points() -> Int { map.overlays.reduce(0) { $0 + (($1 as? MKPolyline)?.pointCount ?? 0) } }
    let center = CLLocationCoordinate2D(latitude: 49.255, longitude: -123.10)
    for span in [0.25, 0.07, 0.018] {
        let before = points(); frames.start(); let t = Bench.now(); var settled = t, last = before
        map.setRegion(MKCoordinateRegion(center: center, span: .init(latitudeDelta: span / 2, longitudeDelta: span / 2)), animated: true)
        for _ in 0..<750 { try? await Task.sleep(for: .milliseconds(4)); let p = points(); if p != last { last = p; settled = Bench.now() } }
        Bench.record("\(name): zoom to \(span)°, full detail", [Double(settled - t) / 1e6], note: "\(before) to \(last) points")
        Bench.record("\(name): zoom to \(span)°, longest freeze", [frames.stop()], note: "frozen \(Int(frames.gaps.reduce(0) { $0 + max(0, $1 - 50) })) ms in total")
    }
    var pan: [Double] = []
    for i in 0..<6 {
        frames.start(); let a = Double(i) * .pi / 3
        map.setCenter(.init(latitude: center.latitude + 0.03 * sin(a), longitude: center.longitude + 0.045 * cos(a)), animated: true)
        try? await Task.sleep(for: .seconds(1)); pan.append(frames.stop())
    }
    Bench.record("\(name): pan, longest freeze", pan); print("OVERLAYS|\(map.overlays.count)|\(points()) points|\(Int(Bench.footprintMB())) MB")
    window.isHidden = true; window.rootViewController = nil
}
