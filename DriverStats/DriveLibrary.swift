//
//  DriveLibrary.swift
//  DriverStats
//
//  The app's in-memory list of every drive, shared by History, the map, trips, and statistics.
//

import CoreData
import CoreLocation
import Foundation
import SwiftData

@MainActor
@Observable
final class DriveLibrary {
    /// Every drive, newest first. Includes a drive that is still being recorded.
    private(set) var drives: [DriveSummary] = []
    /// Totals over finished drives; from disk until the first load completes.
    private(set) var stats: CachedStats?
    private(set) var isLoaded = false
    /// Changes whenever `drives` does; cheap to use as a task id.
    private(set) var revision = 0

    /// Whether test drives, if installed, appear in lists, the map, and statistics.
    var showTestDrives = (UserDefaults.standard.object(forKey: "ds.showTestDrives") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(showTestDrives, forKey: "ds.showTestDrives")
            setNeedsReload()
        }
    }

    let container: ModelContainer
    @ObservationIgnored private var index: DriveIndex?
    @ObservationIgnored private var searchText = SearchText()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var reloadAgain = false
    @ObservationIgnored private var upgradeTask: Task<Void, Never>?
    @ObservationIgnored private var tripDrives: [RowID: [DriveSummary]] = [:]

    /// Opened the first time test drives are shown; nil when none are installed.
    @ObservationIgnored private lazy var testStore: (container: ModelContainer, index: DriveIndex)? = {
        guard TestDrives.isInstalled else { return nil }
        do {
            let container = try TestDrives.open()
            return (container, try DriveIndex(storeURL: TestDrives.storeURL))
        } catch {
            print("[DriveLibrary] test drives could not be opened: \(error)")
            return nil
        }
    }()

    init(container: ModelContainer) {
        self.container = container
        stats = StatsCache.load()
        // didSave covers this app's own writes; the remote-change notification covers iCloud imports.
        for name in [ModelContext.didSave, .NSPersistentStoreRemoteChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.setNeedsReload() }
            })
        }
    }

    // MARK: Loading

    /// Starts a reload, or marks one as needed if a load is running. A burst of saves therefore
    /// costs at most one extra load, never one per save.
    func setNeedsReload() {
        guard reloadTask == nil else { reloadAgain = true; return }
        reloadTask = Task {
            repeat {
                reloadAgain = false
                await reload()
                try? await Task.sleep(for: .milliseconds(200))
            } while reloadAgain
            reloadTask = nil
        }
    }

    func reload() async {
        let startRevision = revision
        let test = showTestDrives ? (try? await testStore?.index.allDrives()) ?? [] : []
        do {
            await publish(try await openIndex().allDrives(), test, ifStill: startRevision)
        } catch {
            print("[DriveLibrary] column read failed (\(error)); reading through SwiftData")
            guard let slow = try? await FallbackReader(modelContainer: container).allDrives() else { return }
            await publish(slow, test, ifStill: startRevision)
        }
        upgradeIfNeeded()
    }

    private struct Derived: Sendable { let drives: [DriveSummary]; let stats: CachedStats; let text: SearchText; let trips: [RowID: [DriveSummary]] }

    private func publish(_ real: [DriveSummary], _ test: [DriveSummary], ifStill startRevision: Int) async {
        let old = drives
        let derived = await Task.detached(priority: .userInitiated) { [searchText, isLoaded] () -> Derived? in
            let loaded = test.isEmpty ? real : Self.combined(real, test)
            if isLoaded && loaded == old { return nil }
            return Derived(drives: loaded, stats: CachedStats.build(from: loaded.filter { !$0.isDraft }),
                           text: SearchText(loaded, reusing: searchText), trips: Self.byTrip(loaded))
        }.value
        // The list changed while this was loading (a delete, or another reload): it may be out of date.
        guard revision == startRevision else { setNeedsReload(); return }
        if let derived {
            drives = derived.drives
            searchText = derived.text
            tripDrives = derived.trips
            revision += 1
            if derived.stats != stats {
                stats = derived.stats
                Task.detached(priority: .utility) { StatsCache.save(derived.stats) }
            }
        }
        isLoaded = true
    }

    /// Both lists together, newest first. Trips live in the real store, so test drives have none.
    private nonisolated static func combined(_ real: [DriveSummary], _ test: [DriveSummary]) -> [DriveSummary] {
        let marked = test.map { drive in
            var drive = drive
            drive.id.isTest = true
            drive.tripID = nil
            return drive
        }
        return (real + marked).sorted { $0.startDate > $1.startDate }
    }

    /// Each trip's drives, oldest first.
    private nonisolated static func byTrip(_ drives: [DriveSummary]) -> [RowID: [DriveSummary]] {
        var out: [RowID: [DriveSummary]] = [:]
        for d in drives.reversed() { if let id = d.tripID { out[id, default: []].append(d) } }
        return out
    }

    /// Upgrades drives from earlier versions, whether already here at launch or arriving through
    /// iCloud later. A drive that fails is retried only after some other save, so this can't spin.
    private func upgradeIfNeeded() {
        guard upgradeTask == nil, drives.contains(where: { $0.needsUpgrade && !$0.isDraft }) else { return }
        let threshold = AnalysisSettings.stored().surfaceThreshold
        upgradeTask = Task(priority: .utility) {
            await forEachStore { await $0.upgrade($1, surfaceThreshold: threshold) }
            upgradeTask = nil
        }
    }

    /// Runs library-wide work on each store in use, with the listed drives that belong to it.
    func forEachStore(_ work: (StoreMaintenance, [DriveSummary]) async -> Void) async {
        let listed = drives
        await work(StoreMaintenance(container: container), listed.filter { !$0.isTest })
        let test = listed.filter(\.isTest)
        if !test.isEmpty, let testStore { await work(StoreMaintenance(container: testStore.container), test) }
    }

    private func openIndex() throws -> DriveIndex {
        if let index { return index }
        guard let url = container.configurations.first?.url else { throw CocoaError(.fileNoSuchFile) }
        let opened = try DriveIndex(storeURL: url)
        index = opened
        return opened
    }

    func routes(_ ids: [RowID], maxPoints: Int) async -> [RowID: [CLLocationCoordinate2D]] {
        var out = (try? await openIndex().routes(ids.filter { !$0.isTest }, maxPoints: maxPoints)) ?? [:]
        let test = ids.filter(\.isTest)
        if !test.isEmpty, let found = try? await testStore?.index.routes(test, maxPoints: maxPoints) {
            for (id, route) in found { out[RowID(key: id.key, isTest: true)] = route }
        }
        return out
    }

    // MARK: Lookup

    func drives(inTrip trip: Trip) -> [DriveSummary] {
        guard let id = trip.persistentModelID.rowID else { return [] }
        return tripDrives[id] ?? []
    }

    /// Drives (newest first) whose place label or date contains `query`, ignoring case.
    func search(_ query: String) -> [DriveSummary] {
        searchText.matches(query).map { drives[$0] }
    }

    /// Where a drive has to be loaded, edited, and saved.
    func context(for id: RowID, default context: ModelContext) -> ModelContext {
        id.isTest ? testStore?.container.mainContext ?? context : context
    }

    /// Saves edits made through `session(_:in:)`, whichever store they were in.
    func save(_ context: ModelContext) {
        try? context.save()
        if showTestDrives, let test = testStore?.container.mainContext, test.hasChanges { try? test.save() }
    }

    /// Loads the full model for one drive. Nil if it was deleted, e.g. from another device.
    func session(_ id: RowID, in context: ModelContext) -> DriveSession? {
        guard let start = drives.first(where: { $0.id == id })?.startDate else { return nil }
        let descriptor = FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == start })
        return (try? self.context(for: id, default: context).fetch(descriptor))?.first { $0.persistentModelID.rowID?.key == id.key }
    }

    /// Start and end of a drive's route; nil without a drawable one. Opens the recording only for
    /// a drive that has not been upgraded yet.
    func endpoints(of drive: DriveSummary, in context: ModelContext) -> (start: CLLocationCoordinate2D, end: CLLocationCoordinate2D)? {
        if drive.routePointCount >= 2 { return (drive.startCoordinate, drive.endCoordinate) }
        guard drive.needsUpgrade, let route = session(drive.id, in: context)?.route, route.isLine,
              let start = route.start, let end = route.end else { return nil }
        return (start, end)
    }

    /// Removes drives from the list right away, then from the store.
    func delete(_ ids: Set<RowID>, in context: ModelContext) {
        for id in ids { session(id, in: context).map(self.context(for: id, default: context).delete) }
        drives.removeAll { ids.contains($0.id) }
        searchText = SearchText(drives, reusing: searchText)
        tripDrives = Self.byTrip(drives)
        revision += 1
        save(context)
        setNeedsReload()
    }
}

/// Lowercased label and date text for every drive, built once per load instead of per keystroke.
nonisolated struct SearchText: Sendable {
    private struct Entry: Sendable { let start: Date; let label: String?; let bytes: [UInt8] }
    private var entries: [Entry] = []
    private var byID: [RowID: Int] = [:]

    init() {}

    init(_ drives: [DriveSummary], reusing old: SearchText) {
        entries.reserveCapacity(drives.count); byID.reserveCapacity(drives.count)
        for (i, d) in drives.enumerated() {
            byID[d.id] = i
            let label = d.routeLabel
            if let j = old.byID[d.id], old.entries[j].start == d.startDate, old.entries[j].label == label {
                entries.append(old.entries[j]); continue
            }
            // NUL keeps a query from matching across the label/date boundary.
            let text = (label ?? "") + "\0" + d.startDate.formatted(date: .abbreviated, time: .shortened)
            entries.append(Entry(start: d.startDate, label: label, bytes: Self.normalized(text)))
        }
    }

    func matches(_ query: String) -> [Int] {
        let needle = Self.normalized(query)
        guard !needle.isEmpty else { return Array(entries.indices) }
        return entries.indices.filter { i in
            entries[i].bytes.withUnsafeBytes { hay in
                needle.withUnsafeBytes { memmem(hay.baseAddress!, hay.count, $0.baseAddress!, $0.count) != nil }
            }
        }
    }

    private static func normalized(_ s: String) -> [UInt8] {
        Array(s.lowercased().precomposedStringWithCanonicalMapping.utf8)
    }
}

/// Used only if Core Data can't open the store. Slow, but keeps every drive reachable.
@ModelActor
private actor FallbackReader {
    func allDrives() throws -> [DriveSummary] {
        var newestFirst = FetchDescriptor<DriveSession>(sortBy: [SortDescriptor(\.startDate, order: .reverse)])
        newestFirst.includePendingChanges = false  // sorted identifier fetches throw otherwise
        let ids = try modelContext.fetchIdentifiers(newestFirst)
        return ids.compactMap { id in
            autoreleasepool {
                let context = ModelContext(modelContainer)  // one per drive, so recordings are freed as we go
                guard let rowID = id.rowID, let s = context.model(for: id) as? DriveSession else { return nil }
                return DriveSummary(s, id: rowID)
            }
        }
    }
}

extension DriveSummary {
    nonisolated init(_ s: DriveSession, id: RowID) {
        let r = s.recording
        self.init(
            id: id, tripID: s.trip?.persistentModelID.rowID, startDate: s.startDate,
            durationSeconds: s.durationSeconds, stoppingTimeSeconds: s.stoppingTimeSeconds, totalDistanceM: s.totalDistanceM,
            stopCount: s.stopCount, maxSpeedMps: s.maxSpeedMps, avgSpeedMps: s.avgSpeedMps,
            avgMovingSpeedMps: s.avgMovingSpeedMps, smoothnessScore: s.smoothnessScore,
            hardAccelCount: s.hardAccelCount, hardBrakingCount: s.hardBrakingCount,
            hardCorneringCount: s.hardCorneringCount, surfaceEventCount: s.surfaceEventCount,
            peakNetAccel: s.peakNetAccel, peakForward: s.peakForward, peakBraking: s.peakBraking,
            peakRight: s.peakRight, peakLeft: s.peakLeft, rmsNet: s.rmsNet, peakNetJerk: s.peakNetJerk,
            driveModeRaw: s.driveModeRaw, lapSplitCount: r?.lapSplitCount ?? 0,
            startPlaceName: s.startPlaceName, endPlaceName: s.endPlaceName, isDraft: s.isDraft,
            thumbnailPolyline: r == nil ? s.thumbnailPolyline : r?.outline, routePointCount: r?.routePointCount ?? 0,
            startLatitude: r?.startLatitude ?? 0, startLongitude: r?.startLongitude ?? 0,
            endLatitude: r?.endLatitude ?? 0, endLongitude: r?.endLongitude ?? 0,
            needsUpgrade: (r?.surfaceEventsVersion ?? -1) < DriveSession.currentSurfaceEventsVersion)
    }
}
