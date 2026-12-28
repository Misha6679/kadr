import XCTest

/// Открывает проект, подготовленный EngineTests.testZPrepareDemoProject.
@MainActor
final class CutUITests: XCTestCase {
    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCutPage() {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launch()
        let clips = app.descendants(matching: .any).matching(identifier: "clip")
        XCTAssertTrue(clips.firstMatch.waitForExistence(timeout: 20))
        XCTAssertEqual(clips.count, 2)
        XCTAssertTrue(app.staticTexts["Проверка маркера"].exists)
        sleep(3)
        shot("1-trim")

        // Жмём в одну точку без повторного поиска кнопки: ролик длится 5 секунд
        // и на медленной машине успевал закончиться раньше нажатия на паузу.
        let button = app.buttons["Играть"].frame
        let spot = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: button.midX, dy: button.midY))
        spot.tap()
        XCTAssertTrue(app.buttons["Пауза"].waitForExistence(timeout: 5))
        spot.tap()
        XCTAssertTrue(app.buttons["Играть"].waitForExistence(timeout: 3))

        app.sliders["scrubber"].adjust(toNormalizedSliderPosition: 0.7)
        sleep(1)
        app.buttons["Разрезать"].tap()
        XCTAssertEqual(clips.count, 3, "разрез в позиции курсора")
        app.buttons["Отменить"].tap()
        XCTAssertEqual(clips.count, 2)

        // Перестановка долгим нажатием и перетаскиванием.
        let before = clips.element(boundBy: 0).label
        clips.element(boundBy: 0).press(forDuration: 1.5, thenDragTo: clips.element(boundBy: 1),
                                        withVelocity: .slow, thenHoldForDuration: 1.5)
        sleep(2)
        XCTAssertNotEqual(clips.element(boundBy: 0).label, before, "порядок клипов должен измениться")
        shot("2-moved")

        app.buttons["Цвет"].tap()
        app.sliders.element(boundBy: 1).adjust(toNormalizedSliderPosition: 0.8)
        sleep(2)
        shot("3-color")

        app.buttons["Маркеры"].tap()
        app.textFields.firstMatch.tap()
        app.textFields.firstMatch.typeText("Hello")
        sleep(1)
        shot("4-keyboard")
        app.buttons["Добавить"].tap()
        XCTAssertTrue(app.staticTexts["Hello"].firstMatch.waitForExistence(timeout: 5))

        app.buttons["16:9"].tap()
        sleep(2)
        shot("5-horizontal")

        // Для быстрого экспорта оставляем один короткий клип.
        clips.element(boundBy: 0).tap()
        app.buttons["Удалить клип"].tap()
        XCTAssertEqual(clips.count, 1)
        app.buttons["Экспорт"].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 500))
        shot("6-export")
        XCTAssertTrue(alert.staticTexts["Видео сохранено в «Фото»."].exists)
        alert.buttons["OK"].tap()
        app.buttons["Отменить"].tap()
        XCTAssertEqual(clips.count, 2, "удалённый клип возвращается отменой")
    }
}
