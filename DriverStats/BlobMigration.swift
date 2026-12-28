//
//  BlobMigration.swift
//  DriverStats
//
//  Moves large session arrays from inline SQLite BLOBs to CoreData external file storage.
//
//  Why delete-and-recreate instead of re-assigning in place:
//  CoreData compares old vs new NSData byte-for-byte before marking an attribute dirty.
//  Assigning `s.routeLatitudes = s.routeLatitudes` produces identical bytes, so CoreData
//  skips the write and the data stays inline. A freshly-inserted object has no previous
//  value, so CoreData always writes every attribute on the first save — guaranteeing that
//  @Attribute(.externalStorage) is honoured and the data lands in an external file.
//

import Foundation
import SwiftData

// MARK: - Migration state (observed by ContentView)

@Observable
final class MigrationState {
    /// true once all sessions are confirmed migrated; HistoryView may appear.
    var isComplete: Bool = false
    /// Total sessions that needed migration (informational).
    var total: Int = 0
    /// Sessions processed so far.
    var done: Int = 0
}

// MARK: - Per-session blob migration actor (V3)

/// Rebuilds each session as a brand-new object so CoreData writes its arrays to external
/// storage. Create a new instance per session so the context is released between iterations,
/// keeping peak memory to roughly one session at a time (~2× session array size).
@ModelActor
actor BlobMigrationActor {
    /// Sessions that still need to be rebuilt (arraysExternalized == false).
    func pendingCount() throws -> Int {
        try modelContext.fetchCount(
            FetchDescriptor<DriveSession>(
                predicate: #Predicate { $0.arraysExternalized == false && $0.isDraft == false }
            )
        )
    }

    /// Returns (total non-draft sessions, pending migration, draft sessions with inline blobs).
    /// Draft sessions with arraysExternalized==false are benign — drafts have empty arrays.
    func diagnosticCounts() throws -> (total: Int, pending: Int, draftPending: Int) {
        let total       = try modelContext.fetchCount(
            FetchDescriptor<DriveSession>(predicate: #Predicate { !$0.isDraft })
        )
        let pending     = try pendingCount()
        let draftPending = try modelContext.fetchCount(
            FetchDescriptor<DriveSession>(
                predicate: #Predicate { $0.arraysExternalized == false && $0.isDraft == true }
            )
        )
        return (total: total, pending: pending, draftPending: draftPending)
    }

    /// Marks the first stuck session as arraysExternalized=true WITHOUT rebuilding it, so it
    /// no longer blocks migration of later sessions. Used after migrateOne() throws 3+ times
    /// for the same session (e.g. a corrupt row). Arrays may remain inline for that session.
    func skipFirst() throws {
        var desc = FetchDescriptor<DriveSession>(
            predicate: #Predicate { $0.arraysExternalized == false && $0.isDraft == false }
        )
        desc.fetchLimit = 1
        guard let s = try modelContext.fetch(desc).first else { return }
        s.arraysExternalized = true
        try modelContext.save()
        print("[BlobMigration] skipFirst — stuck session dated \(s.startDate) force-marked as externalized")
    }

    /// Rebuilds one un-externalized session. Returns false when none remain.
    func migrateOne() throws -> Bool {
        var desc = FetchDescriptor<DriveSession>(
            predicate: #Predicate { $0.arraysExternalized == false && $0.isDraft == false }
        )
        desc.fetchLimit = 1
        guard let s = try modelContext.fetch(desc).first else { return false }

        // Copy everything into a fresh object. CoreData writes all attributes of a newly
        // inserted record unconditionally, so @Attribute(.externalStorage) takes effect.
        let n = DriveSession()

        // Scalar fields
        n.startDate              = s.startDate
        n.durationSeconds        = s.durationSeconds
        n.stoppingTimeSeconds    = s.stoppingTimeSeconds
        n.stopCount              = s.stopCount
        n.totalDistanceM         = s.totalDistanceM
        n.maxSpeedMps            = s.maxSpeedMps
        n.avgSpeedMps            = s.avgSpeedMps
        n.avgMovingSpeedMps      = s.avgMovingSpeedMps
        n.peakForward            = s.peakForward
        n.peakBraking            = s.peakBraking
        n.avgLongitudinalAbs     = s.avgLongitudinalAbs
        n.rmsForward             = s.rmsForward
        n.hardAccelCount         = s.hardAccelCount
        n.hardBrakingCount       = s.hardBrakingCount
        n.peakJerkForward        = s.peakJerkForward
        n.peakJerkBraking        = s.peakJerkBraking
        n.avgJerkLongitudinalAbs = s.avgJerkLongitudinalAbs
        n.peakRight              = s.peakRight
        n.peakLeft               = s.peakLeft
        n.avgLateralAbs          = s.avgLateralAbs
        n.rmsLateral             = s.rmsLateral
        n.hardCorneringCount     = s.hardCorneringCount
        n.peakJerkRight          = s.peakJerkRight
        n.peakJerkLeft           = s.peakJerkLeft
        n.avgJerkLateralAbs      = s.avgJerkLateralAbs
        n.peakUp                 = s.peakUp
        n.peakDown               = s.peakDown
        n.avgVerticalAbs         = s.avgVerticalAbs
        n.rmsVertical            = s.rmsVertical
        n.peakJerkUp             = s.peakJerkUp
        n.peakJerkDown           = s.peakJerkDown
        n.avgJerkVerticalAbs     = s.avgJerkVerticalAbs
        n.peakNetAccel           = s.peakNetAccel
        n.avgNetAccel            = s.avgNetAccel
        n.rmsNet                 = s.rmsNet
        n.peakNetJerk            = s.peakNetJerk
        n.avgNetJerk             = s.avgNetJerk
        n.surfaceEventCount      = s.surfaceEventCount
        n.smoothnessScore        = s.smoothnessScore
        n.startPlaceName         = s.startPlaceName
        n.endPlaceName           = s.endPlaceName
        n.lapSplitSeconds        = s.lapSplitSeconds
        n.driveModeRaw           = s.driveModeRaw
        n.isDraft                = false
        n.arraysMigrated         = true
        n.arraysExternalized     = true

        // Array fields — copied to a fresh insert, so CoreData externalizes them on save
        n.routeLatitudes         = s.routeLatitudes
        n.routeLongitudes        = s.routeLongitudes
        n.routeSpeeds            = s.routeSpeeds
        n.routeAltitudes         = s.routeAltitudes
        n.ggScatterLat           = s.ggScatterLat
        n.ggScatterFwd           = s.ggScatterFwd
        n.rawFwd                 = s.rawFwd
        n.rawLat                 = s.rawLat
        n.rawVert                = s.rawVert
        n.peakEventTypes         = s.peakEventTypes
        n.peakEventLats          = s.peakEventLats
        n.peakEventLons          = s.peakEventLons
        n.peakEventFormatted     = s.peakEventFormatted

        // Populate compact thumbnail polyline while arrays are already in memory
        n.thumbnailPolyline = s.thumbnailPolyline
            ?? DriveSession.encodePolyline(lats: n.routeLatitudes, lons: n.routeLongitudes)

        // Preserve trip membership
        n.trip = s.trip

        // Atomic: insert rebuilt session, delete inline-BLOB session, commit together
        modelContext.insert(n)
        modelContext.delete(s)
        try modelContext.save()

        return true
    }
}

// MARK: - Per-session surface-events migration actor

/// Recomputes surface-event annotations one session at a time, resumably.
///
/// Each session's `surfaceEventsVersion` records whether it reflects this pass. Filtering by
/// that version (rather than walking `fetchOffset`, which re-scans everything before it on every
/// call — O(n²) over the library) means a batch can stop after N sessions and pick up exactly
/// where it left off on the next launch, instead of restarting from session 0. Create a fresh
/// instance per session to keep peak memory to ~one session (this still faults in `rawVert` and
/// the route/peak-event arrays, which is why callers must budget how many run per launch rather
/// than draining the whole backlog in one loop).
@ModelActor
actor SurfaceEventsMigrationActor {
    static let currentVersion = 1

    func pendingCount() throws -> Int {
        let version = Self.currentVersion
        return try modelContext.fetchCount(
            FetchDescriptor<DriveSession>(
                predicate: #Predicate { $0.surfaceEventsVersion < version && !$0.isDraft }
            )
        )
    }

    /// Migrates one pending session. Returns false when none remain.
    func migrateOne(threshold: Double) throws -> Bool {
        let version = Self.currentVersion
        var desc = FetchDescriptor<DriveSession>(
            predicate: #Predicate { $0.surfaceEventsVersion < version && !$0.isDraft }
        )
        desc.fetchLimit = 1
        guard let session = try modelContext.fetch(desc).first else { return false }
        if !session.rawVert.isEmpty {
            session.recomputeSurfaceEvents(threshold: threshold)
        }
        session.surfaceEventsVersion = version
        try modelContext.save()
        return true
    }
}
