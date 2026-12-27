import XCTest

@MainActor
final class EditUITests: XCTestCase {
    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testEditPage() {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Edit"].tap()
        let clips = app.descendants(matching: .any).matching(identifier: "editclip")
        XCTAssertTrue(clips.firstMatch.waitForExistence(timeout: 20))
        sleep(2)
        shot("7-edit")

        clips.element(boundBy: 1).tap()
        app.sliders["Масштаб"].adjust(toNormalizedSliderPosition: 0.1)
        app.buttons["Добавить ключ"].tap()
        XCTAssertTrue(app.staticTexts["Ключей: 1"].waitForExistence(timeout: 5))
        shot("8-motion")
        app.buttons["Эффекты"].tap()
        app.sliders["Виньетка"].adjust(toNormalizedSliderPosition: 0.8)
        sleep(1)
        shot("9-effects")
        app.buttons["Переход"].tap()
        sleep(1)
        shot("10-transition")

        app.buttons["Текст"].firstMatch.tap()
        let field = app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(" Hello")
        sleep(1)
        shot("11-typing")
        app.buttons["Готово"].tap()
        sleep(1)
        shot("12-text")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "text").count, 1)

        app.descendants(matching: .any).matching(identifier: "music").firstMatch.tap()
        XCTAssertTrue(app.sliders["Затухание"].waitForExistence(timeout: 5))
        shot("13-music")
        app.buttons["Играть"].firstMatch.tap()
        sleep(2)
        shot("14-playing")
    }
}
