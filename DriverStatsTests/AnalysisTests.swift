//
//  AnalysisTests.swift
//  DriverStatsTests
//
//  Pure calculations: acceleration stats, surface events, totals, charts, and place matching.
//

import CoreLocation
import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import Switchback

extension SwitchbackTests {
    @MainActor struct AccelerationSummaryTests {
        private func plain(_ change: (inout AnalysisSettings) -> Void = { _ in }) -> AnalysisSettings {
            var s = AnalysisSettings(); s.autoSmooth = false; change(&s); return s
        }
        private func sensors(fwd: [Float], lat: [Float]? = nil, vert: [Float]? = nil) -> SensorSamples {
            let zeros = [Float](repeating: 0, count: fwd.count)
            return SensorSamples(fwd: fwd, lat: lat ?? zeros, vert: vert ?? zeros)
        }

        @Test func noUsableSamplesGivesNothing() {
            #expect(AccelerationSummary(SensorSamples(), AnalysisSettings()) == nil)
            #expect(AccelerationSummary(SensorSamples(fwd: [1, 2], lat: [1], vert: [1, 2]), AnalysisSettings()) == nil)
        }

        @Test func oneSample() throws {
            let a = try #require(AccelerationSummary(sensors(fwd: [0.5]), AnalysisSettings()))
            #expect(a.peakForward == 0.5 && a.peakBraking == 0 && a.hardAccel == 1)
            #expect(a.rmsForward == 0.5 && a.avgNet == 0.5 && a.jerkNet == 0)
        }

        @Test func aHardEventIsCountedOncePerCrossing() throws {
            let a = try #require(AccelerationSummary(
                sensors(fwd: [0.4, 0.4, 0, 0.4, 0, -0.5, -0.5, 0], lat: [0, 0.4, 0, 0, -0.4, 0, 0, 0.4]), plain()))
            #expect(a.hardAccel == 2 && a.hardBraking == 1 && a.hardCornering == 3)
            // Exactly at the threshold is not above it.
            #expect(AccelerationSummary(sensors(fwd: [0.25]), plain { $0.hardThreshold = 0.25 })?.hardAccel == 0)
        }

        @Test func smoothingAveragesTheTrailingWindow() throws {
            let spike = sensors(fwd: [0, 0, 0, 0, 1, 0, 0, 0, 0, 0])
            let smooth = try #require(AccelerationSummary(spike, AnalysisSettings()))   // 0.5 s = 5 samples
            #expect(abs(smooth.peakForward - 0.2) < 1e-9 && smooth.hardAccel == 0)
            #expect(AccelerationSummary(spike, plain())?.peakForward == 1)
        }

        @Test func bumpsCountEvenWhenVerticalIsSuppressed() throws {
            let bump = sensors(fwd: [0, 0, 0, 0], vert: [0, 0.75, 0, -0.75])
            let on = try #require(AccelerationSummary(bump, plain { $0.suppressVertical = true }))
            #expect(on.surface == 2 && on.peakNet == 0 && on.rmsVertical == 0 && on.rmsNet == 0)
            let off = try #require(AccelerationSummary(bump, plain { $0.suppressVertical = false }))
            #expect(off.surface == 2 && off.peakNet == 0.75)
        }

        @Test func suppressedBumpsDoNotRaiseNetJerk() throws {
            let bump = sensors(fwd: [0, 0, 0], vert: [0, 0.75, 0])
            let a = try #require(AccelerationSummary(bump, plain { $0.suppressVertical = true }))
            withKnownIssue("Recomputed jerk includes vertical motion that live recording leaves out") {
                #expect(a.jerkNet == 0)
            }
        }

        @Test func settingsComeFromTheSameKeysTheSlidersWrite() throws {
            let name = "SwitchbackTests.settings", ud = try #require(UserDefaults(suiteName: name))
            defer { ud.removePersistentDomain(forName: name) }
            #expect(AnalysisSettings.stored(in: ud).hardThreshold == 0.3)
            ud.set(0.45, forKey: "ds.hardThreshold"); ud.set(0.7, forKey: "ds.surfaceThreshold")
            ud.set(false, forKey: "ds.autoSmooth"); ud.set(0.9, forKey: "ds.autoSmoothWindow"); ud.set(false, forKey: "ds.suppressVertical")
            let s = AnalysisSettings.stored(in: ud)
            #expect(s.hardThreshold == 0.45 && s.surfaceThreshold == 0.7 && !s.autoSmooth && s.smoothWindowSeconds == 0.9 && !s.suppressVertical)
        }
    }

    @MainActor struct SurfaceEventTests {
        private let old = EventSamples(types: [2, 5], lats: [1, 9], lons: [1, 9], text: ["-0.50 g", "0.99 g"])

        @Test func replacesOnlySurfaceEventsAndPlacesThemAlongTheRoute() {
            let route = sampleRoute(seconds: 11)
            var vertical = [Float](repeating: 0, count: 101)
            vertical[0] = 0.5; vertical[50] = -0.75; vertical[51] = -0.75; vertical[100] = 0.625
            let new = old.replacingSurfaceEvents(vertical: vertical, route: route, threshold: 0.4)
            #expect(new.types == [2, 5, 5, 5])
            #expect(new.lats == [1, route.lats[0], route.lats[5], route.lats[10]])
            #expect(new.text.dropFirst() == ["0.50 g", "0.75 g", "0.62 g"] || new.text.dropFirst() == ["0.50 g", "0.75 g", "0.63 g"])
        }

        @Test func leavesEventsAloneWithoutSamplesOrARoute() {
            #expect(old.replacingSurfaceEvents(vertical: [], route: sampleRoute(seconds: 5), threshold: 0.4) == old)
            #expect(old.replacingSurfaceEvents(vertical: [1, 1], route: sampleRoute(seconds: 1), threshold: 0.4) == old)
            #expect(old.replacingSurfaceEvents(vertical: [1], route: RouteSamples(lats: [1, 2], lons: [1]), threshold: 0.4) == old)
        }

        @Test func unevenEventArraysAreReadSafely() {
            let e = EventSamples(types: [0, 1, 99], lats: [1, 2, 3], lons: [1, 2, 3], text: ["a", "b"])
            #expect(e.peakEvents.map(\.formatted) == ["a", "b"])
            #expect(EventSamples(types: [99], lats: [1], lons: [1], text: ["?"]).peakEvents.isEmpty)
        }
    }

    @MainActor struct LiveStatsTests {
        @Test func ignoresInvalidSpeedAndCountsAStopOnce() {
            var s = SessionStats()
            s.recordSpeed(-1)
            #expect(s.avgSpeedMps == 0)
            for v in [10.0, 20, 0, 0, 5, 0] { s.recordSpeed(v) }
            #expect(s.maxSpeedMps == 20 && s.stopCount == 2)
            #expect(abs(s.avgSpeedMps - 35.0 / 6) < 1e-9 && abs(s.avgMovingSpeedMps - 35.0 / 3) < 1e-9)
        }

        @Test func countsEachHardEventOnce() {
            var s = SessionStats()
            for f in [0.5, 0.5, 0, -0.5, -0.5, 0.5] { s.recordAcceleration(forward: f, lateral: 0, rawVertical: 0, effectiveVertical: 0) }
            #expect(s.hardAccelCount == 2 && s.hardBrakingCount == 1 && s.peakForward == 0.5 && s.peakBraking == -0.5)
            #expect(s.rmsNet > 0 && s.avgVerticalAbs == 0)
        }
    }

    @MainActor struct TotalsTests {
        private func drive(_ id: Int, at date: Date = referenceDate, _ change: (inout DriveSummary) -> Void = { _ in }) -> DriveSummary {
            var d = DriveSummary(id: RowID(key: id)); d.startDate = date; change(&d); return d
        }

        @Test func noDrivesGivesZerosNotInfinities() {
            let s = CachedStats.build(from: [])
            #expect(s.driveCount == 0 && s.avgScore == 0 && s.worstScore == 0 && s.longestDriveKm == 0 && s.shortestDriveKm == 0)
            #expect(s.avgDrivesPerWeek == 0 && s.totalDaysWithDrives == 0 && s.trendScores.isEmpty)
        }

        @Test func sumsAndExtremes() {
            let s = CachedStats.build(from: [
                drive(2, at: referenceDate + 60) { $0.totalDistanceM = 3000; $0.durationSeconds = 600; $0.stoppingTimeSeconds = 100; $0.maxSpeedMps = 30; $0.smoothnessScore = 90; $0.peakLeft = -0.8; $0.driveModeRaw = 1 },
                drive(1) { $0.totalDistanceM = 1000; $0.durationSeconds = 200; $0.maxSpeedMps = 10; $0.smoothnessScore = 50; $0.peakBraking = -0.6; $0.peakRight = 0.4; $0.lapSplitCount = 3 },
                drive(0, at: referenceDate - 60) { $0.smoothnessScore = 70 },
            ])
            #expect(s.driveCount == 3 && s.totalDistanceM == 4000 && s.totalDurationSeconds == 800 && s.totalMovingTimeSeconds == 700)
            #expect(s.longestDriveKm == 3 && s.shortestDriveKm == 1)     // a drive without distance isn't the shortest
            #expect(s.topSpeedMps == 30 && s.bestScore == 90 && s.worstScore == 50 && s.avgScore == 70)
            #expect(s.bestPeakBraking == 0.6 && s.bestPeakCornering == 0.8 && s.totalLapSplits == 3)
            #expect(s.normalSessionCount == 2 && s.offroadSessionCount == 1)
            #expect(s.trendScores == [70, 50, 90])                       // oldest first
        }

        @Test func daysAreCalendarDaysInTheCurrentTimeZone() {
            let midnight = Calendar.current.startOfDay(for: referenceDate)
            let s = CachedStats.build(from: [
                drive(3, at: midnight + 60), drive(2, at: midnight), drive(1, at: midnight - 1), drive(0, at: midnight - 3 * 86_400),
            ])
            #expect(s.totalDaysWithDrives == 3)
        }

        @Test func drivesPerWeekNeverUsesLessThanAWeek() {
            #expect(CachedStats.build(from: [drive(1, at: referenceDate + 60), drive(0)]).avgDrivesPerWeek == 2)
            #expect(CachedStats.build(from: [drive(1, at: referenceDate + 14 * 86_400), drive(0)]).avgDrivesPerWeek == 1)
        }

        @Test func connectingDrivesDoNotLowerTheAverageScore() {
            let drives = [drive(1) { $0.smoothnessScore = 80 }, drive(0) { $0.driveModeRaw = DriveMode.autoGenerated.rawValue }]
            #expect(TripSummary(drives).avgSmoothnessScore == 80)
            withKnownIssue("All-time stats count auto-generated connecting drives as a score of 0") {
                let s = CachedStats.build(from: drives)
                #expect(s.avgScore == 80)
                #expect(s.worstScore == 80)
            }
        }

        @Test func totalsSurviveTheDiskCache() throws {
            let stats = CachedStats.build(from: [drive(0) { $0.totalDistanceM = 1234.5; $0.smoothnessScore = 61 }])
            StatsCache.save(stats)
            #expect(StatsCache.load() == stats)
            StatsCache.clear()
            #expect(StatsCache.load() == nil && StatsCache.diskSizeBytes == 0)
        }

        @Test func tripTotalsAndGaps() throws {
            let trip = TripSummary([
                drive(0) { $0.durationSeconds = 600; $0.totalDistanceM = 1000; $0.stopCount = 1; $0.smoothnessScore = 60; $0.routePointCount = 5; $0.endLatitude = 49; $0.endLongitude = -122 },
                drive(1, at: referenceDate + 900) { $0.durationSeconds = 300; $0.totalDistanceM = 500; $0.stopCount = 2; $0.smoothnessScore = 80; $0.routePointCount = 5; $0.startLatitude = 49.01; $0.startLongitude = -122 },
                drive(2, at: referenceDate + 1000) { $0.durationSeconds = 60 },   // overlaps, and has no route
            ])
            #expect(trip.totalDistanceM == 1500 && trip.totalDrivingSeconds == 960 && trip.totalStops == 3 && trip.totalSpanSeconds == 1060)
            let gaps = trip.gaps()
            #expect(gaps.map(\.seconds) == [300, 0])
            #expect(abs(gaps[0].meters - 1112) < 5 && gaps[1].meters == 0)
            #expect(TripSummary([]).totalSpanSeconds == 0 && TripSummary([]).gaps().isEmpty)
        }
    }

    @MainActor struct RouteAndChartTests {
        @Test func thumbnailLineIsSmallAndCoversTheRoute() {
            for n in [1, 2, 49, 50, 99, 100, 5000] {
                let r = sampleRoute(seconds: n), line = DriveSession.decodePolyline(DriveSession.encodePolyline(lats: r.lats, lons: r.lons))
                #expect((min(n, 50)...100).contains(line.count), "\(n) points")
                #expect(abs(line[0].latitude - r.lats[0]) < 1e-5)
            }
            #expect(DriveSession.encodePolyline(lats: [1, 2], lons: [1]).isEmpty)
            #expect(DriveSession.decodePolyline(nil).isEmpty && DriveSession.decodePolyline(Data([1, 2, 3])).isEmpty)
        }

        @Test func decimationKeepsTheFirstPointAndNeedsALine() {
            #expect(sampleRoute(seconds: 1).decimated(maxPoints: 10).isEmpty)
            #expect(RouteSamples(lats: [1, 2], lons: [1]).decimated(maxPoints: 10).isEmpty)
            #expect(sampleRoute(seconds: 1000).decimated(maxPoints: 100).count == 100)
            #expect(sampleRoute(seconds: 5).decimated(maxPoints: 100).count == 5)
        }

        @Test func aShortAltitudeArrayReadsAsSeaLevel() {
            var r = sampleRoute(seconds: 4); r.alts = [500]
            #expect(r.points.map(\.altitudeM) == [0, 0, 0, 0])
            r.speeds.removeLast()
            #expect(r.points.count == 3)
        }

        @Test func thumbnailKeysSeparateEverythingThatChangesThePicture() {
            var a = DriveSummary(id: RowID(key: 1)); a.startDate = referenceDate; a.totalDistanceM = 100
            var other = a; other.driveModeRaw = 1
            let small = CGSize(width: 10, height: 10)
            let keys = [RouteSnapshotCache.key(for: a, colorScheme: .light), RouteSnapshotCache.key(for: a, colorScheme: .dark),
                        RouteSnapshotCache.key(for: other, colorScheme: .light), RouteSnapshotCache.key(for: a, size: small, colorScheme: .light)]
            #expect(Set(keys).count == 4)
            #expect(keys[0] == RouteSnapshotCache.key(for: a, colorScheme: .light))
        }

        @Test func scrubbingStaysInBounds() {
            #expect(DriveDetail.value([Int](), at: 0.5) == nil)
            #expect([-1, 0, 0.49, 0.5, 1, 7].map { DriveDetail.value([1, 2], at: $0) } == [1, 1, 1, 2, 2, 2])
            let one = DriveDetail(track: [RoutePoint(coordinate: .init(latitude: 1, longitude: 1), speedMps: 1, altitudeM: 0)], peakEvents: [], ggSamples: [], rawFwd: [], rawLat: [])
            #expect(one.coordinate(at: 0.5) == nil)
        }

        @Test func chartsHandleEmptyAndLongDrives() {
            let empty = ChartSeries([])
            #expect(empty.points.isEmpty && empty.xMax == 1 && empty.yDomain == 0...11)
            let long = ChartSeries((0..<36_000).map(Double.init), zeroBased: false)
            #expect(long.points.count <= 301 && long.xMax == 35_999 && long.yDomain.contains(0) && long.yDomain.contains(35_999))
        }

        @Test func elevationSpikesGoButHillsStay() {
            #expect(smoothElevationGlitches([100, 101, 500, 500, 102, 103]).allSatisfy { $0 <= 103 })
            let climb = (0..<100).map { 100 + Double($0) * 3 }
            #expect(smoothElevationGlitches(climb) == climb)
            #expect(smoothElevationGlitches([0, 200]) == [0, 200])
            #expect(smoothElevationGlitches([0, 0, 200]) == [0, 0, 200])   // a step that never recovers is real
        }

        @Test func aRouteWithoutGapsIsLeftUntouched() async throws {
            let store = try TestStore(), drive = makeDrive(seconds: 60), short = makeDrive(start: referenceDate - 900, seconds: 1)
            store.context.insert(drive); store.context.insert(short); try store.context.save()
            let revision = drive.recording?.revision
            await fillRouteGaps(session: drive, context: store.context)
            await fillRouteGaps(session: short, context: store.context)
            #expect(drive.recording?.revision == revision && drive.route == sampleRoute(seconds: 60) && !store.context.hasChanges)
        }
    }

    @MainActor struct NamedLocationTests {
        private let home = NamedLocation(name: "Home", latitude: 49, longitude: -122, radius: 200)

        @Test func radiusIsInMetres() {
            func north(_ m: Double) -> CLLocationCoordinate2D { .init(latitude: 49 + m / 111_200, longitude: -122) }
            func east(_ m: Double) -> CLLocationCoordinate2D { .init(latitude: 49, longitude: -122 + m / 73_170) }
            #expect(home.contains(north(0)) && home.contains(north(195)) && home.contains(east(195)))
            #expect(!home.contains(north(206)) && !home.contains(east(206)) && !home.contains(north(-206)))
        }

        @Test func theSmallestMatchingPlaceWins() {
            let town = NamedLocation(name: "Town", latitude: 49, longitude: -122, radius: 5000)
            #expect([town, home].name(for: .init(latitude: 49, longitude: -122)) == "Home")
            #expect([town, home].name(for: .init(latitude: 49.02, longitude: -122)) == "Town")
            #expect([town, home].name(for: .init(latitude: 10, longitude: 10)) == nil)
        }
    }
}
