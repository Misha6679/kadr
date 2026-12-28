import XCTest

/// Идёт после CutUITests и EditUITests, на том же проекте.
@MainActor
final class GradeUITests: XCTestCase {
    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testColorPage() {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Color"].tap()
        let clips = app.descendants(matching: .any).matching(identifier: "colorclip")
        let nodes = app.descendants(matching: .any).matching(identifier: "node")
        XCTAssertTrue(clips.firstMatch.waitForExistence(timeout: 20))
        XCTAssertEqual(clips.count, 3, "два клипа и наложение")
        XCTAssertEqual(nodes.count, 1)
        app.sliders["Экспозиция"].adjust(toNormalizedSliderPosition: 0.4)
        sleep(2)
        shot("20-color")

        app.buttons["Круги"].tap()
        let wheel = app.descendants(matching: .any)["Цветовой круг"]
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        let before = wheel.value as? String
        let center = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: 30, dy: 25)))
        sleep(2)
        XCTAssertNotEqual(wheel.value as? String, before, "точка круга идёт за пальцем")
        shot("21-wheels")

        app.buttons["Добавить ноду"].tap()
        app.buttons["Параллельная"].tap()
        sleep(1)
        XCTAssertEqual(nodes.count, 2)
        app.buttons["Нода"].tap()
        sleep(1)
        shot("22-parallel")

        app.buttons["Добавить ноду"].tap()
        app.buttons["CST"].tap()
        sleep(1)
        XCTAssertEqual(nodes.count, 3)
        XCTAssertTrue(app.buttons["Удалить ноду"].waitForExistence(timeout: 5))
        shot("23-cst")
        app.buttons["Удалить ноду"].tap()
        sleep(1)
        XCTAssertEqual(nodes.count, 2)
        app.buttons["Отменить"].firstMatch.tap()
        sleep(1)
        XCTAssertEqual(nodes.count, 3)

        clips.element(boundBy: 2).tap()
        sleep(2)
        XCTAssertEqual(nodes.count, 1, "у наложения свой граф")
        shot("24-overlay-color")
    }
}
