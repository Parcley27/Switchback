//
//  DriveRecording.swift
//  DriverStats
//

import CoreLocation
import Foundation
import SwiftData

/// A drive's packed recording, in its own table.
///
/// Drives from earlier versions have about 1 MB of archived arrays inside their DriveSession row,
/// and SQLite must read through all of it to reach any column added later. Keeping new data here
/// makes it reachable directly. The original arrays stay where they are.
@Model
final class DriveRecording {
    // Defaults and an optional relationship are required by CloudKit.
    var key: String = UUID().uuidString
    /// Bumped when the route changes, so the newest copy wins if two devices upgraded the same drive.
    var revision: Int = 0
    var surfaceEventsVersion: Int = 0
    var lapSplitCount: Int = 0
    var routePointCount: Int = 0
    var startLatitude: Double = 0
    var startLongitude: Double = 0
    var endLatitude: Double = 0
    var endLongitude: Double = 0
    /// About 50 Float32 lat/lon pairs for thumbnails and the zoomed-out map. Core Data orders blob
    /// columns by name, which keeps this one ahead of the large ones.
    var outline: Data? = nil
    @Attribute(.externalStorage) var packedEvents: Data? = nil
    @Attribute(.externalStorage) var packedRoute: Data? = nil
    @Attribute(.externalStorage) var packedSensors: Data? = nil
    var drive: DriveSession? = nil

    init() {}

    func store(_ route: RouteSamples) {
        packedRoute = TrackCodec.encode(route)
        revision += 1
        routePointCount = route.count
        startLatitude = route.start?.latitude ?? 0
        startLongitude = route.start?.longitude ?? 0
        endLatitude = route.end?.latitude ?? 0
        endLongitude = route.end?.longitude ?? 0
    }
}
