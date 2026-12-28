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
        var place: CGFloat = 0
        retry("наложение едет по дорожке за пальцем") {
            place = overlays.firstMatch.frame.minX
            let middle = overlays.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            middle.press(forDuration: 0.1, thenDragTo: middle.withOffset(CGVector(dx: -40, dy: 0)),
                         withVelocity: .slow, thenHoldForDuration: 0.3)
        } until: { overlays.firstMatch.frame.minX < place - 15 }
        shot("18-overlay-shifted")
        undo.tap()
        eventually("отмена переноса") { abs(overlays.firstMatch.frame.minX - place) < 1 }

        let canvas = app.descendants(matching: .any).matching(identifier: "canvas").firstMatch
        let scale = app.sliders["Масштаб"]
        let size = scale.value as? String
        retry("размер меняется двумя пальцами") {
            canvas.pinch(withScale: 1.5, velocity: 1)
        } until: { scale.value as? String != size }
        sleep(1)
        shot("19-overlay-pinched")
        undo.tap()
        eventually("щипок отменяется одним нажатием") { scale.value as? String == size }

        let before = right.value as? String
        retry("наложение двигается пальцем по кадру") {
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.6)))
        } until: { right.value as? String != before }
        sleep(1)
        shot("16-overlay-moved")
        app.buttons["Разрезать"].firstMatch.tap()
        eventually("режется выбранное наложение") { overlays.count == 2 }
        XCTAssertEqual(clips.count, 2)
        app.buttons["Отменить"].firstMatch.tap()
        eventually("отмена разреза наложения") { overlays.count == 1 }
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
