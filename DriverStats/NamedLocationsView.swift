//
//  NamedLocationsView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 6/27/26.
//

import CoreLocation
import MapKit
import SwiftData
import SwiftUI

// MARK: - Named Locations list

struct NamedLocationsView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(DriveLibrary.self) private var library
    @Query(sort: \NamedLocation.name) private var locations: [NamedLocation]
    @State private var showingAdd = false
    @State private var editingLocation: NamedLocation?

    // Bulk geocode state
    @State private var confirmingRefreshAll = false
    @State private var geocodeTask: Task<Void, Never>? = nil
    @State private var geocodeProgress: (done: Int, total: Int)? = nil

    var body: some View {
        List {
            // In-progress geocode banner
            if let progress = geocodeProgress {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Finding place names…")
                                .font(.subheadline.weight(.medium))
                            Text("\(progress.done) of \(progress.total) · Keep this screen open")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Cancel") {
                            geocodeTask?.cancel()
                            geocodeTask = nil
                            geocodeProgress = nil
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red)
                    }
                    .padding(.vertical, 4)
                }
            }

            if locations.isEmpty {
                ContentUnavailableView(
                    "No Named Locations",
                    systemImage: "mappin.and.ellipse",
                    description: Text("Add places like Home or Work to name drives that start or end there.")
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(locations) { loc in
                    Button {
                        editingLocation = loc
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(loc.name)
                                .font(.body)
                                .foregroundStyle(Color(.label))
                            Text("\(formatDistance(loc.radius)) radius")
                                .font(.caption)
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                        .padding(.vertical, 2)
                    }
                }
                .onDelete { indexSet in
                    let names = Set(indexSet.map { locations[$0].name })
                    indexSet.forEach { modelContext.delete(locations[$0]) }
                    library.applyPlaceNames(clearing: names)
                }
            }
        }
        .navigationTitle("Named Locations")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Add Location", systemImage: "plus") { showingAdd = true }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu("Find Place Names", systemImage: "arrow.clockwise") {
                    Button("Unnamed Drives") { startGeocode(forceAll: false) }
                    Button("All Drives…") { confirmingRefreshAll = true }
                }
                .disabled(geocodeProgress != nil)
            }
        }
        .alert("Replace All Place Names?", isPresented: $confirmingRefreshAll) {
            Button("Replace", role: .destructive) { startGeocode(forceAll: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This includes names you typed yourself.")
        }
        .sheet(isPresented: $showingAdd) {
            NamedLocationFormView(existing: nil)
        }
        .sheet(item: $editingLocation) { loc in
            NamedLocationFormView(existing: loc)
        }
        .onDisappear { geocodeTask?.cancel() }
    }

    // MARK: - Bulk geocode

    private func startGeocode(forceAll: Bool) {
        // Test drives are left out, since every lookup counts against the geocoder's rate limit.
        let targets = library.drives.filter {
            !$0.isTest && ($0.routePointCount >= 2 || $0.needsUpgrade) && (forceAll || $0.startPlaceName == nil || $0.endPlaceName == nil)
        }

        guard !targets.isEmpty else { return }

        geocodeProgress = (done: 0, total: targets.count)

        geocodeTask = Task {
            for (i, drive) in targets.enumerated() {
                guard !Task.isCancelled else { break }
                guard let ends = library.endpoints(of: drive, in: modelContext) else { continue }

                let startCoord = ends.start
                let endCoord   = ends.end
                let currentLocations = locations  // capture current named locations

                // Named location takes priority over geocoding
                var start: String? = nil, end: String? = nil
                if forceAll || drive.startPlaceName == nil {
                    start = currentLocations.name(for: startCoord)
                    if start == nil { start = await throttledCityName(at: startCoord) }
                }
                guard !Task.isCancelled else { break }
                if forceAll || drive.endPlaceName == nil {
                    end = currentLocations.name(for: endCoord)
                    if end == nil { end = await throttledCityName(at: endCoord) }
                }

                // A failed lookup (offline, rate limited) keeps the name the drive already has.
                if start != nil || end != nil {
                    library.edit(drive.id, in: modelContext) {
                        if let start { $0.startPlaceName = start }
                        if let end { $0.endPlaceName = end }
                    }
                }
                geocodeProgress = (done: i + 1, total: targets.count)
            }

            geocodeTask = nil
            geocodeProgress = nil
        }
    }

    private func throttledCityName(at coordinate: CLLocationCoordinate2D) async -> String? {
        let name = await cityName(at: coordinate)
        try? await Task.sleep(for: .milliseconds(350))  // the geocoder is rate limited
        return name
    }

}

// MARK: - Add / Edit form

struct NamedLocationFormView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(DriveLibrary.self) private var library

    let existing: NamedLocation?
    var initialCoordinate: CLLocationCoordinate2D? = nil
    var initialName = ""

    @State private var name: String = ""
    @State private var allRoutes: [[CLLocationCoordinate2D]] = []
    @State private var radius: Double = 200
    @State private var radiusText: String = "200"
    @State private var maxRadius: Double = 2000
    // Never .automatic: that frames the circle, which follows the camera, and the two chase each
    // other until the app hangs.
    @State private var cameraPosition = MapCameraPosition.region(MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 45, longitude: -95), span: MKCoordinateSpan(latitudeDelta: 50, longitudeDelta: 50)))
    @State private var coordinate: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    @State private var hasCoordinate = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("e.g. Home, Work, Track Day", text: $name)
                }

                Section {
                    ZStack(alignment: .center) {
                        Map(position: $cameraPosition) {
                            ForEach(0..<allRoutes.count, id: \.self) { i in
                                MapPolyline(coordinates: allRoutes[i])
                                    .stroke(Color.secondary.opacity(0.4), lineWidth: 1.5)
                            }
                            if hasCoordinate {
                                MapCircle(center: coordinate, radius: radius)
                                    .foregroundStyle(Color.accentColor.opacity(0.15))
                                    .stroke(Color.accentColor, lineWidth: 1.5)
                            }
                        }
                        .frame(height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onMapCameraChange(frequency: .continuous) { context in
                            coordinate = context.region.center
                            hasCoordinate = true
                        }

                        // Fixed centre-pin overlay
                        Image(systemName: "mappin.circle.fill")
                            .font(.title)
                            .foregroundStyle(Color.accentColor)
                            .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                            .allowsHitTesting(false)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                } header: {
                    Text("Move the map to place the pin")
                }

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Match radius")
                            Spacer()
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                TextField("radius", text: $radiusText)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 72)
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundStyle(Color.accentColor)
                                    .onSubmit { commitRadiusText() }
                                Text("m")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if radius >= 1000 {
                            Text(String(format: "= %.2f km", radius / 1000))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $radius, in: 50...maxRadius, step: 50) { Text("Match radius") }
                            .accessibilityValue(formatDistance(radius))
                            .onChange(of: radius) { radiusText = String(Int(radius)) }
                        HStack {
                            Text("50 m").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Text(formatDistance(maxRadius)).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                } footer: {
                    Text("Drives that start or end inside the circle use this name.")
                }
            }
            .navigationTitle(existing == nil ? "Add Location" : "Edit Location")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || !hasCoordinate)
                }
            }
            .task {
                setupInitialState()
                loadAllRoutes()
            }
        }
    }

    private func commitRadiusText() {
        let parsed = Double(radiusText.trimmingCharacters(in: .whitespaces)) ?? radius
        maxRadius = max(maxRadius, parsed)
        radius = max(50, parsed)
        radiusText = String(Int(radius))
    }

    private func setupInitialState() {
        if let loc = existing {
            name = loc.name
            maxRadius = max(maxRadius, loc.radius)
            radius = loc.radius
            radiusText = String(Int(loc.radius))
            let coord = CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)
            coordinate = coord
            hasCoordinate = true
            cameraPosition = .region(MKCoordinateRegion(
                center: coord,
                latitudinalMeters: max(loc.radius * 8, 800),
                longitudinalMeters: max(loc.radius * 8, 800)
            ))
            return
        }
        name = initialName
        if let coord = initialCoordinate ?? CLLocationManager().location?.coordinate ?? library.drives.first(where: { $0.routePointCount > 0 })?.endCoordinate {
            coordinate = coord
            hasCoordinate = true
            cameraPosition = .region(MKCoordinateRegion(
                center: coord,
                latitudinalMeters: 800,
                longitudinalMeters: 800
            ))
        }
    }

    private func loadAllRoutes() {
        allRoutes = library.drives.prefix(100).map(\.thumbnailCoordinates).filter { $0.count >= 2 }
    }

    private func save() {
        guard hasCoordinate else { return }
        commitRadiusText()  // the number pad has no Return key
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }

        let oldName = existing?.name
        if let loc = existing {
            loc.name = trimmed
            loc.latitude = coordinate.latitude
            loc.longitude = coordinate.longitude
            loc.radius = radius
        } else {
            // Always the real store, even when opened from a test drive.
            library.container.mainContext.insert(NamedLocation(
                name: trimmed,
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                radius: radius
            ))
        }
        library.applyPlaceNames(clearing: Set([oldName].compactMap { $0 }))
        dismiss()
    }
}
