//  Drives the app code exactly as it was at the checkpoint commit.
import CoreLocation
import Foundation
import SwiftData
import SwiftUI

let benchVariant = "baseline"
@MainActor func benchOutline(_ d: DriveSession) -> Data? { d.thumbnailPolyline }
@Observable final class LiveFraction { var value: Double? = nil }
struct LiveChart: View {
    @Bindable var model: LiveFraction; let data: [Double]
    var body: some View { ScrubSpeedChart(data: data, scrubFraction: $model.value) }
}

@MainActor func makeSession(_ s: Scenario, _ g: GeneratedDrive) -> DriveSession {
    let d = DriveSession()
    d.startDate = g.start; d.durationSeconds = g.duration
    d.totalDistanceM = g.speeds.reduce(0, +); d.maxSpeedMps = g.speeds.max() ?? 0
    d.avgSpeedMps = g.duration > 0 ? d.totalDistanceM / g.duration : 0
    d.stopCount = s.stops; d.driveModeRaw = s.driveMode; d.smoothnessScore = 60 + Double(s.id % 40)
    d.startPlaceName = s.startPlace; d.endPlaceName = s.endPlace
    d.routeLatitudes = g.lats; d.routeLongitudes = g.lons; d.routeSpeeds = g.speeds; d.routeAltitudes = g.alts
    d.rawFwd = g.fwd; d.rawLat = g.lat; d.rawVert = g.vert; d.ggScatterLat = g.ggLat; d.ggScatterFwd = g.ggFwd
    d.peakEventTypes = g.evTypes; d.peakEventLats = g.evLats; d.peakEventLons = g.evLons; d.peakEventFormatted = g.evText
    d.lapSplitSeconds = g.laps; d.arraysMigrated = true; d.arraysExternalized = true
    d.thumbnailPolyline = s.edgeCase == "no_thumbnail" ? nil : DriveSession.encodePolyline(lats: g.lats, lons: g.lons)
    return d
}

@MainActor func openStore(_ name: String) throws -> ModelContainer {
    let dir = URL.applicationSupportDirectory.appending(path: "bench-\(benchVariant)"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let schema = Schema([Item.self, DriveSession.self, NamedLocation.self, Trip.self])
    return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: dir.appending(path: name), cloudKitDatabase: .none))
}

@MainActor func library(_ n: Int, _ scenarios: [Scenario]) async throws -> ModelContainer {
    let lib = try openStore("lib\(n).store")
    guard try ModelContext(lib).fetchCount(FetchDescriptor<DriveSession>()) == 0 else { return lib }
    for (i, s) in scenarios.prefix(n).enumerated() {
        try autoreleasepool { let c = ModelContext(lib); c.autosaveEnabled = false; c.insert(makeSession(s, GeneratedDrive(s))); try c.save() }
        if i % 50 == 0 { print("SETUP|\(n)|\(i)"); fflush(stdout); await Task.yield() }
    }
    let c = ModelContext(lib)
    for i in 0..<5 { c.insert(NamedLocation(name: "Place \(i)", latitude: scenarios[i * 9].startLat, longitude: scenarios[i * 9].startLon)) }
    try c.save()
    return lib
}

/// Suites save100, save300, citymap: what follows Stop, and the map, with every drive in one city.
@MainActor func runCity() async throws {
    for n in [100, 300] {
        let lib = try openStore("city\(n).store")
        try removeLeftovers(lib.mainContext)
        // Resumes after the drives already written, in case an earlier run was cut off.
        let have = try ModelContext(lib).fetchCount(FetchDescriptor<DriveSession>())
        for (i, s) in cityScenarios.prefix(n).enumerated().dropFirst(have) {
            try autoreleasepool { let c = ModelContext(lib); c.autosaveEnabled = false; let d = makeSession(s, GeneratedDrive(s)); d.surfaceEventsVersion = 1; c.insert(d); try c.save() }
            if i % 10 == 0 { try await Task.sleep(for: .milliseconds(1)) }
        }
        print("SETUP|city\(n)|\(try ModelContext(lib).fetchCount(FetchDescriptor<DriveSession>())) drives|\(Int(Bench.footprintMB())) MB"); fflush(stdout)
        if suite == "save\(n)" {
            let c = lib.mainContext, migration = MigrationState(); migration.isComplete = true
            for (label, seconds, reps) in [("30 min drive", 1800, 5), ("2 h drive", 7200, 3)] {
                await Bench.run("\(label): write to the store", reps: 5, prepare: { () -> (SessionResult, SessionRecorder) in
                    let r = SessionRecorder(); r.begin(location: LocationManager(), motion: MotionManager(), context: c); return (finishedDrive(seconds: seconds, seed: 7), r)
                }) { result, r in c.delete(r.finalize(result: result, context: c)) }
                try c.save()
                try await timeSave("\(label) into \(n)", seconds: seconds, reps: reps, screen: { stage, recorder in
                    SaveStage(stage: stage) { HistoryView() }.environment(migration).environmentObject(recorder).modelContainer(lib)
                }) { result in
                    let key = "v1:\(n + 1):\(Int(result.stats.startDate.timeIntervalSinceReferenceDate))"
                    let watch = StatsFileWatch(containing: "\"" + key + "\"")
                    let done = { watch.seen }
                    let start = result.stats.startDate
                    return SaveSteps(begin: { let r = SessionRecorder(); r.begin(location: LocationManager(), motion: MotionManager(), context: c); return r },
                                     totalsReady: done, allDone: done,
                                     cleanUp: { for d in try c.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate >= start })) { c.delete(d) }; try c.save() })
                }
            }
        }
        if suite == "citymap", n == 300 { await timeMap("map, 300 in one city", AllDrivesMapTabView().modelContainer(lib)) }
    }
}

/// `suite=…` picks one group, so a memory kill in one group can't hide the others.
let suite = CommandLine.arguments.first { $0.hasPrefix("suite=") }?.dropFirst(6).description ?? "all"
func wants(_ s: String) -> Bool { suite == "all" || suite == s }

@MainActor func runBenchmarks() async {
    do {
        let scenarios = Scenario.load()
        if suite == "look" {
            try await saveLook("strip", AccelStrip(title: "Forward", samples: lookSamples, value: \.forward))
            try await saveLook("scrub", ScrubSpeedChart(data: lookSpeeds, scrubFraction: .constant(0.4))); return
        }
        if suite.hasPrefix("save") || suite.hasPrefix("citymap") || suite == "citysetup" { try await runCity(); return }
        let lib = try await library(300, scenarios)
        let lib100 = try await library(100, scenarios)
        let big = try openStore("light10k.store")
        if try ModelContext(big).fetchCount(FetchDescriptor<DriveSession>()) == 0 {
            let c = ModelContext(big); c.autosaveEnabled = false
            for k in 0..<10_000 {
                let s = scenarios[k % scenarios.count]; let d = DriveSession()
                d.startDate = GeneratedDrive.reference.addingTimeInterval(-Double(k) * 9000); d.durationSeconds = Double(s.durationSeconds)
                d.totalDistanceM = Double(s.durationSeconds) * s.avgSpeedKph / 3.6; d.smoothnessScore = Double(k % 101); d.driveModeRaw = s.driveMode
                d.startPlaceName = s.startPlace; d.endPlaceName = s.endPlace; d.arraysExternalized = true
                d.thumbnailPolyline = DriveSession.encodePolyline(lats: (0..<50).map { s.startLat + Double($0) * 1e-3 }, lons: (0..<50).map { s.startLon + Double(($0 * (k % 7)) % 50) * 1e-3 })
                c.insert(d)
            }
            try c.save()
        }
        print("SETUP|done|\(Int(Bench.footprintMB())) MB"); fflush(stdout)
        if CommandLine.arguments.contains("setup") { return }

        if suite == "expect" { try JSONEncoder().encode(await facts(lib, scenarios)).write(to: expectURL()); print("CHECK|expected written"); return }

        for (n, lib) in [(100, lib100), (300, lib)] where wants("whole\(n)") {
            await Bench.run("launch: draft recovery, \(n) drives", reps: 5, prepare: { ModelContext(lib) }) { SessionRecorder().recoverDrafts(context: $0) }
            await Bench.memory("launch: draft recovery, \(n) drives") { let c = ModelContext(lib); let all = try c.fetch(FetchDescriptor<DriveSession>()); return (c, all) }
            await Bench.run("all-time stats, \(n) drives", reps: 5) { let (s, _) = try await AllSessionsStatsActor(modelContainer: lib).buildSnapshots(); _ = CachedStats.build(from: s) }
            await Bench.run("map: load all drives, \(n) drives", reps: 5) { _ = try await AllDrivesMapDataActor(modelContainer: lib).fetchSnapshots() }
            await Bench.run("named places: re-match \(n) drives", reps: 3, prepare: { ModelContext(lib) }) { c in
                let locations = try c.fetch(FetchDescriptor<NamedLocation>())
                for session in try c.fetch(FetchDescriptor<DriveSession>()) {
                    guard session.routeLatitudes.count >= 2, session.routeLongitudes.count == session.routeLatitudes.count else { continue }
                    let a = CLLocationCoordinate2D(latitude: session.routeLatitudes[0], longitude: session.routeLongitudes[0])
                    let b = CLLocationCoordinate2D(latitude: session.routeLatitudes[session.routeLatitudes.count - 1], longitude: session.routeLongitudes[session.routeLongitudes.count - 1])
                    _ = locations.filter { $0.contains(a) }.min { $0.radius < $1.radius }; _ = locations.filter { $0.contains(b) }.min { $0.radius < $1.radius }
                }
            }
        }
        if wants("light") {
        await Bench.run("all-time stats, 10k light drives", reps: 3) { let (s, _) = try await AllSessionsStatsActor(modelContainer: big).buildSnapshots(); _ = CachedStats.build(from: s) }
        await Bench.run("map: load all drives, 10k light drives", reps: 3) { _ = try await AllDrivesMapDataActor(modelContainer: big).fetchSnapshots() }
        }
        guard wants("single") || suite == "scrub" else { return }

        // Typical 20-minute-ish drives, and the longest one.
        let ctx = ModelContext(lib); ctx.autosaveEnabled = false
        let typical = scenarios.filter { $0.edgeCase == "none" && (1100...1500).contains($0.durationSeconds) }.prefix(12)
        func fetch(_ s: Scenario, _ c: ModelContext) throws -> DriveSession {
            let t = GeneratedDrive.reference.addingTimeInterval(-Double(s.startOffsetSeconds)); var f = FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == t }); f.fetchLimit = 1
            return try c.fetch(f)[0]
        }
        let ds = try typical.map { try fetch($0, ctx) }; let d = ds[0]
        await Bench.run("settings: recompute 12 drives", reps: 3) {
            for x in ds { x.recompute(hardThreshold: 0.3, surfaceThreshold: 0.4, autoSmooth: true, smoothWindowSeconds: 0.5, suppressVertical: true); x.recomputeSurfaceEvents(threshold: 0.4) }
        }
        let ids = ds.map(\.persistentModelID)
        await Bench.run("map zoom: detail routes for 12 drives", reps: 5) { for id in ids { _ = await DriveRouteDetailActor(modelContainer: lib).fetchRoute(id: id, maxPoints: 1200) } }
        await Bench.run("split a drive (both halves)", reps: 5) { _ = DriveSession(splitting: d, at: 600, isFirst: true); _ = DriveSession(splitting: d, at: 600, isFirst: false) }
        await Bench.run("open drive detail: first frame", reps: 7) { renderInWindow(NavigationStack { DriveSessionView(session: d) }.modelContainer(lib)) }
        let track = d.routePoints
        await Bench.run("scrub: per-tick data work, 20 min drive", reps: 50) {
            let sp = track.map { $0.speedMps * 3.6 }; let al = smoothElevationGlitches(track.map { $0.altitudeM })
            Bench.use(sp.max()); Bench.use(al.contains { $0 != 0 }); Bench.use((al.min(), al.max())); Bench.use(sp); Bench.use(al)
        }
        var f: Double? = 0.4; let fb = Binding(get: { f }, set: { f = $0 }); let spd = d.speedsKph
        await Bench.run("scrub: speed chart redraw", reps: 15) { f = Double.random(in: 0...1); renderInWindow(ScrubSpeedChart(data: spd, scrubFraction: fb)) }
        let live = LiveFraction(); await timeScrub(LiveChart(model: live, data: spd)) { live.value = $0 }
        if suite == "scrub" { return }
        let samples = (0..<300).map { AccelerationSample(id: $0, elapsedSeconds: Double($0) / 20, forward: sin(Double($0) / 9) * 0.4, lateral: 0, vertical: 0) }
        await Bench.run("live: one 300-point sensor strip redraw", reps: 15) { renderInWindow(AccelStrip(title: "x", samples: samples, value: \.forward)) }
        let g = GeneratedDrive(scenarios.first { $0.durationSeconds >= 7200 && $0.edgeCase == "none" }!, maxSeconds: 7200)
        await Bench.run("recording: 2 h crash-safety snapshot", reps: 5, prepare: { () -> (ModelContext, DriveSession) in let c = ModelContext(lib); c.autosaveEnabled = false; let x = DriveSession(); x.isDraft = true; c.insert(x); try c.save(); return (c, x) }) { c, x in
            x.routeLatitudes = g.lats; x.routeLongitudes = g.lons; x.routeSpeeds = g.speeds; x.routeAltitudes = g.alts
            x.rawFwd = g.fwd; x.rawLat = g.lat; x.rawVert = g.vert; x.ggScatterLat = g.ggLat; x.ggScatterFwd = g.ggFwd; try c.save()
        }
        let c = ModelContext(lib); for x in try c.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.isDraft })) { c.delete(x) }; try c.save()
    } catch { print("BENCHFAIL|fatal|\(error)") }
}


@MainActor private func arrays(_ d: DriveSession) -> String {
    [Digest.of(d.routeLatitudes), Digest.of(d.routeLongitudes), Digest.of(d.routeSpeeds), Digest.of(d.routeAltitudes), Digest.of(d.rawFwd), Digest.of(d.rawLat),
     Digest.of(d.rawVert), Digest.of(d.ggScatterLat), Digest.of(d.ggScatterFwd), Digest.of(d.peakEventTypes), Digest.of(d.peakEventLats),
     Digest.of(d.peakEventLons), Digest.of(d.peakEventFormatted)].joined(separator: " ")
}

@MainActor func facts(_ lib: ModelContainer, _ scenarios: [Scenario]) async throws -> [String: String] {
    var out: [String: String] = [:]
    for (i, s) in scenarios.enumerated() {
        try autoreleasepool {
            let c = ModelContext(lib); c.autosaveEnabled = false
            let t = GeneratedDrive.reference.addingTimeInterval(-Double(s.startOffsetSeconds))
            let d = try c.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == t }))[0]
            out["recording/\(i)"] = arrays(d); out["original arrays/\(i)"] = arrays(d)
            out["detail/\(i)"] = [Digest.of(d.routePoints.flatMap { [$0.coordinate.latitude, $0.coordinate.longitude, $0.speedMps, $0.altitudeM] }),
                Digest.of(d.peakEventsRestored.map(\.formatted)), Digest.of(d.ggPointsStored.flatMap { [$0.lat, $0.fwd] }),
                Digest.of(smoothElevationGlitches(d.routePoints.map(\.altitudeM)))].joined(separator: " ")
            let n = d.routeLatitudes.count
            if n >= 4 { for first in [true, false] {
                let half = DriveSession(splitting: d, at: n / 3, isFirst: first); half.recompute(hardThreshold: 0.3, surfaceThreshold: 0.4, autoSmooth: true, smoothWindowSeconds: 0.5, suppressVertical: true)
                out["split/\(i)-\(first)"] = scalars(half) + arrays(half)
            } }
            if i + 1 < scenarios.count, d.durationSeconds < 4000, scenarios[i + 1].durationSeconds < 4000 {
                let t2 = GeneratedDrive.reference.addingTimeInterval(-Double(scenarios[i + 1].startOffsetSeconds))
                let e = try c.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == t2 }))[0]
                let m = DriveSession(merging: d, with: e); m.recompute(hardThreshold: 0.3, surfaceThreshold: 0.4, autoSmooth: true, smoothWindowSeconds: 0.5, suppressVertical: true)
                out["merge/\(i)"] = scalars(m) + arrays(m)
            }
            for (k, g) in checkConfigs.enumerated() {
                d.recompute(hardThreshold: g.hard, surfaceThreshold: g.surface, autoSmooth: g.smooth, smoothWindowSeconds: g.window, suppressVertical: g.suppress)
                d.recomputeSurfaceEvents(threshold: g.surface)
                out["recompute/\(i)-\(k)"] = scalars(d) + arrays(d)
            }
        }
    }
    let c = ModelContext(lib); let locations = try c.fetch(FetchDescriptor<NamedLocation>())
    let (snaps, _) = try await AllSessionsStatsActor(modelContainer: lib).buildSnapshots()
    let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
    let json = try JSONSerialization.jsonObject(with: enc.encode(CachedStats.build(from: snaps))) as! [String: Any]
    for (k, v) in json { out["stats/\(k)"] = "\(v)" }
    var hits = checkQueries.map { _ in [Int]() }
    for (i, s) in scenarios.enumerated() {
        try autoreleasepool {
            let c = ModelContext(lib); let t = GeneratedDrive.reference.addingTimeInterval(-Double(s.startOffsetSeconds))
            let d = try c.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == t }))[0]
            let label = d.routeLabel?.lowercased() ?? "", date = d.startDate.formatted(date: .abbreviated, time: .shortened).lowercased()
            for (q, query) in checkQueries.enumerated() where label.contains(query.lowercased()) || date.contains(query.lowercased()) { hits[q].append(i) }
            if d.routeLatitudes.count >= 2 {
                let ends = [0, d.routeLatitudes.count - 1].map { CLLocationCoordinate2D(latitude: d.routeLatitudes[$0], longitude: d.routeLongitudes[$0]) }
                out["places/\(i)"] = ends.map { e in locations.filter { $0.contains(e) }.min { $0.radius < $1.radius }?.name ?? "-" }.joined(separator: ">")
            }
        }
    }
    for (q, query) in checkQueries.enumerated() { out["search/\(query)"] = Digest.of(hits[q].sorted()) }
    let detail = DriveRouteDetailActor(modelContainer: lib)
    for (i, s) in scenarios.enumerated() where i % 5 == 0 {
        let t = GeneratedDrive.reference.addingTimeInterval(-Double(s.startOffsetSeconds))
        let id = try ModelContext(lib).fetchIdentifiers(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == t }))[0]
        out["map route/\(i)"] = Digest.of(await detail.fetchRoute(id: id, maxPoints: 1200) ?? [])
    }
    return out
}
