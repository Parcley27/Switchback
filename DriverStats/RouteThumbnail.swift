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

// NSCache is thread-safe and the rest is immutable, so disk reads and decoding can leave the main thread.
nonisolated final class RouteSnapshotCache: @unchecked Sendable {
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

    /// Memory, then disk. Reads and decodes off the main thread, so scrolling never waits on a PNG.
    @concurrent
    func image(for key: String) async -> UIImage? {
        if let hit = memoryImage(for: key) { return hit }
        guard let url = diskURL(for: key), let data = try? Data(contentsOf: url),
              let raw = UIImage(data: data) else { return nil }
        let img = raw.preparingForDisplay() ?? raw
        memory.setObject(img, forKey: key as NSString)
        return img
    }

    func hasImage(for key: String) -> Bool {
        memoryImage(for: key) != nil || diskURL(for: key).map { FileManager.default.fileExists(atPath: $0.path) } == true
    }

    func store(_ image: UIImage, for key: String) {
        memory.setObject(image, forKey: key as NSString)
        Task.detached(priority: .utility) { [self] in
            guard let url = diskURL(for: key), let data = image.pngData() else { return }
            try? data.write(to: url, options: .atomic)
        }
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
    static func key(for session: DriveSummary,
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
        let digits = Array("0123456789abcdef".utf8)
        let hex = String(decoding: hash.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
        return diskDir?.appendingPathComponent("\(hex).png")
    }
}

// MARK: - Async snapshot builder

/// Runs off the main thread, so drawing never holds up scrolling or the summary after a drive.
@concurrent
nonisolated func makeRouteThumbnail(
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

/// Returns the cached thumbnail, or renders and stores it. The other colour scheme is rendered
/// in the background afterwards so it is ready whichever mode is used next.
private func cachedThumbnail(
    key: (ColorScheme) -> String, size: CGSize, scale: CGFloat, scheme: ColorScheme,
    polylines: () async -> [(coords: [CLLocationCoordinate2D], color: UIColor)]
) async -> UIImage? {
    let cache = RouteSnapshotCache.shared
    if let hit = await cache.image(for: key(scheme)) { return hit }
    let lines = await polylines()
    guard !lines.isEmpty,
          let built = await makeRouteThumbnail(polylines: lines, size: size, scale: scale, colorScheme: scheme) else { return nil }
    cache.store(built, for: key(scheme))
    let other: ColorScheme = scheme == .dark ? .light : .dark
    let otherKey = key(other)
    if !cache.hasImage(for: otherKey) {
        Task(priority: .background) {
            if let alt = await makeRouteThumbnail(polylines: lines, size: size, scale: scale, colorScheme: other) {
                cache.store(alt, for: otherKey)
            }
        }
    }
    return built
}

// Renders both light and dark thumbnails right after a drive is saved, so History has them ready.
func precacheThumbnails(for session: DriveSession, scale: CGFloat) async {
    guard session.totalDistanceM > 0, let id = session.persistentModelID.rowID else { return }
    let drive = DriveSummary(session, id: id)
    let coords = drive.thumbnailCoordinates
    guard coords.count >= 2 else { return }
    let size = CGSize(width: 76, height: 70)
    @MainActor @Sendable func render(_ scheme: ColorScheme) async {
        let key = RouteSnapshotCache.key(for: drive, size: size, colorScheme: scheme)
        guard !RouteSnapshotCache.shared.hasImage(for: key) else { return }
        if let img = await makeRouteThumbnail(
            polylines: [(coords, drive.driveMode.uiColor)], size: size, scale: scale, colorScheme: scheme) {
            RouteSnapshotCache.shared.store(img, for: key)
        }
    }
    async let light: Void = render(.light)
    async let dark: Void = render(.dark)
    _ = await (light, dark)
}

// MARK: - RouteThumbnailView

/// Displays a cached MKMapSnapshotter image for a single drive.
/// Falls back to a placeholder while the snapshot is building.
struct RouteThumbnailView: View {
    let session: DriveSummary
    var size: CGSize = CGSize(width: 76, height: 70)

    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @State private var image: UIImage? = nil

    private func key(_ scheme: ColorScheme) -> String {
        RouteSnapshotCache.key(for: session, size: size, colorScheme: scheme)
    }

    var body: some View {
        let cacheKey = key(colorScheme)
        ThumbnailImage(image: image ?? RouteSnapshotCache.shared.memoryImage(for: cacheKey),
                       isLoading: session.totalDistanceM > 0 && (session.thumbnailPolyline?.isEmpty == false || session.needsUpgrade))
        .task(id: cacheKey) {
            guard session.totalDistanceM > 0 else { return }
            let coords = session.thumbnailCoordinates
            guard coords.count >= 2 else { return }
            image = await cachedThumbnail(key: key, size: size, scale: displayScale, scheme: colorScheme) {
                [(coords, session.driveMode.uiColor)]
            }
        }
    }
}

private struct ThumbnailImage: View {
    let image: UIImage?
    let isLoading: Bool

    var body: some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            Color(.tertiarySystemFill)
                .overlay { if isLoading { ProgressView().scaleEffect(0.7) } }
        }
    }
}

// MARK: - TripThumbnailView

/// Displays a cached snapshot for all drives in a trip, each in their mode colour.
struct TripThumbnailView: View {
    let trip: Trip
    let drives: [DriveSummary]
    var size: CGSize = CGSize(width: 76, height: 70)

    @Environment(DriveLibrary.self) private var library
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @State private var image: UIImage? = nil

    // Uses the trip's row number. hashValue is seeded differently on every launch, so keys built
    // from it never matched the images already on disk.
    private func key(_ scheme: ColorScheme) -> String {
        let maxTs = drives.map { Int($0.startDate.timeIntervalSinceReferenceDate) }.max() ?? 0
        let id = trip.persistentModelID.rowID?.key ?? 0
        let cs = scheme == .dark ? "dk" : "lt"
        return "trip-\(id)-[\(drives.count):\(maxTs)]-\(Int(size.width))x\(Int(size.height))-\(cs)"
    }

    var body: some View {
        let cacheKey = key(colorScheme)
        ThumbnailImage(image: image ?? RouteSnapshotCache.shared.memoryImage(for: cacheKey), isLoading: !drives.isEmpty)
        .task(id: cacheKey) {
            guard !drives.isEmpty else { return }
            image = await cachedThumbnail(key: key, size: size, scale: displayScale, scheme: colorScheme) {
                let routes = await library.routes(drives.map(\.id), maxPoints: 100)
                return drives.compactMap { d in routes[d.id].map { ($0, d.driveMode.uiColor) } }
            }
        }
    }
}
