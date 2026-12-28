//
//  SessionRecorder.swift
//  DriverStats
//

import Combine
import CoreLocation
import Foundation
import SwiftData

// Manages the lifecycle of an in-progress drive recording in SwiftData.
// A draft DriveSession is inserted at recording start and refreshed every 5 minutes so
// that a crash never loses the whole drive. On Stop, the draft is finalized with the full
// SessionResult. Any orphaned drafts from a prior crash are recovered on next launch.
@MainActor
final class SessionRecorder: ObservableObject {
    private(set) var draft: DriveSession? {
        didSet {
            if let oldValue { Self.running.remove(oldValue.persistentModelID) }
            if let draft { Self.running.insert(draft.persistentModelID) }
        }
    }
    /// Drafts being recorded by this process, in any window, so recovery leaves them alone.
    private static var running: Set<PersistentIdentifier> = []
    private weak var locationRef: LocationManager?
    private weak var motionRef: MotionManager?
    private var contextRef: ModelContext?
    private var snapshotTask: Task<Void, Never>?
    let keepAlive = RecordingKeepAlive()

    private static let snapshotIntervalSeconds: Double = 300

    // A draft from another device is only treated as orphaned once it has gone this long without
    // a snapshot. Far longer than the 5-min snapshot interval, so a phone that is just driving
    // through a dead zone (snapshots saved locally but not yet synced) isn't mistaken for a crash.
    private static let foreignDraftStaleSeconds: Double = 12 * 3600

    // Stable per-install identifier used to tag drafts with the device recording them.
    static let deviceID: String = {
        let key = "ds.deviceID"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    // MARK: - Lifecycle

    // Call immediately after location.startTrack() / motion.startSession().
    func begin(location: LocationManager, motion: MotionManager, context: ModelContext) {
        guard draft == nil else { return }
        locationRef = location
        motionRef = motion
        contextRef = context

        draft = insertDraft(in: context)

        keepAlive.start()
        startSnapshotLoop()
    }

    private func insertDraft(in context: ModelContext) -> DriveSession {
        let session = DriveSession()
        session.startDate = Date()
        session.isDraft = true
        session.draftDeviceID = Self.deviceID
        session.draftUpdatedAt = Date()
        context.insert(session)
        try? context.save()
        return session
    }

    /// The draft, or a new one if its row is gone (deleted on another device). Saving into a
    /// deleted row would silently lose the drive.
    private func savedDraft(in context: ModelContext) -> DriveSession {
        if let draft {
            let id = draft.persistentModelID
            let row = FetchDescriptor<DriveSession>(predicate: #Predicate { $0.persistentModelID == id })
            if (try? ModelContext(context.container).fetchCount(row)) != 0 { return draft }
        }
        let new = insertDraft(in: context)
        draft = new
        return new
    }

    // Cancel the periodic timer before calling motion.endSession() so the last snapshot
    // doesn't race with the final SessionResult build.
    func cancelTimer() {
        snapshotTask?.cancel()
        snapshotTask = nil
    }

    // Apply the final SessionResult to the draft and clear isDraft. Returns the session.
    // Inserts a fresh session if no draft is available.
    func finalize(result: SessionResult, context: ModelContext) -> DriveSession {
        snapshotTask?.cancel()
        snapshotTask = nil
        keepAlive.stop()

        let session = savedDraft(in: context)
        session.apply(result: result)
        session.finishSurfaceEvents(threshold: AnalysisSettings.stored().surfaceThreshold)
        session.isDraft = false
        try? context.save()
        draft = nil
        locationRef = nil
        motionRef = nil
        contextRef = nil
        return session
    }

    // MARK: - Crash recovery

    // Call on app launch (when not actively recording) to finalize any drafts left over
    // from a prior crash. Reads motion settings from UserDefaults to recompute stats.
    func recoverDrafts(context: ModelContext) {
        // Only drafts are loaded. Fetching every drive here used to pull each full recording into
        // memory at launch, over 3 GB for a few hundred drives.
        let descriptor = FetchDescriptor<DriveSession>(predicate: #Predicate { $0.isDraft })
        guard let drafts = try? context.fetch(descriptor), !drafts.isEmpty else { return }
        let staleCutoff = Date().addingTimeInterval(-Self.foreignDraftStaleSeconds)
        let orphans = drafts.filter { session in
            if Self.running.contains(session.persistentModelID) { return false }
            if session.draftDeviceID == Self.deviceID { return true }
            // Another device's draft (or a legacy draft with no stamp): only recover it if
            // its recorder has stopped snapshotting, i.e. that app crashed mid-drive.
            return (session.draftUpdatedAt ?? .distantPast) < staleCutoff
        }
        guard !orphans.isEmpty else { return }
        let settings = AnalysisSettings.stored()
        for orphan in orphans {
            orphan.deriveStopsFromRoute()  // the score depends on moving time
            orphan.recompute(settings)
            orphan.finishSurfaceEvents(threshold: settings.surfaceThreshold)
            orphan.refreshThumbnail()
            orphan.isDraft = false
        }
        try? context.save()
    }

    // MARK: - Private

    private func startSnapshotLoop() {
        snapshotTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.snapshotIntervalSeconds))
                guard !Task.isCancelled else { break }
                self?.snapshot()
            }
        }
    }

    private func snapshot() {
        guard draft != nil,
              let loc = locationRef,
              let mot = motionRef,
              let ctx = contextRef else { return }
        let draft = savedDraft(in: ctx)

        draft.route = RouteSamples(track: loc.trackPoints)

        if let stats = mot.sessionStats {
            draft.startDate       = stats.startDate
            draft.durationSeconds = stats.durationSeconds
            draft.totalDistanceM  = stats.totalDistanceM
            draft.maxSpeedMps     = stats.maxSpeedMps
            draft.avgSpeedMps     = stats.avgSpeedMps
            draft.avgMovingSpeedMps   = stats.avgMovingSpeedMps
            draft.stoppingTimeSeconds = stats.stoppingTimeSeconds
            draft.stopCount           = stats.stopCount
        }

        draft.sensors = SensorSamples(fwd: mot.rawSessionFwd, lat: mot.rawSessionLat, vert: mot.rawSessionVert,
                                      ggLat: mot.ggSamples.map(\.lat), ggFwd: mot.ggSamples.map(\.fwd))
        draft.draftUpdatedAt = Date()

        try? ctx.save()
    }
}
