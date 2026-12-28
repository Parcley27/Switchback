//
//  RouteThumbnail.swift
//  DriverStats
//

import CoreLocation
import CryptoKit
import MapKit
import SwiftData
import SwiftUI

// MARK: - Snapshot cache (memory + disk)

final class RouteSnapshotCache {
    static let shared = RouteSnapshotCache()
    private init() {
        memory.countLimit = 200
        memory.totalCostLimit = 52_428_800  // 50 MB
    }

    private let memory = NSCache<NSString, UIImage>()

    private let diskDir: URL? = {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("routeThumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    // Memory-only check — zero I/O, safe to call from SwiftUI body.
    func memoryImage(for key: String) -> UIImage? {
        memory.object(forKey: key as NSString)
    }

    // Disk-only check — does file I/O, call from a background context.
    func diskImage(for key: String) -> UIImage? {
        guard let url = diskURL(for: key),
              let data = try? Data(contentsOf: url),
              let img = UIImage(data: data) else { return nil }
        memory.setObject(img, forKey: key as NSString)
        return img
    }

    func image(for key: String) -> UIImage? {
        memoryImage(for: key) ?? diskImage(for: key)
    }

    func store(_ image: UIImage, for key: String) {
        memory.setObject(image, forKey: key as NSString)
        guard let url = diskURL(for: key), let data = image.pngData() else { return }
        try? data.write(to: url, options: .atomic)
    }

    func clearAll() {
        memory.removeAllObjects()
        guard let dir = diskDir else { return }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        files.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    // Shared key used by both RouteThumbnailView and precacheThumbnails so they always
    // hit the same cache entry.
    static func key(for session: DriveSession,
                    size: CGSize = CGSize(width: 76, height: 70),
                    colorScheme: ColorScheme) -> String {
        let t  = Int(session.startDate.timeIntervalSinceReferenceDate)
        let d  = Int(session.totalDistanceM)
        let cs = colorScheme == .dark ? "dk" : "lt"
        return "\(t)-\(d)-\(session.driveModeRaw)-\(Int(size.width))x\(Int(size.height))-\(cs)"
    }

    var diskSizeBytes: Int {
        guard let dir = diskDir else { return 0 }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { total, url in
            total + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    private func diskURL(for key: String) -> URL? {
        let hash = SHA256.hash(data: Data(key.utf8))
        let hex = hash.compactMap { String(format: "%02x", $0) }.joined()
        return diskDir?.appendingPathComponent("\(hex).png")
    }
}

// MARK: - Async snapshot builder

func makeRouteThumbnail(
    polylines: [(coords: [CLLocationCoordinate2D], color: UIColor)],
    size: CGSize,
    scale: CGFloat,
    colorScheme: ColorScheme = .light
) async -> UIImage? {
    let allCoords = polylines.flatMap(\.coords)
    guard allCoords.count >= 2 else { return nil }

    var minLat =  Double.infinity, maxLat = -Double.infinity
    var minLon =  Double.infinity, maxLon = -Double.infinity
    for c in allCoords {
        minLat = min(minLat, c.latitude);  maxLat = max(maxLat, c.latitude)
        minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
    }

    let latSpan = max(maxLat - minLat, 0.0005)
    let lonSpan = max(maxLon - minLon, 0.0005)
    let pad = 0.15
    let region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2,
                                       longitude: (minLon + maxLon) / 2),
        span: MKCoordinateSpan(latitudeDelta: latSpan * (1 + pad),
                               longitudeDelta: lonSpan * (1 + pad))
    )

    let opts = MKMapSnapshotter.Options()
    opts.size   = size
    opts.scale  = scale
    opts.mapType = .standard
    opts.pointOfInterestFilter = .excludingAll
    opts.showsBuildings = false
    opts.region = region
    opts.traitCollection = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)

    guard let snapshot = try? await MKMapSnapshotter(options: opts).start() else { return nil }

    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    let renderer = UIGraphicsImageRenderer(size: size, format: format)
    return renderer.image { _ in
        snapshot.image.draw(at: .zero)
        for poly in polylines {
            guard poly.coords.count >= 2 else { continue }
            let path = UIBezierPath()
            var first = true
            for coord in poly.coords {
                let pt = snapshot.point(for: coord)
                if first { path.move(to: pt); first = false } else { path.addLine(to: pt) }
            }
            poly.color.setStroke()
            path.lineWidth = 3.5   // points; scale factor is applied by the renderer format
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        }
    }
}

// Renders both light and dark thumbnails for a session and stores them in the cache so the
// History tab's RouteThumbnailView gets instant hits instead of building on first scroll.
func precacheThumbnails(for session: DriveSession, scale: CGFloat) async {
    guard session.totalDistanceM > 0 else { return }

    // Prefer the compact inline polyline to avoid loading large external route arrays.
    let coords: [CLLocationCoordinate2D]
    let decoded = session.decodedThumbnailCoordinates()
    if decoded.count >= 2 {
        coords = decoded
    } else {
        let lats = session.routeLatitudes
        let lons = session.routeLongitudes
        guard lats.count >= 2, lats.count == lons.count else { return }
        let step = max(1, lats.count / 150)
        coords = stride(from: 0, to: lats.count, by: step).map {
            CLLocationCoordinate2D(latitude: lats[$0], longitude: lons[$0])
        }
    }

    let size  = CGSize(width: 76, height: 70)
    let color = session.driveMode.uiColor

    for scheme in [ColorScheme.light, ColorScheme.dark] {
        let key = RouteSnapshotCache.key(for: session, size: size, colorScheme: scheme)
        guard RouteSnapshotCache.shared.image(for: key) == nil else { continue }
        if let img = await makeRouteThumbnail(
            polylines: [(coords, color)], size: size, scale: scale, colorScheme: scheme) {
            RouteSnapshotCache.shared.store(img, for: key)
        }
    }
}

// MARK: - RouteThumbnailView

/// Displays a cached MKMapSnapshotter image for a single drive session.
/// Falls back to a placeholder while the snapshot is building.
struct RouteThumbnailView: View {
    let session: DriveSession
    var size: CGSize = CGSize(width: 76, height: 70)

    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.modelContext) private var modelContext
    @State private var image: UIImage? = nil

    private var cacheKey: String {
        RouteSnapshotCache.key(for: session, size: size, colorScheme: colorScheme)
    }

    var body: some View {
        // Check the memory cache synchronously so cached images appear on the
        // first render pass — no spinner flash even after List cell recycling.
        let displayImage = image ?? RouteSnapshotCache.shared.memoryImage(for: cacheKey)
        Group {
            if let img = displayImage {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color(.tertiarySystemFill)
                    .overlay {
                        if session.totalDistanceM > 0 {
                            ProgressView().scaleEffect(0.7)
                        }
                    }
            }
        }
        .task(id: cacheKey) {
            guard session.totalDistanceM > 0 else { return }
            // Check full cache (memory then disk). Memory was already displayed
            // synchronously above, but we still need to set @State so future
            // renders bypass the body-level lookup.
            if let cached = RouteSnapshotCache.shared.image(for: cacheKey) {
                image = cached; return
            }
            // Prefer the compact inline polyline — avoids loading large external route arrays.
            // For sessions recorded before this field existed, fall back to the full arrays
            // and persist the compact polyline so future renders don't need to repeat this.
            let coords: [CLLocationCoordinate2D]
            let decoded = session.decodedThumbnailCoordinates()
            if decoded.count >= 2 {
                coords = decoded
            } else {
                let lats = session.routeLatitudes
                let lons = session.routeLongitudes
                guard lats.count >= 2, lats.count == lons.count else { return }
                let step = max(1, lats.count / 150)
                coords = stride(from: 0, to: lats.count, by: step).map {
                    CLLocationCoordinate2D(latitude: lats[$0], longitude: lons[$0])
                }
                session.thumbnailPolyline = DriveSession.encodePolyline(lats: lats, lons: lons)
                try? modelContext.save()
            }
            let scale = displayScale
            let scheme = colorScheme
            let color = session.driveMode.uiColor
            let sz = size
            let built = await makeRouteThumbnail(
                polylines: [(coords, color)],
                size: sz, scale: scale, colorScheme: scheme)
            if let built {
                RouteSnapshotCache.shared.store(built, for: cacheKey)
                image = built
                // Render the alternate color scheme in the background so it's
                // ready on next launch regardless of which mode the user is in.
                let altScheme: ColorScheme = scheme == .dark ? .light : .dark
                let altKey = RouteSnapshotCache.key(for: session, size: sz, colorScheme: altScheme)
                if RouteSnapshotCache.shared.diskImage(for: altKey) == nil {
                    Task(priority: .background) {
                        if let alt = await makeRouteThumbnail(
                            polylines: [(coords, color)], size: sz, scale: scale, colorScheme: altScheme) {
                            RouteSnapshotCache.shared.store(alt, for: altKey)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - TripThumbnailView

/// Displays a cached snapshot for all drives in a trip, each in their mode colour.
struct TripThumbnailView: View {
    let trip: Trip
    var size: CGSize = CGSize(width: 76, height: 70)

    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @State private var image: UIImage? = nil

    private var cacheKey: String {
        let maxTs = trip.sessionList.map { Int($0.startDate.timeIntervalSinceReferenceDate) }.max() ?? 0
        let sig = "\(trip.sessionList.count):\(maxTs)"
        let cs = colorScheme == .dark ? "dk" : "lt"
        return "trip-\(trip.persistentModelID.hashValue)-[\(sig)]-\(Int(size.width))x\(Int(size.height))-\(cs)"
    }

    var body: some View {
        let displayImage = image ?? RouteSnapshotCache.shared.memoryImage(for: cacheKey)
        Group {
            if let img = displayImage {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color(.tertiarySystemFill)
                    .overlay {
                        if !trip.sessionList.isEmpty {
                            ProgressView().scaleEffect(0.7)
                        }
                    }
            }
        }
        .task(id: cacheKey) {
            guard !trip.sessionList.isEmpty else { return }
            let key = cacheKey  // capture once before any await
            if let cached = RouteSnapshotCache.shared.image(for: key) {
                image = cached; return
            }
            var polylines: [(coords: [CLLocationCoordinate2D], color: UIColor)] = []
            for session in trip.orderedSessions {
                let lats = session.routeLatitudes
                let lons = session.routeLongitudes
                guard lats.count >= 2, lats.count == lons.count else { continue }
                let step = max(1, lats.count / 100)
                let coords = stride(from: 0, to: lats.count, by: step).map {
                    CLLocationCoordinate2D(latitude: lats[$0], longitude: lons[$0])
                }
                polylines.append((coords, session.driveMode.uiColor))
            }
            guard !polylines.isEmpty else { return }
            let scale = displayScale
            let scheme = colorScheme
            let sz = size
            let altScheme: ColorScheme = scheme == .dark ? .light : .dark
            let currentSuffix = scheme == .dark ? "-dk" : "-lt"
            let altSuffix = altScheme == .dark ? "-dk" : "-lt"
            let altKey = key.hasSuffix(currentSuffix) ? String(key.dropLast(currentSuffix.count)) + altSuffix : key
            let built = await makeRouteThumbnail(polylines: polylines, size: sz, scale: scale, colorScheme: scheme)
            if let built {
                RouteSnapshotCache.shared.store(built, for: key)
                image = built
                if RouteSnapshotCache.shared.diskImage(for: altKey) == nil {
                    Task(priority: .background) {
                        if let alt = await makeRouteThumbnail(
                            polylines: polylines, size: sz, scale: scale, colorScheme: altScheme) {
                            RouteSnapshotCache.shared.store(alt, for: altKey)
                        }
                    }
                }
            }
        }
    }
}
