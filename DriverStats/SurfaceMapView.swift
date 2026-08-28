//
//  SurfaceMapView.swift
//  DriverStats
//

import MapKit
import SwiftUI

// MARK: - Pre-extracted surface event data

private struct SurfaceDot: Sendable {
    let mapPoint: MKMapPoint
    let gForce: Double
}

private struct SessionSurfaceData: Sendable {
    let routeCoords: [CLLocationCoordinate2D]
    let dots: [SurfaceDot]
}

// MARK: - Simple in-memory cache (survives mode-switches within a session)

private final class SurfaceDataCache {
    static let shared = SurfaceDataCache()
    private init() {}
    private var cachedKey: Int = 0
    private var cachedData: [SessionSurfaceData] = []
    func get(for key: Int) -> [SessionSurfaceData]? { cachedKey == key ? cachedData : nil }
    func set(_ data: [SessionSurfaceData], for key: Int) { cachedKey = key; cachedData = data }
}

// MARK: - Top-level SwiftUI wrapper

struct SurfaceMapView: View {
    let sessions: [DriveSession]

    @State private var surfaceData: [SessionSurfaceData] = []
    @State private var isLoading = false

    private var sessionsSignature: Int {
        sessions.reduce(0) { acc, s in acc &+ s.surfaceEventCount &+ Int(s.totalDistanceM) }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            SurfaceMapRepresentable(surfaceData: surfaceData)
            legendPanel
        }
        .overlay {
            if isLoading && !sessions.isEmpty {
                ProgressView()
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .task(id: sessionsSignature) {
            let sig = sessionsSignature
            if let cached = SurfaceDataCache.shared.get(for: sig) {
                surfaceData = cached
                return
            }
            isLoading = true

            // Extract SwiftData objects on the main actor into plain Sendable values
            let sources: [(lats: [Double], lons: [Double],
                           eLats: [Double], eLons: [Double], eGs: [Double])] = sessions.map { s in
                let lats = s.routeLatitudes
                let lons = s.routeLongitudes
                let evts = s.peakEventsRestored.filter { $0.type == .surface }
                return (
                    lats, lons,
                    evts.map { $0.coordinate.latitude },
                    evts.map { $0.coordinate.longitude },
                    evts.map { Double($0.formatted.components(separatedBy: " ").first ?? "0") ?? 0 }
                )
            }

            // Background prep — no proximity search, just convert coordinates
            let built: [SessionSurfaceData] = await Task.detached(priority: .userInitiated) {
                sources.compactMap { src -> SessionSurfaceData? in
                    guard src.lats.count >= 2, src.lats.count == src.lons.count else { return nil }
                    let step = max(1, src.lats.count / 300)
                    let coords = stride(from: 0, to: src.lats.count, by: step).map {
                        CLLocationCoordinate2D(latitude: src.lats[$0], longitude: src.lons[$0])
                    }
                    let dots = (0..<src.eLats.count).map { i in
                        SurfaceDot(
                            mapPoint: MKMapPoint(CLLocationCoordinate2D(latitude:  src.eLats[i],
                                                                        longitude: src.eLons[i])),
                            gForce: src.eGs[i]
                        )
                    }
                    return SessionSurfaceData(routeCoords: coords, dots: dots)
                }
            }.value

            SurfaceDataCache.shared.set(built, for: sig)
            surfaceData = built
            isLoading = false
        }
    }

    // MARK: - Legend

    private var legendPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Road Surface Events")
                .font(.caption2).fontWeight(.semibold)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                legendDot(.systemGreen,  "Mild")
                legendDot(.systemYellow, "Moderate")
                legendDot(.systemOrange, "Severe")
                legendDot(.systemRed,    "Extreme")
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 20)
    }

    private func legendDot(_ color: UIColor, _ label: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color(color))
                .frame(width: 10, height: 10)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - UIViewRepresentable

private struct SurfaceMapRepresentable: UIViewRepresentable {
    let surfaceData: [SessionSurfaceData]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = false
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.update(map: map, surfaceData: surfaceData)
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, MKMapViewDelegate {
        private var lastSig = -1

        func update(map: MKMapView, surfaceData: [SessionSurfaceData]) {
            let sig = surfaceData.reduce(0) { $0 + $1.routeCoords.count + $1.dots.count }
            guard sig != lastSig else { return }
            lastSig = sig

            map.removeOverlays(map.overlays)

            var unionRect = MKMapRect.null
            var allDots: [SurfaceDot] = []

            for data in surfaceData {
                guard data.routeCoords.count >= 2 else { continue }
                let poly = MKPolyline(coordinates: data.routeCoords, count: data.routeCoords.count)
                map.addOverlay(poly, level: .aboveRoads)
                unionRect = unionRect.union(poly.boundingMapRect)
                allDots.append(contentsOf: data.dots)
            }

            if !allDots.isEmpty {
                let dotsOverlay = SurfaceDotsOverlay(dots: allDots)
                map.addOverlay(dotsOverlay, level: .aboveRoads)
                if unionRect.isNull { unionRect = dotsOverlay.boundingMapRect }
            }

            guard !unionRect.isNull else { return }
            map.setVisibleMapRect(
                unionRect,
                edgePadding: UIEdgeInsets(top: 60, left: 24, bottom: 200, right: 24),
                animated: false
            )
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let poly = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: poly)
                r.strokeColor = UIColor.systemBlue.withAlphaComponent(0.35)
                r.lineWidth   = 3
                r.lineCap     = .round
                return r
            }
            if let dotsOverlay = overlay as? SurfaceDotsOverlay {
                return SurfaceDotsRenderer(overlay: dotsOverlay)
            }
            return MKOverlayRenderer(overlay: overlay)
        }
    }
}

// MARK: - Custom overlay: all event dots in a single renderer

private final class SurfaceDotsOverlay: NSObject, MKOverlay {
    let dots: [SurfaceDot]
    let coordinate: CLLocationCoordinate2D
    let boundingMapRect: MKMapRect

    init(dots: [SurfaceDot]) {
        self.dots = dots
        var rect = MKMapRect.null
        for dot in dots {
            rect = rect.union(MKMapRect(x: dot.mapPoint.x, y: dot.mapPoint.y, width: 1, height: 1))
        }
        // Small padding so dots at the edge of the bounding rect still get rendered
        let padded = rect.isNull ? MKMapRect.world : rect.insetBy(dx: -1_000, dy: -1_000)
        boundingMapRect = padded
        coordinate = MKMapPoint(x: padded.midX, y: padded.midY).coordinate
        super.init()
    }
}

private final class SurfaceDotsRenderer: MKOverlayRenderer {
    override func canDraw(_ mapRect: MKMapRect, zoomScale: MKZoomScale) -> Bool {
        (overlay as? SurfaceDotsOverlay).map { !$0.dots.isEmpty } ?? false
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let ov = overlay as? SurfaceDotsOverlay else { return }

        // 7-point screen radius expressed in renderer coordinate space
        let radius = CGFloat(7.0 / zoomScale)

        // Expand the tile rect so a dot whose centre is just outside still draws its edge
        let tileRect = rect(for: mapRect).insetBy(dx: -radius, dy: -radius)

        for dot in ov.dots {
            let p = point(for: dot.mapPoint)
            guard tileRect.contains(p) else { continue }
            context.setFillColor(dotColor(dot.gForce).cgColor)
            context.fillEllipse(in: CGRect(x: p.x - radius, y: p.y - radius,
                                           width: radius * 2, height: radius * 2))
        }
    }

    private func dotColor(_ g: Double) -> UIColor {
        if g < 0.40 { return UIColor.systemGreen.withAlphaComponent(0.85) }
        if g < 0.55 { return UIColor.systemYellow.withAlphaComponent(0.90) }
        if g < 0.70 { return UIColor.systemOrange.withAlphaComponent(0.90) }
        return          UIColor.systemRed.withAlphaComponent(0.90)
    }
}
