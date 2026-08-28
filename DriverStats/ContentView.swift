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
    @StateObject private var motion = MotionManager()
    @StateObject private var location = LocationManager()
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

            Tab("History", systemImage: "clock.arrow.circlepath") {
                NavigationStack {
                    // HistoryView must not appear until migration is done: its @Query
                    // would load every session's arrays (inline SQLite BLOBs) at once,
                    // causing an OOM crash. Once migration is complete, all arrays are in
                    // external files and @Query only loads small row metadata.
                    if migration.isComplete {
                        HistoryView()
                    } else {
                        ContentUnavailableView {
                            Label("Preparing History", systemImage: "clock.arrow.circlepath")
                        } description: {
                            Text("Updating drive data for the first time…")
                        }
                    }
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
        .onChange(of: location.lastUpdate) { _, _ in
            motion.updateFromGPS(
                course: location.course,
                speedMps: location.speed,
                accuracyM: location.horizontalAccuracy,
                coordinate: location.coordinate
            )
        }
        .task { await runMigrationIfNeeded() }
    }

    private func runMigrationIfNeeded() async {
        let container = modelContext.container
        do {
            // Always run diagnostics on every launch so we can detect sessions that slipped
            // through a previous migration run (e.g. app killed mid-migration, or the
            // blobMigrationV3Complete flag set prematurely).
            let counts = try await BlobMigrationActor(modelContainer: container).diagnosticCounts()
            print("[BlobMigration] launch diagnostic — non-draft sessions: \(counts.total), pending migration: \(counts.pending), draft-pending (benign): \(counts.draftPending)")

            if counts.pending == 0 {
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

#Preview {
    ContentView()
}
