import XCTest

/// Открывает проект, подготовленный EngineTests.testZPrepareDemoProject. Он лежит в файле версии 0.1,
/// поэтому здесь же проверяется перенос старого проекта.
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
        XCTAssertTrue(app.buttons["project"].firstMatch.waitForExistence(timeout: 30))
        sleep(2)
        shot("00-projects")
        openProject(app)
        let clips = app.descendants(matching: .any).matching(identifier: "clip")
        XCTAssertTrue(clips.firstMatch.waitForExistence(timeout: 20))
        XCTAssertEqual(clips.count, 2)
        XCTAssertTrue(app.staticTexts["Проверка маркера"].exists)
        XCTAssertFalse(app.buttons["Цвет"].exists, "цвета на Cut больше нет")
        sleep(3)
        shot("1-cut")

        // Меню страниц раскрывается поверх и ничего не сдвигает.
        let scrubber = app.descendants(matching: .any)["scrubber"]
        let place = scrubber.frame
        app.buttons["pages"].tap()
        XCTAssertTrue(app.buttons["page-edit"].waitForExistence(timeout: 5))
        sleep(1)
        XCTAssertEqual(scrubber.frame, place, "экран не сдвинулся")
        shot("1a-menu")
        app.buttons["pages"].tap()
        eventually("меню свернулось") { !app.buttons["page-edit"].exists }

        // Пуск и паузу проверяет EngineTests.testPlayAndPause: ролик длится 5 секунд,
        // и на медленной машине он кончается раньше, чем UI-тест находит кнопку «Пауза».

        retry("разрез в позиции курсора") {
            scrubber.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).tap()
            sleep(1)
            app.buttons["Разрезать"].tap()
        } until: { clips.count == 3 }
        app.buttons["Отменить"].tap()
        eventually("отмена разреза") { clips.count == 2 }

        // Перестановка долгим нажатием и перетаскиванием.
        let before = clips.element(boundBy: 0).label
        retry("порядок клипов должен измениться") {
            clips.element(boundBy: 0).press(forDuration: 1.5, thenDragTo: clips.element(boundBy: 1),
                                            withVelocity: .slow, thenHoldForDuration: 1.5)
        } until: { clips.element(boundBy: 0).label != before }
        app.buttons["Отменить"].tap()
        eventually("отмена перестановки") { clips.element(boundBy: 0).label == before }

        // Обрезка за край прямо на ленте.
        clips.element(boundBy: 0).tap()
        let edge = app.descendants(matching: .any)["trimend"]
        XCTAssertTrue(edge.waitForExistence(timeout: 5))
        retry("клип обрезается за край") {
            let start = edge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -30, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.3)
        } until: { clips.element(boundBy: 0).label != before }
        sleep(1)
        shot("2-trimmed")
        app.buttons["Отменить"].tap()

        app.buttons["Маркеры"].tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Hello")
        app.buttons["Добавить"].tap()
        XCTAssertTrue(app.staticTexts["Hello"].firstMatch.waitForExistence(timeout: 5))
        shot("3-markers")
        app.buttons["Готово"].tap()

        app.buttons["16:9"].tap()
        sleep(2)
        shot("5-horizontal")

        // Для быстрого экспорта оставляем один короткий клип.
        clips.element(boundBy: 1).tap()
        app.buttons["Удалить клип"].tap()
        eventually("клип удалён") { clips.count == 1 }
        app.buttons["Экспорт"].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 500))
        shot("6-export")
        XCTAssertTrue(alert.staticTexts["Видео сохранено в «Фото»."].exists)
        alert.buttons["OK"].tap()
        app.buttons["Отменить"].tap()
        eventually("удалённый клип возвращается отменой") { clips.count == 2 }

        // Новый проект и возврат к прежнему.
        app.buttons["Проекты"].tap()
        XCTAssertTrue(app.buttons["newproject"].waitForExistence(timeout: 5))
        app.buttons["newproject"].tap()
        eventually("новый проект пуст") { app.buttons["pages"].exists && clips.count == 0 }
        app.buttons["Проекты"].tap()
        openProject(app)
        eventually("прежний проект на месте") { clips.count == 2 }
    }
}
