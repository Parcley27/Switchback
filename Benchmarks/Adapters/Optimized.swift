//  Drives the refactored app code. Every store starts as a copy of the one the ORIGINAL code
//  created, so timings include reading rows that went through the real schema migration.
import CoreLocation
import Foundation
import SwiftData
import SwiftUI

let benchVariant = "optimized"
@MainActor func benchOutline(_ d: DriveSession) -> Data? { d.recording?.outline }
let suite = CommandLine.arguments.first { $0.hasPrefix("suite=") }?.dropFirst(6).description ?? "all"
func wants(_ s: String) -> Bool { suite == "all" || suite == s }

/// Correctness suites edit and erase their stores, so they never share one with the timings.
let storeFolder = ["check", "library", "upgrade", "test-drives"].contains(suite) ? "bench-scratch" : "bench-timing"
@MainActor func storeURL(_ name: String) -> URL { URL.applicationSupportDirectory.appending(path: storeFolder).appending(path: name) }

/// Copies the baseline store (database, WAL, and external blobs) unless a copy already exists.
@MainActor func openStore(_ name: String, fresh: Bool = false) throws -> ModelContainer {
    let fm = FileManager.default, dst = storeURL(name).deletingLastPathComponent(), src = URL.applicationSupportDirectory.appending(path: "bench-baseline")
    try fm.createDirectory(at: dst, withIntermediateDirectories: true)
    let files = try fm.contentsOfDirectory(atPath: src.path).filter { $0.hasPrefix(name) || $0.hasPrefix("." + name.replacingOccurrences(of: ".store", with: "") + "_SUPPORT") }
    if fresh { for f in files { try? fm.removeItem(at: dst.appending(path: f)) } }
    if !fm.fileExists(atPath: storeURL(name).path) { for f in files { try? fm.removeItem(at: dst.appending(path: f)); try fm.copyItem(at: src.appending(path: f), to: dst.appending(path: f)) } }
    let schema = Schema([Item.self, DriveSession.self, DriveRecording.self, NamedLocation.self, Trip.self])
    return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: storeURL(name), cloudKitDatabase: .none))
}

@MainActor func upgraded(_ name: String) async throws -> (ModelContainer, DriveIndex) {
    let c = try openStore(name); let index = try DriveIndex(storeURL: storeURL(name))
    let all = try await index.allDrives()
    if all.contains(where: \.needsUpgrade) {
        let t = Bench.now(); await StoreMaintenance(container: c).upgrade(all, surfaceThreshold: 0.4)
        print("SETUP|\(name) upgraded in \(Double(Bench.now() - t) / 1e9) s"); fflush(stdout)
    }
    return (c, index)
}

@MainActor func drive(_ s: Scenario, _ c: ModelContext) throws -> DriveSession {
    let t = GeneratedDrive.reference.addingTimeInterval(-Double(s.startOffsetSeconds))
    return try c.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == t }))[0]
}

@MainActor func runBenchmarks() async {
    do {
        let scenarios = Scenario.load()
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: "bench-optimized"))  // folder used by earlier versions of this file
        if suite == "look" {
            let fixed = ScrubState(); fixed.fraction = 0.4
            try await saveLook("strip", AccelStrip(title: "Forward", samples: lookSamples, value: \.forward))
            try await saveLook("scrub", ScrubSpeedChart(series: ChartSeries(lookSpeeds), scrub: fixed)); return
        }
        if suite == "check" { try await runChecks(scenarios); return }
        if suite == "library" { try await runLibraryChecks(); return }
        if suite == "make-test-drives" { try makeTestDrives(scenarios); return }
        if suite == "test-drives" { try makeTestDrives(Array(scenarios.prefix(40))); try await runTestDriveChecks(); return }
        if suite == "upgrade" {
            var t = Bench.now(); let c = try openStore("lib100.store", fresh: true); Bench.record("one-time: schema migration, 100 drives", [Double(Bench.now() - t) / 1e6])
            let index = try DriveIndex(storeURL: storeURL("lib100.store"))
            t = Bench.now(); let before = try await index.allDrives(); Bench.record("list 100 drives before upgrade", [Double(Bench.now() - t) / 1e6])
            t = Bench.now(); await StoreMaintenance(container: c).upgrade(before, surfaceThreshold: 0.4); Bench.record("one-time: background upgrade, 100 drives", [Double(Bench.now() - t) / 1e6])
            let left = try await index.allDrives().filter(\.needsUpgrade).count; print("CHECK|drives left to upgrade|\(left)"); return
        }
        if suite.hasPrefix("save") || suite.hasPrefix("citymap") { try await runCity(); return }
        for n in [100, 300] where wants("whole\(n)") {
            let (c, index) = try await upgraded("lib\(n).store")
            await Bench.run("launch: draft recovery, \(n) drives", reps: 15, prepare: { ModelContext(c) }) { SessionRecorder().recoverDrafts(context: $0) }
            await Bench.memory("launch: draft recovery, \(n) drives") { let x = ModelContext(c); let all = try x.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.isDraft })); return (x, all) }
            await Bench.run("all-time stats, \(n) drives", reps: 15) { Bench.use(CachedStats.build(from: try await index.allDrives().filter { !$0.isDraft })) }
            await Bench.run("map: load all drives, \(n) drives", reps: 15) { for d in try await index.allDrives() { Bench.use(d.thumbnailCoordinates) } }
            await Bench.run("named places: re-match \(n) drives", reps: 15, prepare: { ModelContext(c) }) { x in
                let locations = try x.fetch(FetchDescriptor<NamedLocation>())
                for d in try await index.allDrives() where d.routePointCount >= 2 { Bench.use(locations.name(for: d.startCoordinate)); Bench.use(locations.name(for: d.endCoordinate)) }
            }
        }
        if wants("light") {
            let (_, index) = try await upgraded("light10k.store")
            await Bench.run("all-time stats, 10k light drives", reps: 9) { Bench.use(CachedStats.build(from: try await index.allDrives().filter { !$0.isDraft })) }
            await Bench.run("map: load all drives, 10k light drives", reps: 9) { for d in try await index.allDrives() { Bench.use(d.thumbnailCoordinates) } }
            let all = try await index.allDrives()
            await Bench.run("stats arithmetic only, 10k drives", reps: 15) { Bench.use(CachedStats.build(from: all)) }
            await Bench.run("search index build, 10k drives", reps: 5) { Bench.use(SearchText(all, reusing: SearchText())) }
            let text = SearchText(all, reusing: SearchText())
            await Bench.run("search keystroke, 10k drives", reps: 30) { Bench.use(text.matches("park")) }
        }
        guard wants("single") || suite == "scrub" else { return }
        let (lib, index) = try await upgraded("lib300.store")
        let ctx = ModelContext(lib); ctx.autosaveEnabled = false
        let typical = scenarios.filter { $0.edgeCase == "none" && (1100...1500).contains($0.durationSeconds) }.prefix(12)
        let ds = try typical.map { try drive($0, ctx) }; let d = ds[0]
        await Bench.run("settings: recompute 12 drives", reps: 9) { for x in ds { x.recompute(AnalysisSettings()); x.recomputeSurfaceEvents(threshold: 0.4) } }
        let ids = ds.compactMap(\.persistentModelID.rowID)
        await Bench.run("map zoom: detail routes for 12 drives", reps: 15) { Bench.use(try await index.routes(ids, maxPoints: 1200)) }
        await Bench.run("split a drive (both halves)", reps: 15) { _ = DriveSession(splitting: d, at: 600, isFirst: true); _ = DriveSession(splitting: d, at: 600, isFirst: false) }
        await Bench.run("open drive detail: first frame", reps: 7) { renderInWindow(NavigationStack { DriveSessionView(session: d) }.modelContainer(lib)) }
        let detail = DriveDetail(d); _ = (detail.speedSeries, detail.altitudeSeries, detail.hasElevation)
        await Bench.run("scrub: per-tick data work, 20 min drive", reps: 50) {
            Bench.use(DriveDetail.value(detail.speedsKph, at: 0.4)); Bench.use(DriveDetail.value(detail.altitudes, at: 0.4)); Bench.use(detail.coordinate(at: 0.4))
        }
        // Like for like with the baseline: the whole chart is rendered from scratch each time.
        let scrub = ScrubState()
        await Bench.run("scrub: speed chart redraw", reps: 15, note: "from scratch") { scrub.fraction = Double.random(in: 0...1); renderInWindow(ScrubSpeedChart(series: detail.speedSeries, scrub: scrub)) }
        await timeScrub(ScrubSpeedChart(series: detail.speedSeries, scrub: scrub)) { scrub.fraction = $0 }
        if suite == "scrub" { return }
        let samples = (0..<300).map { AccelerationSample(id: $0, elapsedSeconds: Double($0) / 20, forward: sin(Double($0) / 9) * 0.4, lateral: 0, vertical: 0) }
        await Bench.run("live: one 300-point sensor strip redraw", reps: 15) { renderInWindow(AccelStrip(title: "x", samples: samples, value: \.forward)) }
        let g = GeneratedDrive(scenarios.first { $0.durationSeconds >= 7200 && $0.edgeCase == "none" }!, maxSeconds: 7200)
        await Bench.run("recording: 2 h crash-safety snapshot", reps: 7, prepare: { () -> (ModelContext, DriveSession) in let c = ModelContext(lib); c.autosaveEnabled = false; let x = DriveSession(); x.isDraft = true; c.insert(x); try c.save(); return (c, x) }) { c, x in
            x.route = RouteSamples(lats: g.lats, lons: g.lons, speeds: g.speeds, alts: g.alts)
            x.sensors = SensorSamples(fwd: g.fwd, lat: g.lat, vert: g.vert, ggLat: g.ggLat, ggFwd: g.ggFwd); try c.save()
        }
        let c = ModelContext(lib); for x in try c.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.isDraft })) { c.delete(x) }; try c.save()
    } catch { print("BENCHFAIL|fatal|\(error)") }
}

/// Suites save100, save300, citymap: what follows Stop, and the map, with every drive in one city.
@MainActor func runCity() async throws {
    for n in [100, 300] where suite == "save\(n)" || (suite == "citymap" && n == 300) {
        let (lib, _) = try await upgraded("city\(n).store"), c = lib.mainContext; try removeLeftovers(c)
        let library = DriveLibrary(container: lib); library.showTestDrives = false; await library.reload()
        print("SETUP|city\(n)|\(Int(Bench.footprintMB())) MB"); fflush(stdout)
        if suite == "citymap" { await timeMap("map, 300 in one city", AllDrivesMapTabView().environment(library).modelContainer(lib)); return }
        for (label, seconds, reps) in [("30 min drive", 1800, 5), ("2 h drive", 7200, 3)] {
            await Bench.run("\(label): write to the store", reps: 5, prepare: { () -> (SessionResult, SessionRecorder) in
                let r = SessionRecorder(); r.begin(location: LocationManager(), motion: MotionManager(), context: c); return (finishedDrive(seconds: seconds, seed: 7), r)
            }) { result, r in c.delete(r.finalize(result: result, context: c)) }
            try c.save(); await library.reload()
            try await timeSave("\(label) into \(n)", seconds: seconds, reps: reps, screen: { stage, recorder in
                SaveStage(stage: stage) { HistoryView() }.environment(library).environmentObject(recorder).modelContainer(lib)
            }) { result in
                let start = result.stats.startDate
                let saved = { library.drives.first { $0.startDate == start && !$0.isDraft } }
                return SaveSteps(begin: { let r = SessionRecorder(); r.begin(location: LocationManager(), motion: MotionManager(), context: c); return r },
                                 totalsReady: { saved() != nil && library.stats?.driveCount == n + 1 },
                                 allDone: { guard let d = saved(), !d.needsUpgrade, d.startPlaceName != nil else { return false }
                                     return [ColorScheme.light, .dark].allSatisfy { RouteSnapshotCache.shared.hasImage(for: RouteSnapshotCache.key(for: d, colorScheme: $0)) } },
                                 cleanUp: { for d in try c.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate >= start })) { c.delete(d) }; try c.save(); await library.reload() })
            }
        }
    }
}

// MARK: - Equivalence

@MainActor private func arrays(_ d: DriveSession) -> String {
    let r = d.route, s = d.sensors, e = d.events
    return [Digest.of(r.lats), Digest.of(r.lons), Digest.of(r.speeds), Digest.of(r.alts), Digest.of(s.fwd), Digest.of(s.lat), Digest.of(s.vert),
            Digest.of(s.ggLat), Digest.of(s.ggFwd), Digest.of(e.types), Digest.of(e.lats), Digest.of(e.lons), Digest.of(e.text)].joined(separator: " ")
}
@MainActor private func originalArrays(_ d: DriveSession) -> String {
    [Digest.of(d.routeLatitudes), Digest.of(d.routeLongitudes), Digest.of(d.routeSpeeds), Digest.of(d.routeAltitudes), Digest.of(d.rawFwd), Digest.of(d.rawLat),
     Digest.of(d.rawVert), Digest.of(d.ggScatterLat), Digest.of(d.ggScatterFwd), Digest.of(d.peakEventTypes), Digest.of(d.peakEventLats),
     Digest.of(d.peakEventLons), Digest.of(d.peakEventFormatted)].joined(separator: " ")
}

@MainActor func runChecks(_ scenarios: [Scenario]) async throws {
    var out: [String: String] = [:]
    let c0 = try openStore("lib300.store", fresh: true); let index = try DriveIndex(storeURL: storeURL("lib300.store"))
    // Surface events are left alone here so the packed copy can be compared with the originals.
    let settings = checkConfigs.map { AnalysisSettings(hardThreshold: $0.hard, surfaceThreshold: $0.surface, autoSmooth: $0.smooth, smoothWindowSeconds: $0.window, suppressVertical: $0.suppress) }
    for s in scenarios { try autoreleasepool { let c = ModelContext(c0); c.autosaveEnabled = false; let d = try drive(s, c); d.surfaceEventsVersion = 1; d.upgradeRecording(surfaceThreshold: 0.4); try c.save() } }
    for (i, s) in scenarios.enumerated() {
        try autoreleasepool {
            let c = ModelContext(c0); c.autosaveEnabled = false; let d = try drive(s, c)
            guard let r = d.recording, r.packedRoute != nil, r.packedSensors != nil, r.packedEvents != nil else { print("CHECK|not packed|\(i)"); return }
            out["recording/\(i)"] = arrays(d); out["original arrays/\(i)"] = originalArrays(d)
            let v = DriveDetail(d)
            out["detail/\(i)"] = [Digest.of(v.track.flatMap { [$0.coordinate.latitude, $0.coordinate.longitude, $0.speedMps, $0.altitudeM] }),
                Digest.of(v.peakEvents.map(\.formatted)), Digest.of(v.ggSamples.flatMap { [$0.lat, $0.fwd] }), Digest.of(v.altitudes)].joined(separator: " ")
            let n = d.route.count
            if n >= 4 { for first in [true, false] { let half = DriveSession(splitting: d, at: n / 3, isFirst: first); half.recompute(settings[0]); out["split/\(i)-\(first)"] = scalars(half) + arrays(half) } }
            if i + 1 < scenarios.count, d.durationSeconds < 4000, scenarios[i + 1].durationSeconds < 4000 {
                let m = DriveSession(merging: d, with: try drive(scenarios[i + 1], c)); m.recompute(settings[0]); out["merge/\(i)"] = scalars(m) + arrays(m)
            }
            // The baseline fingerprint covers a drive whose thumbnail may be missing; the upgrade fills it in.
            if s.edgeCase == "no_thumbnail" { d.recording?.outline = nil }
            for (k, g) in settings.enumerated() { d.recompute(g); d.recomputeSurfaceEvents(threshold: g.surfaceThreshold); out["recompute/\(i)-\(k)"] = scalars(d) + arrays(d) }
        }
    }
    let all = try await index.allDrives()
    let enc = JSONEncoder()
    var json = try JSONSerialization.jsonObject(with: enc.encode(CachedStats.build(from: all.filter { !$0.isDraft }))) as! [String: Any]
    print("CHECK|drive count|\(json.removeValue(forKey: "driveCount") ?? "?")")
    for (k, v) in json { out["stats/\(k)"] = "\(v)" }
    let position = Dictionary(uniqueKeysWithValues: scenarios.enumerated().map { (Int(GeneratedDrive.reference.addingTimeInterval(-Double($0.element.startOffsetSeconds)).timeIntervalSinceReferenceDate), $0.offset) })
    func scenario(_ d: DriveSummary) -> Int { position[Int(d.startDate.timeIntervalSinceReferenceDate)] ?? -1 }
    let text = SearchText(all, reusing: SearchText())
    for q in checkQueries { out["search/\(q)"] = Digest.of(text.matches(q).map { scenario(all[$0]) }.sorted()) }
    let locations = try ModelContext(c0).fetch(FetchDescriptor<NamedLocation>())
    for d in all where d.routePointCount >= 2 { out["places/\(scenario(d))"] = [d.startCoordinate, d.endCoordinate].map { locations.name(for: $0) ?? "-" }.joined(separator: ">") }
    let sampled = all.filter { scenario($0) % 5 == 0 }; let routes = try await index.routes(sampled.map(\.id), maxPoints: 1200)
    for d in sampled { out["map route/\(scenario(d))"] = Digest.of(routes[d.id] ?? []) }
    try compare(out)
    // Fallback reader and identifier mapping agree with the column reader.
    let slow = try await FallbackReader(modelContainer: c0).allDrives()
    print("CHECK|fallback reader matches|\(slow.sorted { $0.startDate > $1.startDate } == all)")
}

// MARK: - The library end to end, on a store the original code created

@MainActor func runLibraryChecks() async throws {
    func check(_ name: String, _ ok: Bool) { print("CHECK|\(ok ? "pass" : "FAIL")|\(name)"); fflush(stdout) }
    func settle(_ limit: Double = 60, until done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(limit)
        while !done() { if Date() > end { return false }; try? await Task.sleep(for: .milliseconds(50)) }
        return true
    }
    let container = try openStore("lib100.store", fresh: true), library = DriveLibrary(container: container), context = container.mainContext
    library.showTestDrives = false  // this suite counts real drives
    defer { UserDefaults.standard.removeObject(forKey: "ds.showTestDrives") }
    await library.reload()
    check("lists every drive before any upgrade", library.drives.count == 100 && library.isLoaded)
    check("old thumbnails show before the upgrade", library.drives.filter { $0.needsUpgrade && $0.thumbnailPolyline != nil }.count > 80)
    let waiting = library.drives.first { $0.needsUpgrade }
    check("places work for a drive not upgraded yet", waiting.map { library.endpoints(of: $0, in: context) != nil } ?? false)
    check("upgrade runs by itself", await settle { !library.drives.contains(where: \.needsUpgrade) })
    let empty = library.drives.filter { $0.thumbnailCoordinates.count < 2 }.count
    check("only drives without a route lack a thumbnail", empty == library.drives.filter { $0.routePointCount < 2 }.count)

    let a = library.drives[3], b = library.drives[4], c = library.drives[5]
    let trip = Trip(name: "Test"); context.insert(trip)
    for x in [a, b] { library.session(x.id, in: context)?.trip = trip }
    try context.save()
    check("trip shows its drives, oldest first", await settle(5) { library.drives(inTrip: trip).map(\.id) == [b.id, a.id] })
    library.session(a.id, in: context)?.startPlaceName = "Renamed Zebra"; try context.save()
    check("rename reaches list and search", await settle(5) { library.search("zebra").map(\.id) == [a.id] })

    let s = library.session(c.id, in: context)!, wanted = s.route
    let copy = DriveRecording(); copy.store(RouteSamples(lats: [1, 2, 3], lons: [1, 2, 3], speeds: [1, 1, 1], alts: [0, 0, 0])); copy.key = "zzz"; copy.revision = s.recording!.revision
    context.insert(copy); copy.drive = s; try context.save()
    check("a duplicate copy from another device is ignored the same way everywhere", await settle(5) { library.revision > 0 } && s.route == wanted)
    await library.reload()
    check("list and drive agree on which copy to use", library.drives.first { $0.id == c.id }?.routePointCount == s.routePointCount)

    let first = library.session(library.drives[11].id, in: context)!, second = library.session(library.drives[10].id, in: context)!
    let joined = first.route.count + second.route.count
    let merged = DriveSession(merging: first, with: second); merged.recompute(.stored()); context.insert(merged); context.delete(first); context.delete(second); try context.save()
    check("merge replaces two drives with one", await settle(5) { library.drives.count == 99 })
    let fresh = ModelContext(container), start = merged.startDate
    check("merged recording survives a reload from disk", try fresh.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == start })).first?.route.count == joined)

    library.delete([library.drives[0].id, library.drives[1].id], in: context)
    check("delete updates the list at once", library.drives.count == 97)
    try? await Task.sleep(for: .seconds(1))
    check("and stays deleted", library.drives.count == 97)
    let orphans = try ModelContext(container).fetch(FetchDescriptor<DriveRecording>()).filter { $0.drive == nil }.count
    check("deleting a drive removes its packed recording", orphans == 0)
    check("totals match the list", library.stats?.driveCount == 97)

    await StoreMaintenance(container: container).deleteAllDrives()
    check("erase all empties list and store", await settle(10) { library.drives.isEmpty && library.stats?.driveCount == 0 })
    check("no recordings left behind", try ModelContext(container).fetchCount(FetchDescriptor<DriveRecording>()) == 0)
}

// MARK: - Test drives for the real app

/// Writes TestDrives.store. Dates are shifted so the newest drive ended a few hours ago.
@MainActor func makeTestDrives(_ scenarios: [Scenario]) throws {
    for f in ["TestDrives.store", "TestDrives.store-wal", "TestDrives.store-shm", ".TestDrives_SUPPORT"] { try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: f)) }
    let container = try TestDrives.open(), newest = scenarios.map { Double($0.durationSeconds - $0.startOffsetSeconds) }.max()!
    let shift = Date().addingTimeInterval(-3 * 3600).timeIntervalSince(GeneratedDrive.reference.addingTimeInterval(newest))
    for s in scenarios {
        try autoreleasepool {
            let c = ModelContext(container); c.autosaveEnabled = false
            let g = GeneratedDrive(s), d = DriveSession()
            let stopped = Double(g.speeds.count { $0 < 0.5 }), moving = max(1, g.duration - stopped)
            d.startDate = g.start.addingTimeInterval(shift); d.durationSeconds = g.duration; d.stoppingTimeSeconds = min(stopped, g.duration)
            d.totalDistanceM = g.speeds.reduce(0, +); d.maxSpeedMps = g.speeds.max() ?? 0
            d.avgSpeedMps = d.totalDistanceM / max(1, g.duration); d.avgMovingSpeedMps = d.totalDistanceM / moving
            d.stopCount = s.stops; d.driveModeRaw = s.driveMode; d.startPlaceName = s.startPlace; d.endPlaceName = s.endPlace
            d.smoothnessScore = 60 + Double(s.id % 40); d.arraysMigrated = true; d.arraysExternalized = true
            d.route = RouteSamples(lats: g.lats, lons: g.lons, speeds: g.speeds, alts: g.alts)
            d.sensors = SensorSamples(fwd: g.fwd, lat: g.lat, vert: g.vert, ggLat: g.ggLat, ggFwd: g.ggFwd)
            d.events = EventSamples(types: g.evTypes, lats: g.evLats, lons: g.evLons, text: g.evText)
            d.setLapSplits(g.laps); d.refreshThumbnail(); d.recompute(AnalysisSettings()); d.recomputeSurfaceEvents(threshold: 0.4)
            d.recording?.surfaceEventsVersion = DriveSession.currentSurfaceEventsVersion
            c.insert(d); try c.save()
        }
    }
    print("CHECK|test drives written|\(scenarios.count)")
}

@MainActor func runTestDriveChecks() async throws {
    func check(_ name: String, _ ok: Bool) { print("CHECK|\(ok ? "pass" : "FAIL")|\(name)"); fflush(stdout) }
    func settle(_ done: () -> Bool) async -> Bool { for _ in 0..<200 { if done() { return true }; try? await Task.sleep(for: .milliseconds(50)) }; return false }
    UserDefaults.standard.removeObject(forKey: "ds.showTestDrives")
    let container = try openStore("lib100.store", fresh: true), library = DriveLibrary(container: container), context = container.mainContext
    await library.reload(); check("real and test drives are listed together", library.drives.count == 140 && library.stats?.driveCount == 140)
    check("newest first", zip(library.drives, library.drives.dropFirst()).allSatisfy { $0.startDate >= $1.startDate })
    _ = await settle { !library.drives.contains(where: \.needsUpgrade) }
    let test = library.drives.filter(\.isTest), t = test.first { $0.id.key <= 100 && $0.routePointCount > 10 }!, r = library.drives.first { !$0.isTest && $0.id.key == t.id.key }!
    check("same row number opens the right drive in each store", library.session(t.id, in: context)?.startDate == t.startDate && library.session(r.id, in: context)?.startDate == r.startDate)
    let routes = await library.routes([t.id, r.id], maxPoints: 5000)
    check("map routes come from the right store", routes[t.id]?.first?.latitude == t.startLatitude && (r.routePointCount < 2 || routes[r.id]?.first?.latitude == r.startLatitude))
    let own = library.context(for: t.id, default: context); library.session(t.id, in: context)!.startPlaceName = "Testville"; try own.save()
    check("editing a test drive is saved and listed", await settle { library.search("testville").map(\.id) == [t.id] })
    let g = library.drives.first { !$0.isTest && $0.id == r.id }; check("and leaves the real drive alone", g == library.drives.first { $0.id == r.id } && g?.startPlaceName == r.startPlaceName)
    library.delete([t.id], in: context)
    check("deleting a test drive keeps the real one with that number", await settle { library.drives.count == 139 } && library.session(r.id, in: context) != nil)
    let before = try ModelContext(container).fetchCount(FetchDescriptor<DriveSession>())
    library.showTestDrives = false
    check("switching off hides every test drive", await settle { library.drives.count == 100 && library.stats?.driveCount == 100 } && !library.drives.contains(where: \.isTest))
    let again = DriveLibrary(container: container); await again.reload(); check("the switch is remembered", again.drives.count == 100)
    library.showTestDrives = true; check("switching on brings them back", await settle { library.drives.count == 139 })
    check("no test drive entered the real store", before == 100)
    UserDefaults.standard.removeObject(forKey: "ds.showTestDrives")
}
