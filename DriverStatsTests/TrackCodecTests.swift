//
//  TrackCodecTests.swift
//  DriverStatsTests
//

import Foundation
import Testing
@testable import Switchback

extension SwitchbackTests {
    @MainActor struct TrackCodecTests {
        private let oddDoubles: [Double] = [0, -0.0, 1.0 / 3, -122.123456789012, .infinity, -.infinity, .leastNonzeroMagnitude, .greatestFiniteMagnitude, .nan]
        private let oddFloats: [Float] = [0, -0.0, 1.0 / 3, -0.987654, .infinity, .leastNonzeroMagnitude, .nan]

        @Test func routeKeepsEveryBit() throws {
            // Array lengths differ on purpose: older drives can have a short altitude array.
            let route = RouteSamples(lats: oddDoubles, lons: oddDoubles.reversed(), speeds: oddDoubles, alts: [1])
            let back = try #require(TrackCodec.route(TrackCodec.encode(route)))
            #expect(back.lats.map(\.bitPattern) == route.lats.map(\.bitPattern))
            #expect(back.lons.map(\.bitPattern) == route.lons.map(\.bitPattern))
            #expect(back.speeds.map(\.bitPattern) == route.speeds.map(\.bitPattern))
            #expect(back.alts == [1])
        }

        @Test func sensorsKeepEveryBit() throws {
            let s = SensorSamples(fwd: oddFloats, lat: [0.5], vert: [], ggLat: oddDoubles, ggFwd: [2])
            let back = try #require(TrackCodec.sensors(TrackCodec.encode(s)))
            #expect(back.fwd.map(\.bitPattern) == s.fwd.map(\.bitPattern))
            #expect(back.lat == [0.5] && back.vert.isEmpty && back.ggFwd == [2])
            #expect(back.ggLat.map(\.bitPattern) == s.ggLat.map(\.bitPattern))
        }

        @Test func eventsKeepTextOfAnyLength() throws {
            let e = EventSamples(types: [0, 5, -1, .max], lats: [1, 2, 3, 4], lons: [5, 6, 7, 8], text: ["", "0.62 g", "é → 日本 🚗", String(repeating: "x", count: 5000)])
            #expect(TrackCodec.events(TrackCodec.encode(e)) == e)
        }

        @Test func emptyRecordingsRoundTrip() {
            #expect(TrackCodec.route(TrackCodec.encode(RouteSamples())) == RouteSamples())
            #expect(TrackCodec.sensors(TrackCodec.encode(SensorSamples())) == SensorSamples())
            #expect(TrackCodec.events(TrackCodec.encode(EventSamples())) == EventSamples())
        }

        @Test func tenHourDriveRoundTrips() {
            let route = sampleRoute(seconds: 36_000), sensors = sampleSensors(seconds: 36_000)
            let packed = TrackCodec.encode(route)
            #expect(packed.count == 4 + 4 * (4 + 8 * 36_000))
            #expect(TrackCodec.route(packed) == route)
            #expect(TrackCodec.sensors(TrackCodec.encode(sensors)) == sensors)
        }

        @Test func everyTruncationIsRejected() {
            let route = TrackCodec.encode(sampleRoute(seconds: 5))
            let events = TrackCodec.encode(EventSamples(types: [1], lats: [1], lons: [1], text: ["abc"]))
            for n in 0..<route.count { #expect(TrackCodec.route(route.prefix(n)) == nil) }
            for n in 0..<events.count { #expect(TrackCodec.events(events.prefix(n)) == nil) }
        }

        @Test func wrongKindAndImpossibleCountsAreRejected() {
            let route = TrackCodec.encode(sampleRoute(seconds: 5))
            #expect(TrackCodec.sensors(route) == nil)
            #expect(TrackCodec.events(route) == nil)
            #expect(TrackCodec.route(nil) == nil)
            #expect(TrackCodec.route(Data("not a recording".utf8)) == nil)
            var huge = route
            huge.replaceSubrange(4..<8, with: [0xff, 0xff, 0xff, 0xff])
            #expect(TrackCodec.route(huge) == nil)
        }

        @Test func eventTextLengthPastTheEndIsRejected() {
            var data = TrackCodec.encode(EventSamples(types: [1], lats: [1], lons: [1], text: ["abc"]))
            let lengthAt = 4 + 3 * (4 + 8) + 4
            #expect(data[lengthAt] == 3)
            data[lengthAt] = 200
            #expect(TrackCodec.events(data) == nil)
        }

        /// Data handed over by SQLite or cut from a larger buffer isn't aligned to 8 bytes.
        @Test func decodesFromUnalignedSlices() {
            let route = sampleRoute(seconds: 9)
            let shifted = Data([0]) + TrackCodec.encode(route)
            #expect(TrackCodec.route(shifted.dropFirst()) == route)
        }

        @Test func corruptPackedCopyFallsBackToTheOriginalArrays() {
            let drive = makeOldFormatDrive(seconds: 30)
            drive.upgradeRecording(surfaceThreshold: 0.4)
            drive.recording?.packedRoute = Data([1, 2, 3])
            #expect(drive.route == sampleRoute(seconds: 30))
        }
    }
}
