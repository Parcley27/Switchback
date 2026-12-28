//
//  RecorderTests.swift
//  DriverStatsTests
//
//  Recording, stopping, and picking up after the app was killed mid-drive.
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import Switchback

extension SwitchbackTests {
    @MainActor struct RecorderTests {
        private func result(seconds: Int = 60) -> SessionResult {
            var stats = SessionStats(); stats.startDate = referenceDate; stats.totalDistanceM = 900; stats.end()
            let s = sampleSensors(seconds: seconds)
            return SessionResult(stats: stats, track: sampleRoute(seconds: seconds).points, peakEvents: [], rawFwd: s.fwd, rawLat: s.lat, rawVert: s.vert)
        }

        /// What the five-minute safety snapshot leaves behind.
        private func draft(device: String?, updated: Date?, start: Date = referenceDate) -> DriveSession {
            let d = DriveSession()
            d.isDraft = true; d.draftDeviceID = device; d.draftUpdatedAt = updated
            d.startDate = start; d.durationSeconds = 120; d.totalDistanceM = 1620; d.maxSpeedMps = 15; d.avgSpeedMps = 13.5
            d.route = sampleRoute(seconds: 120); d.sensors = sampleSensors(seconds: 120)
            return d
        }

        @Test func recordingUsesOneRowFromStartToStop() throws {
            let store = try TestStore(), recorder = SessionRecorder()
            recorder.begin(location: LocationManager(), motion: MotionManager(), context: store.context)
            recorder.begin(location: LocationManager(), motion: MotionManager(), context: store.context)   // a second tap
            let saved = try ModelContext(store.container).fetch(FetchDescriptor<DriveSession>())
            #expect(saved.count == 1 && saved[0].isDraft && saved[0].draftDeviceID == SessionRecorder.deviceID)

            _ = recorder.finalize(result: result(), context: store.context)
            let done = try #require(try store.reloaded(referenceDate))
            #expect(recorder.draft == nil && !done.isDraft && done.route.count == 60)
            #expect(try store.count() == 1)
        }

        /// A new drive is complete after its one save; the background upgrade has nothing to redo.
        @Test func aFinishedDriveNeedsNoSecondPass() async throws {
            let store = try TestStore(), recorder = SessionRecorder()
            recorder.begin(location: LocationManager(), motion: MotionManager(), context: store.context)
            _ = recorder.finalize(result: result(), context: store.context)
            #expect(try await store.summaries().map(\.needsUpgrade) == [false])
            let saved = try #require(try store.reloaded(referenceDate)), before = saved.events
            #expect(before.types.contains(5))   // the bump in the sample data
            saved.recomputeSurfaceEvents(threshold: AnalysisSettings.stored().surfaceThreshold)
            #expect(saved.events == before)
        }

        @Test func stoppingWithoutADraftStillSaves() throws {
            let store = try TestStore()
            _ = SessionRecorder().finalize(result: result(), context: store.context)
            #expect(try store.count() == 1)
            #expect(try store.reloaded(referenceDate)?.isDraft == false)
        }

        @Test func aDriveCutOffByACrashIsRecovered() async throws {
            let store = try TestStore()
            store.context.insert(draft(device: SessionRecorder.deviceID, updated: Date())); try store.context.save()
            SessionRecorder().recoverDrafts(context: ModelContext(store.container))
            let d = try #require(try store.reloaded(referenceDate))
            #expect(!d.isDraft && d.route == sampleRoute(seconds: 120) && d.sensors == sampleSensors(seconds: 120))
            #expect(d.hardBrakingCount == 2 && d.surfaceEventCount == 2 && d.smoothnessScore > 0 && d.recording?.outline?.isEmpty == false)
            #expect(d.durationSeconds == 120 && d.totalDistanceM == 1620)
        }

        @Test func aRecoveredDriveHasItsStopsAndMovingSpeed() throws {
            let store = try TestStore()
            store.context.insert(draft(device: SessionRecorder.deviceID, updated: Date())); try store.context.save()
            SessionRecorder().recoverDrafts(context: ModelContext(store.container))
            let d = try #require(try store.reloaded(referenceDate))
            #expect(d.stoppingTimeSeconds > 0)
            #expect(d.avgMovingSpeedMps > 0)
        }

        @Test func aDriveKilledBeforeTheFirstSnapshotDoesNotStayADraft() throws {
            let store = try TestStore(), empty = DriveSession()
            empty.isDraft = true; empty.draftDeviceID = SessionRecorder.deviceID; empty.startDate = referenceDate
            store.context.insert(empty); try store.context.save()
            SessionRecorder().recoverDrafts(context: ModelContext(store.container))
            #expect(try store.reloaded(referenceDate)?.isDraft != true)
        }

        @Test func anotherPhonesDriveIsLeftAloneUntilItGoesQuiet() throws {
            let store = try TestStore()
            let cases: [(String?, Date?, Bool)] = [
                ("other", Date(), true), ("other", Date() - 11 * 3600, true), ("other", Date() - 13 * 3600, false), (nil, nil, false),
            ]
            for (i, c) in cases.enumerated() { store.context.insert(draft(device: c.0, updated: c.1, start: referenceDate + Double(i) * 600)) }
            try store.context.save()
            SessionRecorder().recoverDrafts(context: ModelContext(store.container))
            for (i, c) in cases.enumerated() { #expect(try store.reloaded(referenceDate + Double(i) * 600)?.isDraft == c.2, "case \(i)") }
        }

        /// iPad can open a second window, which runs the launch-time recovery again.
        @Test func recoveryLeavesARunningRecordingAlone() throws {
            let store = try TestStore(), recorder = SessionRecorder()
            recorder.begin(location: LocationManager(), motion: MotionManager(), context: store.context)
            defer { recorder.keepAlive.stop(); recorder.cancelTimer() }
            SessionRecorder().recoverDrafts(context: ModelContext(store.container))
            let saved = try #require(try ModelContext(store.container).fetch(FetchDescriptor<DriveSession>()).first)
            #expect(saved.isDraft)
        }

        @Test func erasingAllDrivesMidRecordingKeepsTheRecording() async throws {
            let store = try TestStore(), recorder = SessionRecorder()
            recorder.begin(location: LocationManager(), motion: MotionManager(), context: store.context)
            await StoreMaintenance(container: store.container).deleteAllDrives()
            _ = recorder.finalize(result: result(), context: store.context)
            let kept = try store.count()
            #expect(kept == 1)
        }

        /// E.g. deleted from another device while this one is recording it.
        @Test func aDraftWhoseRowIsGoneIsSavedAsANewDrive() throws {
            let store = try TestStore(), recorder = SessionRecorder()
            recorder.begin(location: LocationManager(), motion: MotionManager(), context: store.context)
            let other = ModelContext(store.container)
            try other.fetch(FetchDescriptor<DriveSession>()).forEach(other.delete); try other.save()
            _ = recorder.finalize(result: result(), context: store.context)
            #expect(try store.count() == 1)
            let saved = try #require(try store.reloaded(referenceDate))
            #expect(!saved.isDraft && saved.route.count == 60)
        }

        @Test func deletingTheRunningDriveInHistoryDoesNotLoseIt() async throws {
            let store = try TestStore(), recorder = SessionRecorder(), library = store.library()
            recorder.begin(location: LocationManager(), motion: MotionManager(), context: store.context)
            await library.reload()
            library.delete(Set(library.drives.map(\.id)), in: store.context)
            _ = recorder.finalize(result: result(), context: store.context)
            let kept = try store.count()
            #expect(kept == 1)
        }

        @Test func gpsPointsWithoutAFixAreNotRecorded() async {
            let location = LocationManager()
            location.startTrack()
            func fix(_ lat: Double, accuracy: Double, speed: Double) -> CLLocation {
                CLLocation(coordinate: .init(latitude: lat, longitude: 0), altitude: 5, horizontalAccuracy: accuracy, verticalAccuracy: 1, course: 90, speed: speed, timestamp: Date())
            }
            for f in [fix(1, accuracy: 5, speed: 10), fix(2, accuracy: -1, speed: 10), fix(3, accuracy: 5, speed: -1)] {
                location.locationManager(CLLocationManager(), didUpdateLocations: [f])
            }
            #expect(await settles { location.trackPoints.count == 2 && location.coordinate.latitude == 3 })
            #expect(location.trackPoints.map(\.coordinate.latitude) == [1, 3] && location.trackPoints.map(\.speedMps) == [10, 0])
            location.startTrack()
            #expect(location.trackPoints.isEmpty)
            location.stopTrack()
        }
    }
}
