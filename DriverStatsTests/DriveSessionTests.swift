//
//  DriveSessionTests.swift
//  DriverStatsTests
//
//  One drive at a time: saving, splitting, merging, and choosing between synced copies.
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import Switchback

extension SwitchbackTests {
    @MainActor struct DriveSessionTests {
        @Test func savingARecordingKeepsAllOfIt() throws {
            let store = try TestStore()
            var stats = SessionStats(); stats.startDate = referenceDate; stats.end(); stats.totalDistanceM = 900
            let route = sampleRoute(seconds: 60), s = sampleSensors(seconds: 60)
            let result = SessionResult(
                stats: stats, track: route.points,
                peakEvents: [PeakEvent(type: .peakBraking, coordinate: .init(latitude: 49, longitude: -122), formatted: "-0.60 g")],
                ggSamples: [GGPoint(lat: 0.1, fwd: -0.2)], rawFwd: s.fwd, rawLat: s.lat, rawVert: s.vert, lapSplits: [30, 29.5])
            store.context.insert(DriveSession(result: result))
            try store.context.save()

            let d = try #require(try store.reloaded(referenceDate))
            #expect(d.route == route && d.sensors.fwd == s.fwd && d.sensors.vert == s.vert && d.sensors.ggFwd == [-0.2])
            #expect(d.events.types == [2] && d.events.text == ["-0.60 g"])
            #expect(d.lapSplitSeconds == [30, 29.5] && d.recording?.lapSplitCount == 2)
            #expect(d.recording?.routePointCount == 60 && d.recording?.outline?.isEmpty == false)
            #expect(d.routeLatitudes.isEmpty)   // new drives don't also write the old format
        }

        @Test func anEmptyRecordingCanBeSavedAndShown() throws {
            var stats = SessionStats(); stats.end()
            let d = DriveSession(result: SessionResult(stats: stats, track: [], peakEvents: []))
            #expect(d.route.count == 0 && d.startCoordinate == nil && d.smoothnessScore == 100)
            let detail = DriveDetail(d)
            #expect(detail.track.isEmpty && !detail.hasElevation && detail.speedSeries.points.isEmpty && detail.maxSpeedKph == 0)
        }

        @Test(arguments: [1, 40, 119]) func splittingLosesNoSamples(at index: Int) {
            let whole = makeDrive(seconds: 120, places: ("Home", "Work"))
            let a = DriveSession(splitting: whole, at: index, isFirst: true), b = DriveSession(splitting: whole, at: index, isFirst: false)
            #expect(a.route.count == index && b.route.count == 120 - index)
            #expect(a.route.lats + b.route.lats == whole.route.lats && a.route.speeds + b.route.speeds == whole.route.speeds)
            #expect(a.sensors.fwd + b.sensors.fwd == whole.sensors.fwd && a.sensors.ggLat + b.sensors.ggLat == whole.sensors.ggLat)
            #expect(a.events.count + b.events.count == whole.events.count)
            #expect(abs(a.durationSeconds + b.durationSeconds - 120) < 1e-6 && abs(a.totalDistanceM + b.totalDistanceM - whole.totalDistanceM) < 1e-6)
            #expect(a.stopCount + b.stopCount == whole.stopCount)
            #expect(a.startDate == whole.startDate && abs(b.startDate.timeIntervalSince(a.startDate) - a.durationSeconds) < 1e-3)
            #expect(a.startPlaceName == "Home" && a.endPlaceName == nil && b.startPlaceName == nil && b.endPlaceName == "Work")
        }

        @Test func splittingADriveWithAlmostNoRouteDoesNotCrash() {
            for seconds in [0, 1] {
                let tiny = makeDrive(seconds: seconds)
                let a = DriveSession(splitting: tiny, at: 1, isFirst: true), b = DriveSession(splitting: tiny, at: 1, isFirst: false)
                #expect(a.route.count + b.route.count == seconds)
            }
        }

        @Test func splittingAndMergingKeepTheDriveMode() {
            let trail = makeDrive(seconds: 60), next = makeDrive(start: referenceDate + 120, seconds: 60)
            trail.driveMode = .offroad; next.driveMode = .offroad
            withKnownIssue("Halves of a split drive, and two merged drives of the same mode, go back to Normal") {
                #expect(DriveSession(splitting: trail, at: 30, isFirst: true).driveMode == .offroad)
                #expect(DriveSession(merging: trail, with: next).driveMode == .offroad)
            }
        }

        @Test func mergingJoinsInTimeOrder() {
            let early = makeDrive(seconds: 60, places: ("Home", "Shop")), late = makeDrive(start: referenceDate + 90, seconds: 30, places: ("Shop", "Work"))
            early.setLapSplits([20]); late.setLapSplits([21])
            for m in [DriveSession(merging: early, with: late), DriveSession(merging: late, with: early)] {
                #expect(m.startDate == referenceDate && m.durationSeconds == 120)
                #expect(m.route.count == 90 && m.route.speeds == early.route.speeds + late.route.speeds)
                #expect(m.sensors.fwd.count == 900 && m.events.count == early.events.count + late.events.count)
                #expect(m.stoppingTimeSeconds == early.stoppingTimeSeconds + late.stoppingTimeSeconds + 30)
                #expect(m.stopCount == 5 && m.totalDistanceM == early.totalDistanceM + late.totalDistanceM)
                #expect(m.startPlaceName == "Home" && m.endPlaceName == "Work" && m.lapSplitSeconds == [20, 21] && m.recording?.lapSplitCount == 2)
                #expect(m.hardBrakingCount == 1)   // seeded; recompute() then counts across the joined samples
                m.recompute(AnalysisSettings())
                #expect(m.smoothnessScore > 0 && m.hardBrakingCount == 1)
            }
        }

        @Test func mergingWithADriveThatHasNoRawSamplesKeepsItsEvents() {
            let raw = makeDrive(seconds: 60)
            let noRaw = makeDrive(start: referenceDate + 90, seconds: 60, sensors: SensorSamples())   // "Store raw sensor data" was off
            noRaw.hardBrakingCount = 7
            let merged = DriveSession(merging: raw, with: noRaw)
            #expect(merged.hardBrakingCount == raw.hardBrakingCount + 7)
            merged.recompute(AnalysisSettings())
            withKnownIssue("recompute() replaces the combined stats with those of the half that has samples") {
                #expect(merged.hardBrakingCount == raw.hardBrakingCount + 7)
            }
        }

        @Test func recomputeWithoutSamplesLeavesStatsAlone() {
            let d = makeDrive(seconds: 30, sensors: SensorSamples())
            d.hardAccelCount = 4; d.smoothnessScore = 55
            d.recompute(AnalysisSettings())
            #expect(d.hardAccelCount == 4 && d.smoothnessScore == 55)
        }

        @Test func connectingDriveHasARouteButNoScore() {
            let coords = [CLLocationCoordinate2D(latitude: 49, longitude: -122), .init(latitude: 49.1, longitude: -122)]
            let d = DriveSession(connectingFrom: coords[0], to: coords[1], departureDate: referenceDate, routeCoordinates: coords, estimatedDurationSeconds: 600, estimatedDistanceM: 11_000)
            #expect(d.driveMode == .autoGenerated && d.smoothnessScore == 0 && d.route.count == 2 && d.recording?.outline?.count == 16)
        }

        @Test func routeLabel() {
            let d = DriveSession()
            #expect(d.routeLabel == nil)
            d.endPlaceName = "Work"; #expect(d.routeLabel == nil)
            d.startPlaceName = "Home"; #expect(d.routeLabel == "Home → Work")
            d.endPlaceName = "Home"; #expect(d.routeLabel == "Home")
        }

        // MARK: Copies from other devices

        @Test func everyDevicePicksTheSameCopy() {
            func copy(_ key: String, _ revision: Int) -> DriveRecording { let r = DriveRecording(); r.key = key; r.revision = revision; return r }
            let d = DriveSession()
            for order in [[0, 1, 2], [2, 1, 0], [1, 2, 0]] {
                let copies = [copy("b", 2), copy("a", 2), copy("0", 1)]
                d.recordings = order.map { copies[$0] }
                #expect(d.recording?.key == "a")
            }
        }

        /// iCloud delivers a drive and its recording as separate records, so the drive can be here
        /// alone for a while. Whatever the upgrade does then must not hide the recording later.
        @Test func aRecordingThatSyncsAfterItsDriveIsStillShown() async throws {
            let store = try TestStore(), bare = DriveSession()
            bare.startDate = referenceDate; bare.durationSeconds = 120
            store.context.insert(bare); try store.context.save()
            await StoreMaintenance(container: store.container).upgrade(try await store.summaries(), surfaceThreshold: 0.4)

            let later = ModelContext(store.container), drive = try #require(try later.fetch(FetchDescriptor<DriveSession>()).first)
            let real = DriveRecording(); real.store(sampleRoute(seconds: 120)); real.key = "~"   // loses a tie, as half of random keys do
            later.insert(real); real.drive = drive; try later.save()
            let shown = try #require(try store.reloaded(referenceDate))
            withKnownIssue("The upgrade makes an empty recording for the drive, which can win over the real one") {
                #expect(shown.route.count == 120)
            }
            #expect(shown.recordings?.contains { $0.routePointCount == 120 } == true)   // hidden, not destroyed
        }
    }
}
