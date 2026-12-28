//
//  DriveDetail.swift
//  DriverStats
//
//  Everything the drive screens draw, derived once from the recording. Scrubbing then only looks
//  values up by index.
//

import CoreLocation
import Foundation

/// Decimated line plus its axis ranges. Compared by identity, so an unchanged chart is never rebuilt.
struct ChartSeries: Equatable {
    struct Point: Identifiable { let id: Int; let value: Double }
    let points: [Point]
    let yDomain: ClosedRange<Double>
    let xMax: Int
    private let identity = UUID()

    /// `zeroBased` starts the y axis at 0 (speed); otherwise it fits the data (elevation).
    init(_ data: [Double], zeroBased: Bool = true) {
        let step = max(1, data.count / 300)
        points = stride(from: 0, to: data.count, by: step).map { Point(id: $0, value: data[$0]) }
        xMax = max(1, data.count - 1)
        let high = data.max() ?? 10
        if zeroBased {
            yDomain = 0 ... max(high * 1.1, 10)
        } else {
            let low = data.min() ?? 0
            let pad = max((high - low) * 0.15, 5)
            yDomain = (low - pad) ... (high + pad)
        }
    }
    static func == (a: ChartSeries, b: ChartSeries) -> Bool { a.identity == b.identity }
}

final class DriveDetail {
    let track: [RoutePoint]
    let peakEvents: [PeakEvent]
    let ggSamples: [GGPoint]
    let rawFwd: [Float]
    let rawLat: [Float]
    // Derived on first use. SwiftUI may create and discard this whenever a parent view updates, so
    // creating one has to be free.
    private(set) lazy var speedsKph = track.map { $0.speedMps * 3.6 }
    private(set) lazy var altitudes = smoothElevationGlitches(track.map(\.altitudeM))
    private(set) lazy var maxSpeedKph = speedsKph.max() ?? 0
    private(set) lazy var hasElevation = altitudes.contains { $0 != 0 }
    private(set) lazy var elevationGain = zip(altitudes, altitudes.dropFirst()).reduce(0.0) { $0 + max(0, $1.1 - $1.0) }
    private(set) lazy var elevationLoss = zip(altitudes, altitudes.dropFirst()).reduce(0.0) { $0 + max(0, $1.0 - $1.1) }
    private(set) lazy var speedSeries = ChartSeries(speedsKph)
    private(set) lazy var altitudeSeries = ChartSeries(altitudes, zeroBased: false)

    init(track: [RoutePoint], peakEvents: [PeakEvent], ggSamples: [GGPoint], rawFwd: [Float], rawLat: [Float]) {
        self.track = track
        self.peakEvents = peakEvents
        self.ggSamples = ggSamples
        self.rawFwd = rawFwd
        self.rawLat = rawLat
    }

    convenience init(_ result: SessionResult) {
        self.init(track: result.track, peakEvents: result.peakEvents, ggSamples: result.ggSamples,
                  rawFwd: result.rawFwd, rawLat: result.rawLat)
    }

    convenience init(_ session: DriveSession) {
        let s = session.sensors
        let gg = s.ggLat.count == s.ggFwd.count ? zip(s.ggLat, s.ggFwd).map { GGPoint(lat: $0, fwd: $1) } : []
        self.init(track: session.route.points, peakEvents: session.events.peakEvents,
                  ggSamples: gg, rawFwd: s.fwd, rawLat: s.lat)
    }

    /// The value at a 0–1 position along the drive.
    static func value<T>(_ data: [T], at fraction: Double) -> T? {
        data.isEmpty ? nil : data[min(data.count - 1, max(0, Int(fraction * Double(data.count))))]
    }
    func coordinate(at fraction: Double?) -> CLLocationCoordinate2D? {
        guard let fraction, track.count >= 2 else { return nil }
        return Self.value(track, at: fraction)?.coordinate
    }
}

/// Finger position along a drive. Separate from the screens' own state, so a movement updates the
/// marker and readouts without re-evaluating the whole screen.
@Observable
final class ScrubState {
    var fraction: Double? = nil
}
