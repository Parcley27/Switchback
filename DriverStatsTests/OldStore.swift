//
//  OldStore.swift
//  DriverStatsTests
//
//  The database layout from before the packed format, copied from commit 993a5bc, so tests can create
//  a store that version would have written and let the app open it.
//

import Foundation
import SwiftData

enum OldStore {
    static func open(at url: URL) throws -> ModelContainer {
        let schema = Schema([DriveSession.self, Trip.self, NamedLocation.self, Item.self])
        return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
    }

    @Model final class Item {
        var timestamp: Date = Date()
        init() {}
    }

    @Model final class NamedLocation {
        var name: String = ""
        var latitude: Double = 0
        var longitude: Double = 0
        var radius: Double = 200
        init() {}
    }

    @Model final class Trip {
        var name: String = "Trip"
        var createdDate: Date = Date()
        @Relationship(deleteRule: .nullify, inverse: \DriveSession.trip) var sessions: [DriveSession]? = []
        init() {}
    }

    @Model final class DriveSession {
        var startDate: Date = Date()
        var durationSeconds: Double = 0
        var stoppingTimeSeconds: Double = 0
        var stopCount: Int = 0
        var totalDistanceM: Double = 0
        var maxSpeedMps: Double = 0
        var avgSpeedMps: Double = 0
        var avgMovingSpeedMps: Double = 0
        var peakForward: Double = 0
        var peakBraking: Double = 0
        var avgLongitudinalAbs: Double = 0
        var rmsForward: Double = 0
        var hardAccelCount: Int = 0
        var hardBrakingCount: Int = 0
        var peakJerkForward: Double = 0
        var peakJerkBraking: Double = 0
        var avgJerkLongitudinalAbs: Double = 0
        var peakRight: Double = 0
        var peakLeft: Double = 0
        var avgLateralAbs: Double = 0
        var rmsLateral: Double = 0
        var hardCorneringCount: Int = 0
        var peakJerkRight: Double = 0
        var peakJerkLeft: Double = 0
        var avgJerkLateralAbs: Double = 0
        var peakUp: Double = 0
        var peakDown: Double = 0
        var avgVerticalAbs: Double = 0
        var rmsVertical: Double = 0
        var peakJerkUp: Double = 0
        var peakJerkDown: Double = 0
        var avgJerkVerticalAbs: Double = 0
        var peakNetAccel: Double = 0
        var avgNetAccel: Double = 0
        var rmsNet: Double = 0
        var peakNetJerk: Double = 0
        var avgNetJerk: Double = 0
        var surfaceEventCount: Int = 0
        var smoothnessScore: Double = 0
        @Attribute(.externalStorage) var routeLatitudes: [Double] = []
        @Attribute(.externalStorage) var routeLongitudes: [Double] = []
        @Attribute(.externalStorage) var routeSpeeds: [Double] = []
        @Attribute(.externalStorage) var routeAltitudes: [Double] = []
        var startPlaceName: String?
        var endPlaceName: String?
        @Attribute(.externalStorage) var ggScatterLat: [Double] = []
        @Attribute(.externalStorage) var ggScatterFwd: [Double] = []
        @Attribute(.externalStorage) var rawFwd: [Float] = []
        @Attribute(.externalStorage) var rawLat: [Float] = []
        @Attribute(.externalStorage) var rawVert: [Float] = []
        @Attribute(.externalStorage) var peakEventTypes: [Int] = []
        @Attribute(.externalStorage) var peakEventLats: [Double] = []
        @Attribute(.externalStorage) var peakEventLons: [Double] = []
        @Attribute(.externalStorage) var peakEventFormatted: [String] = []
        var lapSplitSeconds: [Double] = []
        var driveModeRaw: Int = 0
        var trip: Trip?
        var isDraft: Bool = false
        var draftDeviceID: String? = nil
        var draftUpdatedAt: Date? = nil
        var arraysMigrated: Bool = false
        var arraysExternalized: Bool = false
        var surfaceEventsVersion: Int = 0
        var thumbnailPolyline: Data? = nil
        init() {}
    }
}
