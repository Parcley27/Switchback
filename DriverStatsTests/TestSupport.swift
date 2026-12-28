//
//  TestSupport.swift
//  DriverStatsTests
//
//  Throwaway stores, made-up drives, and protection for the few files and settings the app shares.
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import Switchback

/// Parent of every suite. Some tests touch process-wide state (UserDefaults, the stats file), so
/// nothing runs in parallel, and that state is put back once the last test is done.
@Suite(.serialized, .restoresAppState)
enum SwitchbackTests {}

// MARK: - Shared app state

/// Puts back the settings and files that app code under test writes to fixed locations.
struct AppStateRestoring: SuiteTrait, TestScoping {
    private static let keys = [
        "ds.showTestDrives", "ds.deviceID", "ds.hardThreshold", "ds.surfaceThreshold", "ds.autoSmooth",
        "ds.autoSmoothWindow", "ds.suppressVertical", "ds.storeRawData", "ds.recomputePending",
    ]
    private static let statsFile = URL.applicationSupportDirectory.appending(path: "aggregateStats.json")

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let saved = Self.keys.map { ($0, defaults.object(forKey: $0)) }
        let stats = try? Data(contentsOf: Self.statsFile)
        let outcome: Result<Void, any Error>
        do { try await function(); outcome = .success(()) } catch { outcome = .failure(error) }
        // DriveLibrary writes its totals from a detached task, which may still be on its way.
        try? await Task.sleep(for: .seconds(1))
        for (key, value) in saved {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        if let stats { try? stats.write(to: Self.statsFile, options: .atomic) } else { try? FileManager.default.removeItem(at: Self.statsFile) }
        try outcome.get()
    }
}

extension Trait where Self == AppStateRestoring {
    static var restoresAppState: Self { Self() }
}

// MARK: - Stores

/// A SwiftData store in the temporary folder: never the app's own, never synced.
@MainActor
struct TestStore {
    /// Emptied once per run rather than after each test, because the files are still open then.
    private static let root: URL = {
        let url = FileManager.default.temporaryDirectory.appending(path: "SwitchbackTests")
        try? FileManager.default.removeItem(at: url)
        return url
    }()
    static let schema = Schema([Item.self, DriveSession.self, DriveRecording.self, NamedLocation.self, Trip.self])

    static func newURL() throws -> URL {
        let folder = root.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "Drives.store")
    }

    let url: URL
    let container: ModelContainer
    var context: ModelContext { container.mainContext }

    init(at existing: URL? = nil) throws {
        url = try existing ?? Self.newURL()
        container = try ModelContainer(for: Self.schema, configurations: ModelConfiguration(
            schema: Self.schema, url: url, cloudKitDatabase: .none))
    }

    /// Reads through a new context, so only what reached the disk counts.
    func reloaded(_ start: Date) throws -> DriveSession? {
        try ModelContext(container).fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == start })).first
    }
    func count() throws -> Int { try ModelContext(container).fetchCount(FetchDescriptor<DriveSession>()) }
    func summaries() async throws -> [DriveSummary] { try await DriveIndex(storeURL: url).allDrives() }
    /// A library over this store that ignores any test drives installed next to the real app.
    func library() -> DriveLibrary {
        let library = DriveLibrary(container: container)
        library.showTestDrives = false
        return library
    }
}

/// Waits until `done` holds, for work the app does in the background.
@MainActor
func settles(within seconds: Double = 15, _ done: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !done() {
        if Date() > end { return false }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return true
}

// MARK: - Made-up drives

/// 2026-06-15 16:00 UTC, so results never depend on when the tests run.
let referenceDate = Date(timeIntervalSince1970: 1_781_539_200)

/// One GPS point a second heading north-east at 15 m/s, stopping for the first tenth.
func sampleRoute(seconds: Int, lat: Double = 49.0, lon: Double = -122.0) -> RouteSamples {
    var r = RouteSamples()
    for i in 0..<seconds {
        r.lats.append(lat + Double(i) * 0.0001)
        r.lons.append(lon + Double(i) * 0.0001)
        r.speeds.append(i < seconds / 10 ? 0 : 15)
        r.alts.append(100 + Double(i % 50))
    }
    return r
}

/// Ten samples a second of gentle driving, with one hard brake and one bump per minute.
func sampleSensors(seconds: Int) -> SensorSamples {
    var s = SensorSamples()
    for i in 0..<(seconds * 10) {
        let inMinute = i % 600
        s.fwd.append((300..<315).contains(inMinute) ? -0.6 : 0.05)
        s.lat.append(Float(sin(Double(i) / 40) * 0.1))
        s.vert.append(inMinute == 450 ? 0.7 : 0.01)
        if i % 5 == 0 { s.ggLat.append(Double(s.lat[i])); s.ggFwd.append(Double(s.fwd[i])) }
    }
    return s
}

private func fillScalars(_ d: DriveSession, start: Date, route: RouteSamples, seconds: Int, places: (String?, String?)) {
    d.startDate = start
    d.durationSeconds = Double(seconds)
    d.stoppingTimeSeconds = Double(route.speeds.count { $0 < 0.5 })
    d.totalDistanceM = route.speeds.reduce(0, +)
    d.maxSpeedMps = route.speeds.max() ?? 0
    d.avgSpeedMps = d.totalDistanceM / Double(max(1, seconds))
    d.avgMovingSpeedMps = 15
    d.stopCount = 2
    d.startPlaceName = places.0
    d.endPlaceName = places.1
}

/// A finished drive stored the way the current version stores it, with an up-to-date recording.
@MainActor
func makeDrive(start: Date = referenceDate, seconds: Int = 120, places: (String?, String?) = (nil, nil),
               route: RouteSamples? = nil, sensors: SensorSamples? = nil) -> DriveSession {
    let d = DriveSession(), route = route ?? sampleRoute(seconds: seconds)
    fillScalars(d, start: start, route: route, seconds: seconds, places: places)
    d.route = route
    d.sensors = sensors ?? sampleSensors(seconds: seconds)
    d.events = EventSamples(types: [0], lats: [route.lats.last ?? 0], lons: [route.lons.last ?? 0], text: ["54 km/h"])
    d.refreshThumbnail()
    d.recompute(AnalysisSettings())
    d.recomputeSurfaceEvents(threshold: 0.4)
    d.recording?.surfaceEventsVersion = DriveSession.currentSurfaceEventsVersion
    return d
}

/// A drive the way versions before the packed format stored it: plain arrays, no DriveRecording.
@MainActor
func makeOldFormatDrive(start: Date = referenceDate, seconds: Int = 120, places: (String?, String?) = (nil, nil)) -> DriveSession {
    let d = DriveSession(), route = sampleRoute(seconds: seconds), s = sampleSensors(seconds: seconds)
    fillScalars(d, start: start, route: route, seconds: seconds, places: places)
    d.routeLatitudes = route.lats; d.routeLongitudes = route.lons; d.routeSpeeds = route.speeds; d.routeAltitudes = route.alts
    d.rawFwd = s.fwd; d.rawLat = s.lat; d.rawVert = s.vert; d.ggScatterLat = s.ggLat; d.ggScatterFwd = s.ggFwd
    d.peakEventTypes = [0]; d.peakEventLats = [route.lats[seconds - 1]]; d.peakEventLons = [route.lons[seconds - 1]]
    d.peakEventFormatted = ["54 km/h"]
    d.thumbnailPolyline = DriveSession.encodePolyline(lats: route.lats, lons: route.lons)
    d.arraysMigrated = true; d.arraysExternalized = true
    return d
}
