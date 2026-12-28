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
    /// Names of locations that existed when this screen appeared, so deletions can be detected.
    @State private var knownNamesOnAppear: Set<String> = []

    // Bulk geocode state
    @State private var showingRefreshOptions = false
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
                            Text("Refreshing place names…")
                                .font(.subheadline.weight(.medium))
                            Text("\(progress.done) of \(progress.total) drives")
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
                    description: Text("Tap + to add places like Home or Work. Drives that start or end nearby will use the name automatically.")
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
                            Text(String(format: "%.5f, %.5f · %.0f m radius",
                                        loc.latitude, loc.longitude, loc.radius))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
                .onDelete { indexSet in
                    indexSet.forEach { modelContext.delete(locations[$0]) }
                }
            }
        }
        .navigationTitle("Named Locations")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showingAdd = true } label: {
                    Image(systemName: "plus")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showingRefreshOptions = true
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(geocodeProgress != nil)
            }
        }
        .confirmationDialog("Refresh Place Names", isPresented: $showingRefreshOptions) {
            Button("Unlabeled Drives Only") {
                startGeocode(forceAll: false)
            }
            Button("All Drives", role: .destructive) {
                startGeocode(forceAll: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Re-runs reverse geocoding using your current location. \"Unlabeled\" only processes drives that failed to get a name (e.g. recorded offline). \"All Drives\" overwrites existing names.")
        }
        .sheet(isPresented: $showingAdd) {
            NamedLocationFormView(existing: nil)
        }
        .sheet(item: $editingLocation) { loc in
            NamedLocationFormView(existing: loc)
        }
        .onAppear {
            knownNamesOnAppear = Set(locations.map(\.name))
        }
        .onDisappear {
            geocodeTask?.cancel()
            propagateToAllSessions()
        }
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
                guard let session = library.session(drive.id, in: modelContext),
                      let ends = library.endpoints(of: drive, in: modelContext) else { continue }

                let startCoord = ends.start
                let endCoord   = ends.end
                let currentLocations = locations  // capture current named locations

                // Named location takes priority over geocoding
                if forceAll || session.startPlaceName == nil {
                    if let named = currentLocations.name(for: startCoord) {
                        session.startPlaceName = named
                    } else {
                        session.startPlaceName = await reverseGeocode(startCoord)
                        // Throttle to respect geocoding rate limits
                        try? await Task.sleep(for: .milliseconds(350))
                    }
                }

                guard !Task.isCancelled else { break }

                if forceAll || session.endPlaceName == nil {
                    if let named = currentLocations.name(for: endCoord) {
                        session.endPlaceName = named
                    } else {
                        session.endPlaceName = await reverseGeocode(endCoord)
                        try? await Task.sleep(for: .milliseconds(350))
                    }
                }

                try? modelContext.save()
                geocodeProgress = (done: i + 1, total: targets.count)
            }

            geocodeTask = nil
            geocodeProgress = nil
        }
    }

    private func reverseGeocode(_ coordinate: CLLocationCoordinate2D) async -> String? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        return await withCheckedContinuation { continuation in
            request.getMapItems { items, _ in
                continuation.resume(returning: items?.first?.addressRepresentations?.cityName)
            }
        }
    }

    // MARK: - History propagation

    /// Re-evaluates every stored session against the current named locations:
    /// - Applies a named location name when the session's start/end coordinate falls within radius.
    /// - Clears a name that came from a location that has since been deleted or moved away,
    ///   letting the history card fall back to the date label.
    private func propagateToAllSessions() {
        // Names that existed before but are now gone (deleted or renamed).
        let removedNames = knownNamesOnAppear.subtracting(locations.map(\.name))

        func updated(_ current: String?, at coordinate: CLLocationCoordinate2D) -> String? {
            if let name = locations.name(for: coordinate) { return name }
            return current.flatMap { removedNames.contains($0) ? nil : $0 }
        }

        // Matching only needs the light endpoint columns; only drives whose name changes are opened.
        var changed = false
        for drive in library.drives {
            guard let ends = library.endpoints(of: drive, in: modelContext) else { continue }
            let start = updated(drive.startPlaceName, at: ends.start)
            let end = updated(drive.endPlaceName, at: ends.end)
            guard start != drive.startPlaceName || end != drive.endPlaceName,
                  let session = library.session(drive.id, in: modelContext) else { continue }
            session.startPlaceName = start
            session.endPlaceName = end
            changed = true
        }
        if changed { library.save(modelContext) }
    }
}

// MARK: - Add / Edit form

struct NamedLocationFormView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(DriveLibrary.self) private var library

    let existing: NamedLocation?
    var initialCoordinate: CLLocationCoordinate2D? = nil

    @State private var name: String = ""
    @State private var allRoutes: [[CLLocationCoordinate2D]] = []
    @State private var radius: Double = 200
    @State private var radiusText: String = "200"
    @State private var cameraPosition: MapCameraPosition = .automatic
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
                    Text("Location - move map to adjust pin")
                } footer: {
                    if hasCoordinate {
                        Text(String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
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
                                .foregroundStyle(.tertiary)
                        }
                        Slider(value: $radius, in: 50...10000, step: 50)
                            .tint(.accentColor)
                            .onChange(of: radius) { radiusText = String(Int(radius)) }
                        HStack {
                            Text("50 m").font(.caption2).foregroundStyle(.tertiary)
                            Spacer()
                            Text("10 km").font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 4)
                } footer: {
                    Text("Type any value or use the slider. Drives that start or end within this distance use this name instead of the geocoded neighbourhood.")
                }
            }
            .navigationTitle(existing == nil ? "Add Location" : "Edit Location")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save", action: save)
                        .fontWeight(.semibold)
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
        radius = max(50, parsed)
        radiusText = String(Int(radius))
    }

    private func setupInitialState() {
        if let loc = existing {
            name = loc.name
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
        } else if let coord = initialCoordinate ?? CLLocationManager().location?.coordinate {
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
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }

        if let loc = existing {
            loc.name = trimmed
            loc.latitude = coordinate.latitude
            loc.longitude = coordinate.longitude
            loc.radius = radius
        } else {
            modelContext.insert(NamedLocation(
                name: trimmed,
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                radius: radius
            ))
        }
        dismiss()
    }
}
