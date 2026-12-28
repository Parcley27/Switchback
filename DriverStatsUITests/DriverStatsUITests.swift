//
//  DriverStatsUITests.swift
//  DriverStatsUITests
//
//  Created by Pierce Oxley on 7/6/26.
//

import XCTest

/// Launching and moving around. These need no drives and never start a recording.
final class NavigationUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testLaunchesOnTheRecordTab() {
        let app = XCUIApplication.launchSwitchback()
        XCTAssertTrue(app.navigationBars["Ready to Record"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.tabBars.buttons["Record"].isSelected)
        XCTAssertTrue(app.buttons["Start Recording"].exists)
    }

    @MainActor
    func testEveryTabOpens() {
        let app = XCUIApplication.launchSwitchback()
        app.open(tab: "Live"); XCTAssertTrue(app.navigationBars["Live Sensors"].waitForExistence(timeout: 10))
        app.open(tab: "Map"); XCTAssertTrue(app.staticTexts["Smoothness Score"].waitForExistence(timeout: 20))
        app.open(tab: "History"); XCTAssertTrue(app.navigationBars["History"].waitForExistence(timeout: 10))
        app.open(tab: "Settings"); XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        app.open(tab: "Record"); XCTAssertTrue(app.navigationBars["Ready to Record"].waitForExistence(timeout: 10))
    }
}

/// History and Settings with three made-up drives, placed where the app looks for test drives.
/// They are removed again afterwards and never enter the app's own store.
final class DrivesUITests: XCTestCase {
    @MainActor
    override func setUp() async throws {
        continueAfterFailure = false
        // Xcode installs the app at its first launch, and until then there is no folder to copy to.
        if !TestDrivesInstaller.appIsInstalled { XCUIApplication().launch(); XCUIApplication().terminate() }
        try TestDrivesInstaller.install()
        addTeardownBlock { @MainActor in
            XCUIApplication().terminate()
            TestDrivesInstaller.remove()
        }
    }

    @MainActor
    func testOpensADriveFromHistory() {
        let app = XCUIApplication.launchSwitchback()
        app.open(tab: "History")
        app.drive("Zebra Flats → Maple Ridge").scrollIntoView(in: app).tap()
        XCTAssertTrue(app.navigationBars["Zebra Flats → Maple Ridge"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["top speed"].firstMatch.waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["History"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testSearchFindsADriveByPlace() {
        let app = XCUIApplication.launchSwitchback()
        app.open(tab: "History")
        let field = app.searchFields.firstMatch
        if !field.waitForExistence(timeout: 5) { app.swipeDown() }   // tucked away until the list is pulled down
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("quarry")
        XCTAssertTrue(app.drive("Quarry").waitForExistence(timeout: 10))
        XCTAssertFalse(app.drive("Harbour → Hilltop").exists)
        field.typeText("zzz")
        XCTAssertTrue(app.staticTexts["No results"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testTheSettingsSwitchHidesTestDrives() {
        let app = XCUIApplication.launchSwitchback()
        app.open(tab: "Settings")
        let toggle = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'Show test drives'")).firstMatch
        toggle.scrollIntoView(in: app)
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.flip()
        XCTAssertEqual(toggle.value as? String, "0")
        app.open(tab: "History")
        XCTAssertTrue(app.drive("Quarry").waitForNonExistence(timeout: 10))

        app.open(tab: "Settings")
        toggle.flip()   // back to how it was
        XCTAssertEqual(toggle.value as? String, "1")
        app.open(tab: "History")
        XCTAssertTrue(app.drive("Quarry").scrollIntoView(in: app).exists)
    }
}

// MARK: - Helpers

@MainActor
private extension XCUIApplication {
    /// Launches the app and answers the location prompt, if this simulator shows one, for this run only.
    static func launchSwitchback() -> XCUIApplication {
        let app = XCUIApplication()
        // Launch arguments override saved settings, without changing them.
        app.launchArguments = ["-ds.showDrivingScore", "YES"]
        app.launch()
        let once = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Once"]
        if once.waitForExistence(timeout: 5) { once.tap() }
        return app
    }

    func open(tab: String) {
        let button = tabBars.buttons[tab]
        XCTAssertTrue(button.waitForExistence(timeout: 20), "no \(tab) tab")
        button.tap()
    }

    func drive(_ label: String) -> XCUIElement { staticTexts[label].firstMatch }
}

@MainActor
private extension XCUIElement {
    @discardableResult
    func scrollIntoView(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        _ = waitForExistence(timeout: 10)
        for _ in 0..<12 where !(exists && isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(exists && isHittable, "couldn't scroll to \(self)", file: file, line: line)
        return self
    }

    /// Taps the knob itself: a tap in the middle of the row lands on its text.
    func flip() {
        let before = value as? String
        coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", before ?? ""), object: self)], timeout: 5)
    }
}

/// Copies UITestDrives.store into the app's container. Possible only in the simulator, where the test
/// runner can reach other apps' folders.
private enum TestDrivesInstaller {
    private static let names = ["TestDrives.store", "TestDrives.store-wal", "TestDrives.store-shm", ".TestDrives_SUPPORT", "TestDrives.from-tests"]

    private static func folder() -> URL? {
        let containers = URL(filePath: NSHomeDirectory()).deletingLastPathComponent()
        let all = (try? FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)) ?? []
        return all.first {
            NSDictionary(contentsOf: $0.appending(path: ".com.apple.mobile_container_manager.metadata.plist"))?["MCMMetadataIdentifier"] as? String == "dev.PierceOxley.Switchback"
        }?.appending(path: "Library/Application Support")
    }

    static var appIsInstalled: Bool { folder() != nil }

    static func install() throws {
        #if targetEnvironment(simulator)
        let folder = try XCTUnwrap(folder(), "Switchback isn't installed on this simulator")
        let store = folder.appending(path: "TestDrives.store"), marker = folder.appending(path: "TestDrives.from-tests")
        if FileManager.default.fileExists(atPath: marker.path) { remove() }   // a run that was stopped halfway
        try XCTSkipIf(FileManager.default.fileExists(atPath: store.path), "this simulator has test drives of its own")
        let source = try XCTUnwrap(Bundle(for: DrivesUITests.self).url(forResource: "UITestDrives", withExtension: "store"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: marker)
        try FileManager.default.copyItem(at: source, to: store)
        #else
        throw XCTSkip("needs the simulator")
        #endif
    }

    static func remove() {
        guard let folder = folder(), FileManager.default.fileExists(atPath: folder.appending(path: "TestDrives.from-tests").path) else { return }
        for name in names { try? FileManager.default.removeItem(at: folder.appending(path: name)) }
    }
}
