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

        let overlays = app.descendants(matching: .any).matching(identifier: "overlay")
        XCTAssertEqual(overlays.count, 1)
        overlays.firstMatch.tap()
        let right = app.sliders["Вправо"]
        XCTAssertTrue(right.waitForExistence(timeout: 5))
        sleep(1)
        shot("15-overlay")

        // Перенос по времени: середина блока, чтобы не задеть ручки обрезки.
        let undo = app.buttons["Отменить"].firstMatch
        let place = overlays.firstMatch.frame.minX
        let middle = overlays.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(forDuration: 0.1, thenDragTo: middle.withOffset(CGVector(dx: -40, dy: 0)),
                     withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertLessThan(overlays.firstMatch.frame.minX, place - 15, "наложение едет по дорожке за пальцем")
        shot("18-overlay-shifted")
        undo.tap()
        XCTAssertEqual(overlays.firstMatch.frame.minX, place, accuracy: 1)

        let canvas = app.descendants(matching: .any).matching(identifier: "canvas").firstMatch
        let scale = app.sliders["Масштаб"]
        let size = scale.value as? String
        canvas.pinch(withScale: 1.5, velocity: 1)
        sleep(1)
        XCTAssertNotEqual(scale.value as? String, size, "размер меняется двумя пальцами")
        shot("19-overlay-pinched")
        undo.tap()
        XCTAssertEqual(scale.value as? String, size, "щипок отменяется одним нажатием")

        let before = right.value as? String
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            .press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.6)))
        sleep(1)
        XCTAssertNotEqual(right.value as? String, before, "наложение двигается пальцем по кадру")
        shot("16-overlay-moved")
        app.buttons["Разрезать"].firstMatch.tap()
        XCTAssertEqual(overlays.count, 2, "режется выбранное наложение")
        XCTAssertEqual(clips.count, 2)
        app.buttons["Отменить"].firstMatch.tap()
        XCTAssertEqual(overlays.count, 1)
        app.buttons["Переход"].tap()
        XCTAssertTrue(app.sliders["Появление, с"].waitForExistence(timeout: 5))
        shot("17-overlay-fade")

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
