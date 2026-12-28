//
//  DriveSession.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import CoreLocation
import Foundation
import SwiftData

extension Int {
    var formattedBytes: String {
        if self < 1_024 { return "\(self) B" }
        if self < 1_024 * 1_024 { return String(format: "%.1f KB", Double(self) / 1_024) }
        return String(format: "%.1f MB", Double(self) / (1_024 * 1_024))
    }
}

@Model
final class DriveSession {

    // MARK: Time
    var startDate: Date = Date()
    var durationSeconds: Double = 0
    var stoppingTimeSeconds: Double = 0
    var stopCount: Int = 0

    // MARK: Distance
    var totalDistanceM: Double = 0

    // MARK: Speed
    var maxSpeedMps: Double = 0
    var avgSpeedMps: Double = 0
    var avgMovingSpeedMps: Double = 0

    // MARK: Longitudinal
    var peakForward: Double = 0
    var peakBraking: Double = 0
    var avgLongitudinalAbs: Double = 0
    var rmsForward: Double = 0
    var hardAccelCount: Int = 0
    var hardBrakingCount: Int = 0
    var peakJerkForward: Double = 0
    var peakJerkBraking: Double = 0
    var avgJerkLongitudinalAbs: Double = 0

    // MARK: Lateral
    var peakRight: Double = 0
    var peakLeft: Double = 0
    var avgLateralAbs: Double = 0
    var rmsLateral: Double = 0
    var hardCorneringCount: Int = 0
    var peakJerkRight: Double = 0
    var peakJerkLeft: Double = 0
    var avgJerkLateralAbs: Double = 0

    // MARK: Vertical
    var peakUp: Double = 0
    var peakDown: Double = 0
    var avgVerticalAbs: Double = 0
    var rmsVertical: Double = 0
    var peakJerkUp: Double = 0
    var peakJerkDown: Double = 0
    var avgJerkVerticalAbs: Double = 0

    // MARK: Net
    var peakNetAccel: Double = 0
    var avgNetAccel: Double = 0
    var rmsNet: Double = 0
    var peakNetJerk: Double = 0
    var avgNetJerk: Double = 0

    // MARK: Surface events
    var surfaceEventCount: Int = 0

    // MARK: Smoothness score (0–100)
    var smoothnessScore: Double = 0

    // MARK: Original recording arrays — READ-ONLY LEGACY
    // Drives recorded before the packed format keep their data here untouched. SwiftData ignores
    // .externalStorage on arrays and stores them inline at ~20 bytes per element, so never read
    // these directly and never fetch many DriveSessions at once: use `route` / `sensors` / `events`
    // for one drive and DriveLibrary for lists. New drives leave them empty.
    @Attribute(.externalStorage) var routeLatitudes: [Double] = []
    @Attribute(.externalStorage) var routeLongitudes: [Double] = []
    @Attribute(.externalStorage) var routeSpeeds: [Double] = []
    @Attribute(.externalStorage) var routeAltitudes: [Double] = []

    // MARK: Place names (reverse-geocoded after save)
    var startPlaceName: String?
    var endPlaceName: String?

    // MARK: g-g scatter (parallel arrays — external storage)
    @Attribute(.externalStorage) var ggScatterLat: [Double] = []
    @Attribute(.externalStorage) var ggScatterFwd: [Double] = []

    // MARK: Raw pre-smoothing 10 Hz samples (Float for compactness — used for recomputation)
    @Attribute(.externalStorage) var rawFwd: [Float] = []
    @Attribute(.externalStorage) var rawLat: [Float] = []
    @Attribute(.externalStorage) var rawVert: [Float] = []

    // MARK: Peak event annotations (parallel arrays — type raw value, lat, lon, formatted string)
    @Attribute(.externalStorage) var peakEventTypes: [Int] = []
    @Attribute(.externalStorage) var peakEventLats: [Double] = []
    @Attribute(.externalStorage) var peakEventLons: [Double] = []
    @Attribute(.externalStorage) var peakEventFormatted: [String] = []

    // MARK: Lap splits (seconds per lap, empty when no circuit was detected)
    var lapSplitSeconds: [Double] = []

    // MARK: Drive mode (0 = normal, 1 = offroad, 2 = racing, 3 = auto-generated)
    var driveModeRaw: Int = 0

    // MARK: Trip membership
    var trip: Trip?

    // MARK: Draft flag — true while a recording is in progress; cleared on finalize/recovery
    var isDraft: Bool = false
    // Which install is recording this draft, and when it last snapshotted. Drafts sync to the
    // user's other devices, so crash recovery must only finalize its own drafts (or ones whose
    // recorder has clearly gone away) — never a drive still in progress on another phone.
    var draftDeviceID: String? = nil
    var draftUpdatedAt: Date? = nil

    // MARK: Migration flags
    // arraysMigrated: V2 migration marker (no longer relied upon — re-assigning in place
    //   doesn't force CoreData to externalize data; kept so existing records aren't broken).
    var arraysMigrated: Bool = false
    // arraysExternalized: V3 migration marker. false = arrays still in inline SQLite BLOBs
    //   and must be rebuilt via BlobMigration before @Query can safely load this session.
    //   Set true only when a session is written fresh (new insert) with external storage.
    var arraysExternalized: Bool = false

    // Set by earlier versions once a session had the latest surface-event pass. Current value lives
    // on DriveRecording.
    var surfaceEventsVersion: Int = 0
    static let currentSurfaceEventsVersion = 1

    // MARK: Packed recording
    // To-many because two devices can each upgrade the same drive before syncing; `recording` picks one.
    @Relationship(deleteRule: .cascade, inverse: \DriveRecording.drive)
    var recordings: [DriveRecording]? = nil

    // Covers every light column, so SQLite can list drives without touching the rows themselves
    // (which, for older drives, contain the full original arrays).
    #Index<DriveSession>([\.isDraft], [
        \.startDate, \.durationSeconds, \.stoppingTimeSeconds, \.totalDistanceM, \.stopCount,
        \.maxSpeedMps, \.avgSpeedMps, \.avgMovingSpeedMps, \.smoothnessScore,
        \.hardAccelCount, \.hardBrakingCount, \.hardCorneringCount, \.surfaceEventCount,
        \.peakNetAccel, \.peakForward, \.peakBraking, \.peakRight, \.peakLeft, \.rmsNet, \.peakNetJerk,
        \.driveModeRaw, \.startPlaceName, \.endPlaceName, \.isDraft,
    ])

    // MARK: Compact thumbnail polyline
    // Pre-decimated Float32 lat/lon pairs (~400 B), stored inline in SQLite so
    // RouteThumbnailView never loads the full external route arrays just to draw a thumbnail.
    var thumbnailPolyline: Data? = nil

    // Empty init used by SessionRecorder to create a placeholder draft at recording start.
    // All stored properties initialize to their declared defaults.
    init() {}

    init(result: SessionResult) {
        apply(result: result)
    }

    // Overwrites all stored fields from a SessionResult. Used both by init(result:) and by
    // SessionRecorder.finalize to update a live draft without reinserting a new row.
    func apply(result: SessionResult) {
        let s = result.stats
        startDate = s.startDate
        durationSeconds = s.durationSeconds
        stoppingTimeSeconds = s.stoppingTimeSeconds
        stopCount = s.stopCount
        totalDistanceM = s.totalDistanceM
        maxSpeedMps = s.maxSpeedMps
        avgSpeedMps = s.avgSpeedMps
        avgMovingSpeedMps = s.avgMovingSpeedMps
        peakForward = s.peakForward
        peakBraking = s.peakBraking
        avgLongitudinalAbs = s.avgLongitudinalAbs
        rmsForward = s.rmsForward
        hardAccelCount = s.hardAccelCount
        hardBrakingCount = s.hardBrakingCount
        peakJerkForward = s.peakJerkForward
        peakJerkBraking = s.peakJerkBraking
        avgJerkLongitudinalAbs = s.avgJerkLongitudinalAbs
        peakRight = s.peakRight
        peakLeft = s.peakLeft
        avgLateralAbs = s.avgLateralAbs
        rmsLateral = s.rmsLateral
        hardCorneringCount = s.hardCorneringCount
        peakJerkRight = s.peakJerkRight
        peakJerkLeft = s.peakJerkLeft
        avgJerkLateralAbs = s.avgJerkLateralAbs
        peakUp = s.peakUp
        peakDown = s.peakDown
        avgVerticalAbs = s.avgVerticalAbs
        rmsVertical = s.rmsVertical
        peakJerkUp = s.peakJerkUp
        peakJerkDown = s.peakJerkDown
        avgJerkVerticalAbs = s.avgJerkVerticalAbs
        peakNetAccel = s.peakNetAccel
        avgNetAccel = s.avgNetAccel
        rmsNet = s.rmsNet
        peakNetJerk = s.peakNetJerk
        avgNetJerk = s.avgNetJerk
        surfaceEventCount = s.surfaceEventCount
        updateScore()
        route = RouteSamples(track: result.track)
        sensors = SensorSamples(fwd: result.rawFwd, lat: result.rawLat, vert: result.rawVert,
                                ggLat: result.ggSamples.map(\.lat), ggFwd: result.ggSamples.map(\.fwd))
        events = EventSamples(types: result.peakEvents.map { $0.type.rawValue },
                              lats: result.peakEvents.map { $0.coordinate.latitude },
                              lons: result.peakEvents.map { $0.coordinate.longitude },
                              text: result.peakEvents.map { $0.formatted })
        setLapSplits(result.lapSplits)
        refreshThumbnail()
        arraysMigrated = true
        arraysExternalized = true
    }

    // MARK: - Merge initializer

    /// The combined drive with its final stats. Without raw samples for both halves the stats stay
    /// the combination of the two; recomputing would drop the events of the half that has none.
    static func merged(_ a: DriveSession, _ b: DriveSession, _ settings: AnalysisSettings) -> DriveSession {
        let merged = DriveSession(merging: a, with: b)
        if a.sensors.fwd.isEmpty == b.sensors.fwd.isEmpty {
            merged.recompute(settings)
            merged.finishSurfaceEvents(threshold: settings.surfaceThreshold)
        }
        return merged
    }

    /// Creates a combined session from two sessions recorded on the same trip. Its averages are
    /// only estimates; use `merged` for accurate ones.
    init(merging a: DriveSession, with b: DriveSession) {
        let first  = a.startDate <= b.startDate ? a : b
        let second = a.startDate <= b.startDate ? b : a

        let firstEnd  = first.startDate.addingTimeInterval(first.durationSeconds)
        let gapSecs   = max(0, second.startDate.timeIntervalSince(firstEnd))
        let totalDist = first.totalDistanceM + second.totalDistanceM
        let totalDur  = second.startDate.timeIntervalSince(first.startDate) + second.durationSeconds
        let totalStop = first.stoppingTimeSeconds + second.stoppingTimeSeconds + gapSecs
        let movingDur = max(1, totalDur - totalStop)

        // Time
        startDate           = first.startDate
        durationSeconds     = totalDur
        stoppingTimeSeconds = totalStop
        stopCount           = first.stopCount + second.stopCount + 1

        // Distance & speed
        totalDistanceM      = totalDist
        maxSpeedMps         = max(first.maxSpeedMps, second.maxSpeedMps)
        avgSpeedMps         = totalDur > 0 ? totalDist / totalDur : 0
        avgMovingSpeedMps   = totalDist / movingDur

        let r1 = first.route, r2 = second.route
        route = RouteSamples(lats: r1.lats + r2.lats, lons: r1.lons + r2.lons,
                             speeds: r1.speeds + r2.speeds, alts: r1.alts + r2.alts)
        refreshThumbnail()

        // Place names
        startPlaceName      = first.startPlaceName
        endPlaceName        = second.endPlaceName

        // Raw samples (recompute() derives all acceleration stats from these) and annotations
        let s1 = first.sensors, s2 = second.sensors
        sensors = SensorSamples(fwd: s1.fwd + s2.fwd, lat: s1.lat + s2.lat, vert: s1.vert + s2.vert,
                                ggLat: s1.ggLat + s2.ggLat, ggFwd: s1.ggFwd + s2.ggFwd)
        let e1 = first.events, e2 = second.events
        events = EventSamples(types: e1.types + e2.types, lats: e1.lats + e2.lats,
                              lons: e1.lons + e2.lons, text: e1.text + e2.text)

        // Lap splits (per-lap durations — concatenate directly)
        setLapSplits(first.lapSplitSeconds + second.lapSplitSeconds)

        // Seed peak stats — recompute() will replace the ones it covers
        peakForward     = max(first.peakForward,  second.peakForward)
        peakBraking     = min(first.peakBraking,  second.peakBraking)
        peakRight       = max(first.peakRight,    second.peakRight)
        peakLeft        = min(first.peakLeft,     second.peakLeft)
        peakUp          = max(first.peakUp,       second.peakUp)
        peakDown        = min(first.peakDown,     second.peakDown)
        peakNetAccel    = max(first.peakNetAccel, second.peakNetAccel)
        peakJerkForward = max(first.peakJerkForward,  second.peakJerkForward)
        peakJerkBraking = min(first.peakJerkBraking,  second.peakJerkBraking)
        peakJerkRight   = max(first.peakJerkRight,    second.peakJerkRight)
        peakJerkLeft    = min(first.peakJerkLeft,     second.peakJerkLeft)
        peakJerkUp      = max(first.peakJerkUp,       second.peakJerkUp)
        peakJerkDown    = min(first.peakJerkDown,     second.peakJerkDown)
        peakNetJerk     = max(first.peakNetJerk,      second.peakNetJerk)

        // Weighted averages by sample count — recompute() replaces the ones it covers
        let n1 = Double(max(1, s1.fwd.count))
        let n2 = Double(max(1, s2.fwd.count))
        let nT = n1 + n2
        avgLongitudinalAbs     = (first.avgLongitudinalAbs     * n1 + second.avgLongitudinalAbs     * n2) / nT
        avgLateralAbs          = (first.avgLateralAbs          * n1 + second.avgLateralAbs          * n2) / nT
        avgVerticalAbs         = (first.avgVerticalAbs         * n1 + second.avgVerticalAbs         * n2) / nT
        avgNetAccel            = (first.avgNetAccel            * n1 + second.avgNetAccel            * n2) / nT
        rmsForward             = (first.rmsForward             * n1 + second.rmsForward             * n2) / nT
        rmsLateral             = (first.rmsLateral             * n1 + second.rmsLateral             * n2) / nT
        rmsVertical            = (first.rmsVertical            * n1 + second.rmsVertical            * n2) / nT
        rmsNet                 = (first.rmsNet                 * n1 + second.rmsNet                 * n2) / nT
        avgJerkLongitudinalAbs = (first.avgJerkLongitudinalAbs * n1 + second.avgJerkLongitudinalAbs * n2) / nT
        avgJerkLateralAbs      = (first.avgJerkLateralAbs      * n1 + second.avgJerkLateralAbs      * n2) / nT
        avgJerkVerticalAbs     = (first.avgJerkVerticalAbs     * n1 + second.avgJerkVerticalAbs     * n2) / nT
        avgNetJerk             = (first.avgNetJerk             * n1 + second.avgNetJerk             * n2) / nT

        hardAccelCount     = first.hardAccelCount     + second.hardAccelCount
        hardBrakingCount   = first.hardBrakingCount   + second.hardBrakingCount
        hardCorneringCount = first.hardCorneringCount + second.hardCorneringCount
        surfaceEventCount  = first.surfaceEventCount  + second.surfaceEventCount

        driveModeRaw       = first.driveModeRaw == second.driveModeRaw ? first.driveModeRaw : DriveMode.normal.rawValue
        updateScore()
        arraysMigrated     = true
        arraysExternalized = true
    }

    // MARK: - Split initializer

    /// Creates one half of a session split at `routeIndex`. Pass `isFirst: true` for
    /// the earlier portion, `isFirst: false` for the later portion. Call `recompute(…)`
    /// immediately after inserting into the model context to derive accurate stats.
    init(splitting original: DriveSession, at routeIndex: Int, isFirst: Bool) {
        let whole = original.route, raw = original.sensors, marks = original.events
        let routeCount = max(1, whole.count)
        let N          = max(1, min(routeIndex, routeCount - 1))
        let frac       = Double(N) / Double(routeCount)
        let rawN       = raw.fwd.isEmpty ? 0 : Int(frac * Double(raw.fwd.count))
        let ggN        = Int(frac * Double(raw.ggLat.count))
        let dt         = original.durationSeconds / Double(routeCount)

        func part<T>(_ a: [T], _ n: Int) -> [T] { isFirst ? Array(a.prefix(n)) : Array(a.dropFirst(n)) }

        let speeds     = part(whole.speeds, N)
        let dur        = original.durationSeconds * (isFirst ? frac : 1 - frac)
        let dist       = speeds.reduce(0.0, +) * dt
        let stoppedDur = Double(speeds.count { $0 < 0.5 }) * dt
        let firstStops = Int((Double(original.stopCount) * frac).rounded())

        startDate           = isFirst ? original.startDate
                                      : original.startDate.addingTimeInterval(original.durationSeconds * frac)
        durationSeconds     = dur
        stoppingTimeSeconds = min(stoppedDur, dur)
        stopCount           = isFirst ? firstStops : max(0, original.stopCount - firstStops)
        totalDistanceM      = dist
        maxSpeedMps         = speeds.max() ?? 0
        avgSpeedMps         = dur > 0 ? dist / dur : 0
        avgMovingSpeedMps   = dist / max(1, dur - stoppedDur)
        startPlaceName      = isFirst ? original.startPlaceName : nil
        endPlaceName        = isFirst ? nil : original.endPlaceName

        route = RouteSamples(lats: part(whole.lats, N), lons: part(whole.lons, N),
                             speeds: speeds, alts: part(whole.alts, N))
        sensors = SensorSamples(fwd: part(raw.fwd, rawN), lat: part(raw.lat, rawN), vert: part(raw.vert, rawN),
                                ggLat: part(raw.ggLat, ggN), ggFwd: part(raw.ggFwd, ggN))
        var kept = EventSamples()
        for i in 0..<marks.count
        where (DriveSession.nearestRouteIdx(lat: marks.lats[i], lon: marks.lons[i],
                                            lats: whole.lats, lons: whole.lons) < N) == isFirst {
            kept.append(type: marks.types[i], lat: marks.lats[i], lon: marks.lons[i], text: marks.text[i])
        }
        events = kept

        // Acceleration / jerk stats zeroed — recompute() derives them from raw samples
        peakForward = 0; peakBraking = 0; avgLongitudinalAbs = 0; rmsForward = 0
        hardAccelCount = 0; hardBrakingCount = 0
        peakJerkForward = 0; peakJerkBraking = 0; avgJerkLongitudinalAbs = 0
        peakRight = 0; peakLeft = 0; avgLateralAbs = 0; rmsLateral = 0
        hardCorneringCount = 0
        peakJerkRight = 0; peakJerkLeft = 0; avgJerkLateralAbs = 0
        peakUp = 0; peakDown = 0; avgVerticalAbs = 0; rmsVertical = 0
        peakJerkUp = 0; peakJerkDown = 0; avgJerkVerticalAbs = 0
        peakNetAccel = 0; avgNetAccel = 0; rmsNet = 0; peakNetJerk = 0; avgNetJerk = 0
        surfaceEventCount = 0; smoothnessScore = 0
        lapSplitSeconds = []
        driveModeRaw = original.driveModeRaw
        refreshThumbnail()
        arraysMigrated = true
        arraysExternalized = true
    }

    nonisolated private static func nearestRouteIdx(lat: Double, lon: Double,
                                        lats: [Double], lons: [Double]) -> Int {
        guard lats.count == lons.count, !lats.isEmpty else { return 0 }
        var best = 0; var bestDist = Double.infinity
        for j in 0..<lats.count {
            let d = (lat - lats[j]) * (lat - lats[j]) + (lon - lons[j]) * (lon - lons[j])
            if d < bestDist { bestDist = d; best = j }
        }
        return best
    }

    // MARK: - Connecting drive initializer

    /// Creates an auto-generated placeholder drive connecting the end of one session to the
    /// start of another. Route coordinates come from a MapKit directions response.
    /// No sensor data is stored; this drive does not receive a smoothness score.
    init(connectingFrom startCoord: CLLocationCoordinate2D,
         to endCoord: CLLocationCoordinate2D,
         departureDate: Date,
         routeCoordinates: [CLLocationCoordinate2D],
         estimatedDurationSeconds: Double,
         estimatedDistanceM: Double) {
        let avgSpeed = estimatedDistanceM / max(1, estimatedDurationSeconds)
        startDate           = departureDate
        durationSeconds     = estimatedDurationSeconds
        stoppingTimeSeconds = 0
        stopCount           = 0
        totalDistanceM      = estimatedDistanceM
        maxSpeedMps         = avgSpeed
        avgSpeedMps         = avgSpeed
        avgMovingSpeedMps   = avgSpeed
        route               = RouteSamples(lats: routeCoordinates.map { $0.latitude },
                                           lons: routeCoordinates.map { $0.longitude },
                                           speeds: Array(repeating: avgSpeed, count: routeCoordinates.count),
                                           alts: Array(repeating: 0.0, count: routeCoordinates.count))
        sensors             = SensorSamples()
        events              = EventSamples()
        refreshThumbnail()
        driveModeRaw        = DriveMode.autoGenerated.rawValue
        smoothnessScore     = 0
        // All acceleration / jerk / event fields remain at default (0 / [])
        peakForward = 0; peakBraking = 0; avgLongitudinalAbs = 0; rmsForward = 0
        hardAccelCount = 0; hardBrakingCount = 0
        peakJerkForward = 0; peakJerkBraking = 0; avgJerkLongitudinalAbs = 0
        peakRight = 0; peakLeft = 0; avgLateralAbs = 0; rmsLateral = 0
        hardCorneringCount = 0
        peakJerkRight = 0; peakJerkLeft = 0; avgJerkLateralAbs = 0
        peakUp = 0; peakDown = 0; avgVerticalAbs = 0; rmsVertical = 0
        peakJerkUp = 0; peakJerkDown = 0; avgJerkVerticalAbs = 0
        peakNetAccel = 0; avgNetAccel = 0; rmsNet = 0; peakNetJerk = 0; avgNetJerk = 0
        surfaceEventCount = 0
        lapSplitSeconds = []
        arraysMigrated = true
        arraysExternalized = true
    }

    // MARK: Computed helpers

    // MARK: - Compact polyline helpers

    /// Packs up to `maxPoints` decimated lat/lon pairs as Float32 into a small Data blob.
    nonisolated static func encodePolyline(lats: [Double], lons: [Double], maxPoints: Int = 50) -> Data {
        guard lats.count == lons.count, !lats.isEmpty else { return Data() }
        let step = max(1, lats.count / maxPoints)
        var data = Data(capacity: min(maxPoints, lats.count) * MemoryLayout<Float32>.size * 2)
        var i = 0
        while i < lats.count {
            var lat = Float32(lats[i])
            var lon = Float32(lons[i])
            withUnsafeBytes(of: &lat) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &lon) { data.append(contentsOf: $0) }
            i += step
        }
        return data
    }

    /// Decodes a `thumbnailPolyline` blob. Returns an empty array when not set or malformed.
    nonisolated static func decodePolyline(_ data: Data?) -> [CLLocationCoordinate2D] {
        let pairSize = MemoryLayout<Float32>.size * 2
        guard let data, data.count >= pairSize, data.count % pairSize == 0 else { return [] }
        return data.withUnsafeBytes { ptr in
            (0..<(data.count / pairSize)).map { i in
                CLLocationCoordinate2D(
                    latitude: Double(ptr.loadUnaligned(fromByteOffset: i * pairSize, as: Float32.self)),
                    longitude: Double(ptr.loadUnaligned(fromByteOffset: i * pairSize + 4, as: Float32.self)))
            }
        }
    }

    func refreshThumbnail() {
        let r = route
        writableRecording().outline = DriveSession.encodePolyline(lats: r.lats, lons: r.lons)
    }

    // MARK: - Recording access

    /// The packed recording, if this drive has one. Every device picks the same copy, and a copy
    /// without a route never hides one that has it.
    var recording: DriveRecording? {
        recordings?.max {
            (min(1, $0.routePointCount), $0.revision, $1.key) < (min(1, $1.routePointCount), $1.revision, $0.key)
        }
    }

    /// Changes and saves this drive. It is read again first, because saving writes back every value
    /// that was loaded, including ones a background pass has since replaced.
    func edit(_ change: (DriveSession) -> Void) {
        DriveWrites.exclusively {
            guard let context = modelContext else { return }
            let id = persistentModelID
            let descriptor = FetchDescriptor<DriveSession>(predicate: #Predicate { $0.persistentModelID == id })
            guard let current = try? context.fetch(descriptor).first else { return }
            change(current)
            try? context.save()
        }
    }

    private func writableRecording() -> DriveRecording {
        if let recording { return recording }
        let new = DriveRecording()
        recordings = [new]
        return new
    }

    /// GPS samples: the packed copy when present, otherwise the original arrays.
    /// Each read decodes the whole route, so take it once into a local.
    var route: RouteSamples {
        get {
            TrackCodec.route(recording?.packedRoute)
                ?? RouteSamples(lats: routeLatitudes, lons: routeLongitudes, speeds: routeSpeeds, alts: routeAltitudes)
        }
        set { writableRecording().store(newValue) }
    }

    var sensors: SensorSamples {
        get {
            TrackCodec.sensors(recording?.packedSensors)
                ?? SensorSamples(fwd: rawFwd, lat: rawLat, vert: rawVert, ggLat: ggScatterLat, ggFwd: ggScatterFwd)
        }
        set { writableRecording().packedSensors = TrackCodec.encode(newValue) }
    }

    var events: EventSamples {
        get {
            TrackCodec.events(recording?.packedEvents)
                ?? EventSamples(types: peakEventTypes, lats: peakEventLats, lons: peakEventLons, text: peakEventFormatted)
        }
        set { writableRecording().packedEvents = TrackCodec.encode(newValue) }
    }

    /// Laps, with the count mirrored where lists can read it.
    func setLapSplits(_ laps: [Double]) {
        lapSplitSeconds = laps
        writableRecording().lapSplitCount = laps.count
    }

    var routePointCount: Int { recording?.routePointCount ?? 0 }
    var startCoordinate: CLLocationCoordinate2D? { route.start }
    var endCoordinate: CLLocationCoordinate2D? { route.end }

    /// Adds the packed copy for a drive recorded by an earlier version, then applies the latest
    /// surface-event pass to it. The original arrays keep their values. (Linking the new row makes
    /// SwiftData write this one again too, which is most of the one-time cost.)
    func upgradeRecording(surfaceThreshold: Double) {
        if recording?.packedRoute == nil {
            let (route, sensors, events) = (route, sensors, events)
            // iCloud can deliver a drive before its recording. An empty copy made now could be
            // picked over the real one, so wait for it.
            guard route.count > 0 || !sensors.fwd.isEmpty || !sensors.ggLat.isEmpty else { return }
            let new = writableRecording()
            new.store(route)
            new.packedSensors = TrackCodec.encode(sensors)
            new.packedEvents = TrackCodec.encode(events)
            new.outline = thumbnailPolyline ?? DriveSession.encodePolyline(lats: route.lats, lons: route.lons)
            new.lapSplitCount = lapSplitSeconds.count
            new.surfaceEventsVersion = surfaceEventsVersion
        }
        guard let recording, recording.surfaceEventsVersion < Self.currentSurfaceEventsVersion else { return }
        finishSurfaceEvents(threshold: surfaceThreshold)
    }

    /// The surface-event pass, done before a new drive's first save. Otherwise the background
    /// upgrade would load, analyse, and save the drive a second time.
    func finishSurfaceEvents(threshold: Double) {
        recomputeSurfaceEvents(threshold: threshold)
        recording?.surfaceEventsVersion = Self.currentSurfaceEventsVersion
    }

    var movingTimeSeconds: Double { max(0, durationSeconds - stoppingTimeSeconds) }

    var driveMode: DriveMode {
        get { DriveMode(rawValue: driveModeRaw) ?? .normal }
        set { driveModeRaw = newValue.rawValue }
    }

    /// "Suburb → Suburb" label for the route; falls back to nil so callers can use the date.
    var routeLabel: String? {
        guard let start = startPlaceName else { return nil }
        if let end = endPlaceName, end != start {
            return "\(start) → \(end)"
        }
        return start
    }

    /// Approximate storage size, derived from drive duration so it never touches the
    /// external-storage arrays (loading those for every session caused OOM in History).
    /// Route ~1 Hz × 4 arrays × 8 B; raw/gg ~10 Hz × 5 arrays × avg 6 B.
    var estimatedSizeBytes: Int { Self.estimatedSizeBytes(duration: durationSeconds) }

    nonisolated static func estimatedSizeBytes(duration: Double) -> Int {
        Int(max(0, duration)) * 312 + 380   // 312 B/s ≈ route(32) + gg(160) + raw(120)
    }

    /// Re-derives acceleration stats and the smoothness score from the raw samples.
    /// Does nothing for drives stored without raw samples.
    func recompute(_ settings: AnalysisSettings) {
        guard let a = AccelerationSummary(sensors, settings) else { return }
        apply(a)
    }

    func apply(_ a: AccelerationSummary) {
        hardAccelCount = a.hardAccel; hardBrakingCount = a.hardBraking
        hardCorneringCount = a.hardCornering; surfaceEventCount = a.surface
        peakForward = a.peakForward; peakBraking = a.peakBraking; peakRight = a.peakRight; peakLeft = a.peakLeft
        peakUp = a.peakUp; peakDown = a.peakDown; peakNetAccel = a.peakNet
        rmsForward = a.rmsForward; rmsLateral = a.rmsLateral; rmsVertical = a.rmsVertical; rmsNet = a.rmsNet
        avgLongitudinalAbs = a.avgForward; avgLateralAbs = a.avgLateral
        avgVerticalAbs = a.avgVertical; avgNetAccel = a.avgNet
        peakJerkForward = a.jerkForward; peakJerkBraking = a.jerkBraking
        peakJerkRight = a.jerkRight; peakJerkLeft = a.jerkLeft; peakNetJerk = a.jerkNet

        updateScore()
    }

    private func updateScore() {
        guard driveModeRaw != DriveMode.autoGenerated.rawValue else { return }  // never scored
        let movingMin = max(1.0, movingTimeSeconds / 60)
        let hard = Double(hardAccelCount + hardBrakingCount + hardCorneringCount)
        smoothnessScore = max(0, min(100, 100
            - 20 * (hard / movingMin)
            - 30 * min(max(rmsNet, 0), 1)
            - 8  * min(max(peakNetJerk / 10, 0), 1)))
    }

    /// Stopped time and moving speed from the route, for a drive cut off before they were saved.
    func deriveStopsFromRoute() {
        let speeds = route.speeds
        guard stoppingTimeSeconds == 0, !speeds.isEmpty else { return }
        stoppingTimeSeconds = durationSeconds * Double(speeds.count { $0 < 0.5 }) / Double(speeds.count)
        avgMovingSpeedMps = totalDistanceM / max(1, movingTimeSeconds)
    }

    /// Rebuilds surface-event annotations from the stored raw vertical samples.
    func recomputeSurfaceEvents(threshold: Double) {
        let old = events
        let new = old.replacingSurfaceEvents(vertical: sensors.vert, route: route, threshold: threshold)
        if new != old { events = new }
    }
}

extension RouteSamples {
    init(track: [RoutePoint]) {
        self.init(lats: track.map(\.coordinate.latitude), lons: track.map(\.coordinate.longitude),
                  speeds: track.map(\.speedMps), alts: track.map(\.altitudeM))
    }

    /// One point per index present in the position and speed arrays; a missing or short altitude
    /// array reads as sea level.
    var points: [RoutePoint] {
        let hasAlt = alts.count == lats.count
        return (0..<min(lats.count, min(lons.count, speeds.count))).map {
            RoutePoint(coordinate: coordinate(at: $0), speedMps: speeds[$0], altitudeM: hasAlt ? alts[$0] : 0)
        }
    }
}

extension EventSamples {
    var peakEvents: [PeakEvent] {
        (0..<count).compactMap { i in
            PeakEventType(rawValue: types[i]).map {
                PeakEvent(type: $0, coordinate: CLLocationCoordinate2D(latitude: lats[i], longitude: lons[i]), formatted: text[i])
            }
        }
    }
}
