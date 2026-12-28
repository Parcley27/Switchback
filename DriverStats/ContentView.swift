//
//  ContentView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import CoreLocation
import SwiftData
import SwiftUI

struct ContentView: View {
    @State private var motion = MotionManager()
    @State private var location = LocationManager()
    @StateObject private var recorder = SessionRecorder()
    @State private var isTracking = false
    @Environment(\.modelContext) private var modelContext
    @Environment(MigrationState.self) private var migration

    var body: some View {
        TabView {
            Tab("Record", systemImage: "gauge.with.dots.needle.67percent") {
                NavigationStack {
                    if isTracking {
                        TrackingView(motion: motion, location: location, isTracking: $isTracking)
                    } else {
                        ReadinessView(motion: motion, location: location, isTracking: $isTracking)
                    }
                }
            }

            Tab("Live", systemImage: "waveform.path") {
                NavigationStack {
                    SensorsView(motion: motion, location: location)
                }
            }

            Tab("Map", systemImage: "map") {
                NavigationStack {
                    AllDrivesMapTabView()
                }
            }

            Tab("History", systemImage: "clock.arrow.circlepath") {
                NavigationStack {
                    HistoryView()
                }
            }

            Tab("Settings", systemImage: "gearshape.fill") {
                NavigationStack {
                    SettingsView(motion: motion)
                }
            }
        }
        .tint(.accentColor)
        .environmentObject(recorder)
        .onAppear {
            location.requestPermissionAndStart()
            recorder.recoverDrafts(context: modelContext)
        }
        .syncingGPS(motion: motion, location: location)
        .task {
            await runMigrationIfNeeded()
            // Runs sequentially after blob migration, at default priority, in the SAME task —
            // not a separate `.task(priority: .background)`. Background-QoS work gets starved
            // by iOS whenever the user is actively touching the UI, so a detached background
            // task could still be mid-batch (holding/creating a SwiftData transaction) minutes
            // after launch. Any other actor that then touches the store concurrently (e.g. the
            // History map's fetch) blocks waiting on it, which can't get scheduled either —
            // a priority-inversion deadlock with no crash log, just a silent watchdog kill.
            // Running it here instead means it's a small bounded batch (see
            // SurfaceEventsMigrationActor) that finishes promptly, well before the user can
            // navigate anywhere.
            await runSurfaceEventsMigrationBatch()
        }
    }

    // Migrates a small, bounded batch of sessions per launch (see SurfaceEventsMigrationActor).
    // Never loops over the whole library in one pass — that repeatedly faulted in every
    // session's raw/route arrays in a single launch and was the root cause of the slow cold
    // start this replaced.
    private func runSurfaceEventsMigrationBatch() async {
        let container = modelContext.container
        let threshold = (UserDefaults.standard.object(forKey: "ds.surfaceThreshold") as? Double) ?? 0.4
        let batchSize = 20
        do {
            for _ in 0..<batchSize {
                let more = try await SurfaceEventsMigrationActor(modelContainer: container).migrateOne(threshold: threshold)
                if !more { break }
            }
        } catch {
            print("[SurfaceMigration] error: \(error)")
        }
    }

    private func runMigrationIfNeeded() async {
        let container = modelContext.container
        do {
            // Always run diagnostics on every launch so we can detect sessions that slipped
            // through a previous migration run (e.g. app killed mid-migration, or the
            // blobMigrationV3Complete flag set prematurely).
            let counts = try await BlobMigrationActor(modelContainer: container).diagnosticCounts()
            print("[BlobMigration] launch diagnostic — non-draft sessions: \(counts.total), pending migration: \(counts.pending), draft-pending (benign): \(counts.draftPending)")

            // Inline-blob sessions only exist on the install that recorded them before iCloud sync
            // was enabled. Copies arriving through sync don't need rebuilding, and rebuilding them
            // (delete + re-insert) on a second device would duplicate every drive. So ownership is
            // decided once, on this install's first sync-enabled launch: only an install that
            // already had pending sessions then runs the migration.
            let ownerKey = "ds.ownsLegacyBlobSessions"
            if UserDefaults.standard.object(forKey: ownerKey) == nil {
                UserDefaults.standard.set(counts.pending > 0, forKey: ownerKey)
            }
            let ownsLegacySessions = UserDefaults.standard.bool(forKey: ownerKey)

            if counts.pending == 0 || !ownsLegacySessions {
                // All sessions already externalized. Set the flag if it somehow isn't set.
                if !UserDefaults.standard.bool(forKey: "blobMigrationV3Complete") {
                    UserDefaults.standard.set(true, forKey: "blobMigrationV3Complete")
                }
                migration.isComplete = true
                return
            }

            // Some sessions still have inline blobs. Warn if the "done" flag was set early.
            if UserDefaults.standard.bool(forKey: "blobMigrationV3Complete") {
                print("[BlobMigration] WARNING — fast-path flag was set but \(counts.pending) session(s) still have inline blobs; clearing flag and re-running migration")
                UserDefaults.standard.removeObject(forKey: "blobMigrationV3Complete")
            } else {
                print("[BlobMigration] \(counts.pending) session(s) need migration — starting")
            }

            migration.total = counts.pending
            var done = 0

            // Process one session per actor so the context is released between iterations,
            // keeping peak memory to ~one session at a time. Retry each session up to 3 times
            // before skipping it (skipFirst) so a single corrupt row can't block all others.
            outerLoop: for _ in 0..<counts.pending {
                for attempt in 1...3 {
                    do {
                        let hasMore = try await BlobMigrationActor(modelContainer: container).migrateOne()
                        if !hasMore { break outerLoop }   // no more pending sessions
                        done += 1
                        migration.done = done
                        print("[BlobMigration] \(done)/\(counts.pending)")
                        break   // session migrated; move to next
                    } catch {
                        print("[BlobMigration] error on attempt \(attempt)/3: \(error)")
                        if attempt == 3 {
                            print("[BlobMigration] skipping stuck session after 3 failed attempts")
                            try? await BlobMigrationActor(modelContainer: container).skipFirst()
                        }
                    }
                }
            }

            // Final count to confirm completion. Only set the permanent flag when 0 remain.
            let remaining = try await BlobMigrationActor(modelContainer: container).pendingCount()
            if remaining == 0 {
                UserDefaults.standard.set(true, forKey: "blobMigrationV3Complete")
                print("[BlobMigration] complete — \(done) migrated, 0 remaining; fast-path flag set")
            } else {
                print("[BlobMigration] \(remaining) session(s) still pending after migration — will retry next launch")
            }
        } catch {
            // A fatal error querying the store. Don't set the flag; retry next launch.
            print("[BlobMigration] fatal store error: \(error) — showing History anyway")
        }

        migration.isComplete = true
    }
}

// Isolates the GPS→motion sync side effect so reading `location.lastUpdate` (~1 Hz) creates a
// dependency on this small modifier only, not on ContentView's body — which owns the entire
// TabView and would otherwise re-evaluate on every GPS fix.
private struct GPSToMotionSyncModifier: ViewModifier {
    let motion: MotionManager
    let location: LocationManager

    func body(content: Content) -> some View {
        content
            .onChange(of: location.lastUpdate) { _, _ in
                motion.updateFromGPS(
                    course: location.course,
                    speedMps: location.speed,
                    accuracyM: location.horizontalAccuracy,
                    coordinate: location.coordinate
                )
            }
    }
}

private extension View {
    func syncingGPS(motion: MotionManager, location: LocationManager) -> some View {
        modifier(GPSToMotionSyncModifier(motion: motion, location: location))
    }
}

#Preview {
    ContentView()
}
