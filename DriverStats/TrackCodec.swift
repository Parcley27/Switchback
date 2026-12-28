//
//  TrackCodec.swift
//  DriverStats
//
//  Lossless packed encoding for a drive's recorded arrays.
//
//  SwiftData archives [Double]/[Float] properties at ~20 bytes per element and keeps them inline
//  in the DriveSession row, so touching any drive used to load ~900 KB for 20 minutes of driving.
//  Here every value keeps its exact bit pattern at its natural size (8 or 4 bytes).
//

import CoreLocation
import Foundation

/// GPS samples (~1 Hz). The arrays are parallel, but older drives can have a short altitude array.
nonisolated struct RouteSamples: Equatable, Sendable {
    var lats: [Double] = []
    var lons: [Double] = []
    var speeds: [Double] = []
    var alts: [Double] = []

    var count: Int { lats.count }
    /// True when there is a drawable line.
    var isLine: Bool { lats.count >= 2 && lats.count == lons.count }

    func coordinate(at i: Int) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lats[i], longitude: lons[i])
    }
    var start: CLLocationCoordinate2D? { lats.isEmpty || lons.isEmpty ? nil : coordinate(at: 0) }
    var end: CLLocationCoordinate2D? {
        guard let lat = lats.last, let lon = lons.last else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// Every `count / maxPoints`-th coordinate.
    func decimated(maxPoints: Int) -> [CLLocationCoordinate2D] {
        guard isLine else { return [] }
        return stride(from: 0, to: count, by: max(1, count / maxPoints)).map(coordinate(at:))
    }
}

/// Raw 10 Hz accelerometer samples plus the ~2 Hz smoothed g-g scatter.
nonisolated struct SensorSamples: Equatable, Sendable {
    var fwd: [Float] = []
    var lat: [Float] = []
    var vert: [Float] = []
    var ggLat: [Double] = []
    var ggFwd: [Double] = []
}

/// Peak and surface-event annotations.
nonisolated struct EventSamples: Equatable, Sendable {
    var types: [Int] = []
    var lats: [Double] = []
    var lons: [Double] = []
    var text: [String] = []

    /// Number of entries present in all four arrays.
    var count: Int { min(min(types.count, lats.count), min(lons.count, text.count)) }

    mutating func append(type: Int, lat: Double, lon: Double, text: String) {
        types.append(type); lats.append(lat); lons.append(lon); self.text.append(text)
    }
}

// Layout: 4-byte tag, then for each array a UInt32 element count followed by the raw elements.
// All Apple platforms are little-endian, so the bytes are the in-memory representation.
nonisolated enum TrackCodec {
    private static let routeTag: UInt32 = 0x3152_4253   // "SBR1"
    private static let sensorTag: UInt32 = 0x3153_4253  // "SBS1"
    private static let eventTag: UInt32 = 0x3145_4253   // "SBE1"

    static func encode(_ r: RouteSamples) -> Data {
        var w = Writer(tag: routeTag, capacity: 20 + 32 * r.count)
        w.put(r.lats); w.put(r.lons); w.put(r.speeds); w.put(r.alts)
        return w.data
    }
    static func encode(_ s: SensorSamples) -> Data {
        var w = Writer(tag: sensorTag, capacity: 24 + 12 * s.fwd.count + 16 * s.ggLat.count)
        w.put(s.fwd); w.put(s.lat); w.put(s.vert); w.put(s.ggLat); w.put(s.ggFwd)
        return w.data
    }
    static func encode(_ e: EventSamples) -> Data {
        var w = Writer(tag: eventTag, capacity: 24 + 40 * e.types.count)
        w.put(e.types.map(Int64.init)); w.put(e.lats); w.put(e.lons)
        w.put(e.text.map { UInt32($0.utf8.count) }); w.put(e.text.flatMap { Array($0.utf8) })
        return w.data
    }

    // Decoders return nil for anything malformed, so callers can fall back to the original arrays.
    static func route(_ data: Data?) -> RouteSamples? {
        read(data, routeTag) { r in
            RouteSamples(lats: try r.take(), lons: try r.take(), speeds: try r.take(), alts: try r.take())
        }
    }
    static func sensors(_ data: Data?) -> SensorSamples? {
        read(data, sensorTag) { r in
            SensorSamples(fwd: try r.take(), lat: try r.take(), vert: try r.take(), ggLat: try r.take(), ggFwd: try r.take())
        }
    }
    static func events(_ data: Data?) -> EventSamples? {
        read(data, eventTag) { r in
            let types: [Int64] = try r.take()
            let lats: [Double] = try r.take(), lons: [Double] = try r.take()
            let lengths: [UInt32] = try r.take(); let bytes: [UInt8] = try r.take()
            var text: [String] = [], at = 0
            text.reserveCapacity(lengths.count)
            for n in lengths {
                guard at + Int(n) <= bytes.count else { throw Malformed() }
                text.append(String(decoding: bytes[at..<(at + Int(n))], as: UTF8.self)); at += Int(n)
            }
            return EventSamples(types: types.map(Int.init), lats: lats, lons: lons, text: text)
        }
    }

    // MARK: Raw bytes

    private struct Malformed: Error {}

    private struct Writer {
        var data: Data
        init(tag: UInt32, capacity: Int) {
            data = Data(capacity: capacity + 4)
            withUnsafeBytes(of: tag) { data.append(contentsOf: $0) }
        }
        mutating func put<T: BitwiseCopyable>(_ a: [T]) {
            withUnsafeBytes(of: UInt32(a.count)) { data.append(contentsOf: $0) }
            a.withUnsafeBytes { data.append(contentsOf: $0) }
        }
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var at = 4
        mutating func take<T: BitwiseCopyable>() throws -> [T] {
            guard at + 4 <= bytes.count else { throw Malformed() }
            let n = Int(bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self)); at += 4
            let size = n * MemoryLayout<T>.stride
            guard size <= bytes.count - at else { throw Malformed() }
            defer { at += size }
            guard n > 0 else { return [] }
            return [T](unsafeUninitializedCapacity: n) { out, count in
                UnsafeMutableRawBufferPointer(out).copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[at..<(at + size)]))
                count = n
            }
        }
    }

    private static func read<R>(_ data: Data?, _ tag: UInt32, _ body: (inout Reader) throws -> R) -> R? {
        guard let data, data.count >= 4 else { return nil }
        return data.withUnsafeBytes { bytes -> R? in
            guard bytes.loadUnaligned(as: UInt32.self) == tag else { return nil }
            var reader = Reader(bytes: bytes)
            return try? body(&reader)
        }
    }
}
