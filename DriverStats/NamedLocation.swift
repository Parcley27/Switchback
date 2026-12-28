//
//  NamedLocation.swift
//  DriverStats
//
//  Created by Pierce Oxley on 6/27/26.
//

import CoreLocation
import Foundation
import MapKit
import SwiftData

@Model
final class NamedLocation {
    var name: String = ""
    var latitude: Double = 0
    var longitude: Double = 0
    /// Match radius in metres (default 200 m).
    var radius: Double = 200

    init(name: String, latitude: Double, longitude: Double, radius: Double = 200) {
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.radius = radius
    }

    /// Returns true if the given coordinate falls within this location's radius.
    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        // A degree of latitude is never less than 110.5 km, so most places can be ruled out before
        // allocating two CLLocations for the exact test.
        if abs(coordinate.latitude - latitude) * 110_500 > radius { return false }
        let point  = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let center = CLLocation(latitude: latitude, longitude: longitude)
        return point.distance(from: center) <= radius
    }
}

extension Sequence where Element == NamedLocation {
    /// Name of the most specific (smallest-radius) location containing the coordinate.
    func name(for coordinate: CLLocationCoordinate2D) -> String? {
        filter { $0.contains(coordinate) }.min { $0.radius < $1.radius }?.name
    }
}

/// The city at a coordinate; nil when offline, rate limited, or unnamed.
@MainActor
func cityName(at coordinate: CLLocationCoordinate2D) async -> String? {
    let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
    guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
    return await withCheckedContinuation { continuation in
        request.getMapItems { items, _ in
            continuation.resume(returning: items?.first?.addressRepresentations?.cityName)
        }
    }
}
