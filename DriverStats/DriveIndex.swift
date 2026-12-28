//
//  DriveIndex.swift
//  DriverStats
//
//  Column-level, read-only access to the drives in the SwiftData store.
//
//  SwiftData can only materialize whole DriveSession rows, recordings included. This opens the same
//  SQLite file through Core Data and selects just the light columns, so listing every drive costs a
//  few hundred bytes per drive. All writes still go through SwiftData.
//

@preconcurrency import CoreData
import CoreLocation
import Foundation
import SwiftData

/// A row's primary key. Used instead of PersistentIdentifier for sets and dictionaries, because an
/// identifier rebuilt from Core Data compares equal to SwiftData's own but hashes differently.
nonisolated struct RowID: Hashable, Sendable {
    let key: Int
    /// Row numbers repeat between the real store and the test store.
    var isTest = false
}

/// Everything about a drive except its recording.
nonisolated struct DriveSummary: Identifiable, Equatable, Sendable {
    var id: RowID
    var tripID: RowID? = nil
    var startDate = Date()
    var durationSeconds = 0.0, stoppingTimeSeconds = 0.0, totalDistanceM = 0.0
    var stopCount = 0
    var maxSpeedMps = 0.0, avgSpeedMps = 0.0, avgMovingSpeedMps = 0.0
    var smoothnessScore = 0.0
    var hardAccelCount = 0, hardBrakingCount = 0, hardCorneringCount = 0, surfaceEventCount = 0
    var peakNetAccel = 0.0, peakForward = 0.0, peakBraking = 0.0, peakRight = 0.0, peakLeft = 0.0
    var rmsNet = 0.0, peakNetJerk = 0.0
    var driveModeRaw = 0, lapSplitCount = 0
    var startPlaceName: String? = nil, endPlaceName: String? = nil
    var isDraft = false
    var thumbnailPolyline: Data? = nil
    var routePointCount = 0
    var startLatitude = 0.0, startLongitude = 0.0, endLatitude = 0.0, endLongitude = 0.0
    var needsUpgrade = false

    var isTest: Bool { id.isTest }
    var driveMode: DriveMode { DriveMode(rawValue: driveModeRaw) ?? .normal }
    var movingTimeSeconds: Double { max(0, durationSeconds - stoppingTimeSeconds) }
    var estimatedSizeBytes: Int { DriveSession.estimatedSizeBytes(duration: durationSeconds) }
    var endDate: Date { startDate.addingTimeInterval(durationSeconds) }
    var startCoordinate: CLLocationCoordinate2D { .init(latitude: startLatitude, longitude: startLongitude) }
    var endCoordinate: CLLocationCoordinate2D { .init(latitude: endLatitude, longitude: endLongitude) }
    var thumbnailCoordinates: [CLLocationCoordinate2D] { DriveSession.decodePolyline(thumbnailPolyline) }

    /// "Suburb → Suburb" label; nil when unnamed so callers can use the date.
    var routeLabel: String? {
        guard let start = startPlaceName else { return nil }
        if let end = endPlaceName, end != start { return "\(start) → \(end)" }
        return start
    }
}

actor DriveIndex {
    private let context: NSManagedObjectContext
    private let storeID: String

    /// Open only after the SwiftData container exists, so any schema migration has already run.
    init(storeURL: URL) throws {
        guard let model = NSManagedObjectModel.makeManagedObjectModel(for: [DriveSession.self, DriveRecording.self, NamedLocation.self, Trip.self, Item.self]) else {
            throw CocoaError(.coreData)
        }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: [
            NSReadOnlyPersistentStoreOption: true,
            NSPersistentHistoryTrackingKey: true,
        ])
        storeID = store.identifier ?? ""
        context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.undoManager = nil
    }

    /// Must all be in DriveSession's covering index; one extra column here makes SQLite read whole rows.
    private static let columns = [
        "startDate", "durationSeconds", "stoppingTimeSeconds", "totalDistanceM", "stopCount",
        "maxSpeedMps", "avgSpeedMps", "avgMovingSpeedMps", "smoothnessScore",
        "hardAccelCount", "hardBrakingCount", "hardCorneringCount", "surfaceEventCount",
        "peakNetAccel", "peakForward", "peakBraking", "peakRight", "peakLeft", "rmsNet", "peakNetJerk",
        "driveModeRaw", "startPlaceName", "endPlaceName", "isDraft",
    ]
    private static let recordingColumns = [
        "drive", "key", "revision", "surfaceEventsVersion", "lapSplitCount", "routePointCount",
        "startLatitude", "startLongitude", "endLatitude", "endLongitude", "outline",
    ]

    /// Every drive (drafts included), newest first.
    func allDrives() throws -> [DriveSummary] {
        let currentSurface = DriveSession.currentSurfaceEventsVersion
        return try context.performAndWait {
            let recordings = try newestRecordings(Self.recordingColumns)
            var trips: [RowID: RowID] = [:]
            for row in try rows("DriveSession", ["trip"], where: NSPredicate(format: "trip != nil")) {
                trips[row.id("rowID")!] = row.id("trip")
            }
            var drives = try rows("DriveSession", Self.columns, newestFirst: true).map { row in
                var d = DriveSummary(id: row.id("rowID")!)
                d.tripID = trips[d.id]
                d.startDate = row["startDate"] as? Date ?? .distantPast
                d.durationSeconds = row.double("durationSeconds"); d.stoppingTimeSeconds = row.double("stoppingTimeSeconds")
                d.totalDistanceM = row.double("totalDistanceM"); d.stopCount = row.int("stopCount")
                d.maxSpeedMps = row.double("maxSpeedMps"); d.avgSpeedMps = row.double("avgSpeedMps")
                d.avgMovingSpeedMps = row.double("avgMovingSpeedMps"); d.smoothnessScore = row.double("smoothnessScore")
                d.hardAccelCount = row.int("hardAccelCount"); d.hardBrakingCount = row.int("hardBrakingCount")
                d.hardCorneringCount = row.int("hardCorneringCount"); d.surfaceEventCount = row.int("surfaceEventCount")
                d.peakNetAccel = row.double("peakNetAccel"); d.peakForward = row.double("peakForward")
                d.peakBraking = row.double("peakBraking"); d.peakRight = row.double("peakRight"); d.peakLeft = row.double("peakLeft")
                d.rmsNet = row.double("rmsNet"); d.peakNetJerk = row.double("peakNetJerk")
                d.driveModeRaw = row.int("driveModeRaw")
                d.startPlaceName = row["startPlaceName"] as? String
                d.endPlaceName = row["endPlaceName"] as? String
                d.isDraft = row.int("isDraft") != 0
                guard let r = recordings[d.id] else { d.needsUpgrade = true; return d }
                d.needsUpgrade = r.int("surfaceEventsVersion") < currentSurface
                d.lapSplitCount = r.int("lapSplitCount"); d.routePointCount = r.int("routePointCount")
                d.startLatitude = r.double("startLatitude"); d.startLongitude = r.double("startLongitude")
                d.endLatitude = r.double("endLatitude"); d.endLongitude = r.double("endLongitude")
                d.thumbnailPolyline = r["outline"] as? Data
                return d
            }
            // Drives waiting for their upgrade still show the thumbnail an earlier version stored.
            if drives.contains(where: { recordings[$0.id] == nil }) {
                var old: [RowID: Data] = [:]
                for row in try rows("DriveSession", ["thumbnailPolyline"], where: NSPredicate(format: "recordings.@count == 0")) {
                    old[row.id("rowID")!] = row["thumbnailPolyline"] as? Data
                }
                for i in drives.indices where recordings[drives[i].id] == nil { drives[i].thumbnailPolyline = old[drives[i].id] }
            }
            return drives
        }
    }

    /// Routes for the given drives, decimated to `maxPoints`. Reads only the packed route column.
    func routes(_ ids: [RowID], maxPoints: Int) throws -> [RowID: [CLLocationCoordinate2D]] {
        try context.performAndWait {
            guard let psc = context.persistentStoreCoordinator else { return [:] }
            let drives = ids.compactMap {
                psc.managedObjectID(forURIRepresentation: URL(string: "x-coredata://\(storeID)/DriveSession/p\($0.key)")!)
            }
            var out = try newestRecordings(["drive", "key", "revision", "routePointCount", "packedRoute"], where: NSPredicate(format: "drive IN %@", drives))
                .compactMapValues { row -> [CLLocationCoordinate2D]? in
                    guard let route = TrackCodec.route(row["packedRoute"] as? Data), route.isLine else { return nil }
                    return route.decimated(maxPoints: maxPoints)
                }
            // Drives waiting for their upgrade have only the outline an earlier version stored.
            if out.count < drives.count {
                let waiting = NSPredicate(format: "SELF IN %@ AND recordings.@count == 0", drives)
                for row in try rows("DriveSession", ["thumbnailPolyline"], where: waiting) {
                    let outline = DriveSession.decodePolyline(row["thumbnailPolyline"] as? Data)
                    if outline.count >= 2 { out[row.id("rowID")!] = outline }
                }
            }
            return out
        }
    }

    // MARK: Rows (call on the context's queue)

    private struct Row {
        let values: NSDictionary
        subscript(_ key: String) -> Any? { values.object(forKey: key) }
        func double(_ key: String) -> Double { (self[key] as? NSNumber)?.doubleValue ?? 0 }
        func int(_ key: String) -> Int { (self[key] as? NSNumber)?.intValue ?? 0 }
        func id(_ key: String) -> RowID? { (self[key] as? NSManagedObjectID).map(DriveIndex.rowID) }
    }

    private nonisolated func rows(_ entity: String, _ columns: [String], where predicate: NSPredicate? = nil, newestFirst: Bool = false) throws -> [Row] {
        let request = NSFetchRequest<NSDictionary>(entityName: entity)
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = [Self.objectIDColumn] + columns as [Any]
        request.predicate = predicate
        if newestFirst { request.sortDescriptors = [NSSortDescriptor(key: "startDate", ascending: false)] }
        return try context.fetch(request).map(Row.init)
    }

    /// One recording per drive, chosen by the same rule as `DriveSession.recording`.
    private nonisolated func newestRecordings(_ columns: [String], where predicate: NSPredicate? = nil) throws -> [RowID: Row] {
        var out: [RowID: Row] = [:]
        for row in try rows("DriveRecording", columns, where: predicate) {
            guard let drive = row.id("drive") else { continue }
            if let old = out[drive] {
                let a = (min(1, old.int("routePointCount")), old.int("revision"), row["key"] as? String ?? "")
                let b = (min(1, row.int("routePointCount")), row.int("revision"), old["key"] as? String ?? "")
                if !(a < b) { continue }
            }
            out[drive] = row
        }
        return out
    }

    // MARK: Identifiers

    private static let objectIDColumn: NSExpressionDescription = {
        let d = NSExpressionDescription()
        d.name = "rowID"; d.expression = .expressionForEvaluatedObject(); d.expressionResultType = .objectIDAttributeType
        return d
    }()

    private nonisolated static func rowID(_ id: NSManagedObjectID) -> RowID {
        RowID(key: Int(id.uriRepresentation().lastPathComponent.dropFirst()) ?? -1)
    }
}

// MARK: - RowID ↔ SwiftData

private nonisolated struct IdentifierCoding: Codable {
    struct Implementation: Codable {
        var primaryKey: String, uriRepresentation: String, isTemporary: Bool, storeIdentifier: String?, entityName: String
    }
    var implementation: Implementation
}

extension PersistentIdentifier {
    /// The row this identifier points to; nil until the model has been saved.
    nonisolated var rowID: RowID? {
        guard let data = try? JSONEncoder().encode(self),
              let coded = try? JSONDecoder().decode(IdentifierCoding.self, from: data).implementation,
              !coded.isTemporary, let key = Int(coded.primaryKey.dropFirst()) else { return nil }
        return RowID(key: key)
    }
}
