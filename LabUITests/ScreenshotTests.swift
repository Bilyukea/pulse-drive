import XCTest

/// Снимки экранов нового интерфейса Lab на симуляторе (приёмка этапа C). Данные искусственные
/// (аргумент `-labScreenshot`), демо-режим. Файлы пишутся в папку из TEST_RUNNER_SCREENSHOT_DIR.
final class ScreenshotTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private var folder: URL? {
        ProcessInfo.processInfo.environment["SCREENSHOT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func launch(_ state: String, largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-labScreenshot", state, "-lab.mode.v2", "demo", "-trip.summaryDismissed", "none"]
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        }
        app.launch()
        return app
    }

    private func save(_ name: String) {
        let size = XCUIScreen.main.screenshot().image.size
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let folder else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(Int(size.width))x\(Int(size.height))-\(name).png")
        try? png.write(to: file)
    }

    private func shootTrip(_ state: String, screen: String, largeText: Bool = false) {
        let app = launch(state, largeText: largeText)
        XCTAssertTrue(app.descendants(matching: .any)["trip.\(screen)"].waitForExistence(timeout: 30), "нет экрана \(screen)")
        sleep(3)
        save(largeText ? "\(state)-large" : state)
        app.terminate()
    }

    func testTripStates() {
        shootTrip("parked", screen: "parked")
        shootTrip("driving", screen: "driving")
        shootTrip("driving-gps", screen: "driving")
        shootTrip("navigation", screen: "navigation")
        shootTrip("summary", screen: "summary")
    }

    func testLargeText() {
        shootTrip("parked", screen: "parked", largeText: true)
        shootTrip("driving", screen: "driving", largeText: true)
    }

    func testOtherTabs() {
        let app = launch("parked")
        XCTAssertTrue(app.descendants(matching: .any)["trip.parked"].waitForExistence(timeout: 30))
        for (tab, name) in [("История", "history"), ("Карта", "map"), ("Авто", "auto")] {
            app.tabBars.buttons[tab].tap()
            sleep(3)
            save("tab-\(name)")
        }
        app.terminate()
    }
}
