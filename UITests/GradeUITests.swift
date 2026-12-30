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
        openProject(app)
        openPage("color", app)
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
        retry("точка круга идёт за пальцем") {
            let center = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            center.press(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: 30, dy: 25)))
        } until: { wheel.value as? String != before }
        sleep(2)
        shot("21-wheels")

        app.buttons["Кривые"].tap()
        let curve = app.descendants(matching: .any)["Кривая"]
        XCTAssertTrue(curve.waitForExistence(timeout: 5))
        retry("касание ставит точку кривой") {
            let start = curve.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.3))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -20)))
        } until: { curve.value as? String == "Точек: 3" }
        app.buttons["Скопы"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["scope"].waitForExistence(timeout: 5))
        sleep(4)
        shot("25-curves-scope")
        for (name, picture) in [("Кожа", "25a-skin"), ("CIE", "25b-cie"), ("RGB", "25c-rgb")] {
            app.buttons[name].tap()
            sleep(3)
            shot(picture)
        }
        app.buttons["Waveform"].tap()
        app.buttons["Скопы"].tap()

        app.buttons["Маска"].tap()
        // Середина строки — это подпись, переключатель у правого края.
        app.switches["По цвету"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        eventually("настройки выбора по цвету") { app.sliders["Оттенок"].exists }
        app.sliders["Ширина"].adjust(toNormalizedSliderPosition: 0.2)
        app.buttons["Показать маску"].tap()
        sleep(3)
        shot("26-qualifier")
        app.buttons["Скрыть маску"].tap()
        app.buttons["Пипетка"].tap()
        let picker = app.descendants(matching: .any)["Выбор цвета"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        sleep(2)
        // Пока кадр не готов, пипетка касание пропускает и ждёт следующего.
        retry("после пипетки видна маска") {
            if picker.exists { picker.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.4)).tap() }
        } until: { app.buttons["Скрыть маску"].exists }
        sleep(3)
        shot("27-picked")

        // Форма: контур на экране должен совпасть с белым пятном маски.
        app.switches["По цвету"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Без формы' OR value CONTAINS 'Без формы'")).firstMatch.tap()
        app.buttons["Овал"].tap()
        let shape = app.descendants(matching: .any)["Форма маски"]
        XCTAssertTrue(shape.waitForExistence(timeout: 10))
        let place = shape.value as? String
        retry("форма идёт за пальцем") {
            let center = shape.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            center.press(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: 70, dy: 30)))
        } until: { shape.value as? String != place }
        sleep(3)
        shot("28-window")

        app.buttons["Добавить ноду"].tap()
        app.buttons["Параллельная"].tap()
        eventually("параллельная нода") { nodes.count == 2 }
        app.buttons["Нода"].tap()
        sleep(1)
        shot("22-parallel")

        app.buttons["Добавить ноду"].tap()
        app.buttons["CST"].tap()
        eventually("нода CST") { nodes.count == 3 }
        XCTAssertTrue(app.buttons["Удалить ноду"].waitForExistence(timeout: 5))
        shot("23-cst")
        app.buttons["Удалить ноду"].tap()
        eventually("удаление ноды") { nodes.count == 2 }
        app.buttons["Отменить"].firstMatch.tap()
        eventually("отмена удаления") { nodes.count == 3 }

        clips.element(boundBy: 2).tap()
        eventually("у наложения свой граф") { nodes.count == 1 }
        sleep(1)
        shot("24-overlay-color")

        // Копирование: весь граф первого клипа на второй, потом сразу на все.
        let copying = app.buttons["Копировать и вставить цвет"]
        clips.element(boundBy: 0).tap()
        eventually("граф первого клипа") { nodes.count == 3 }
        copying.tap()
        shot("29-copy-menu")
        app.buttons["Все ноды клипа"].tap()
        clips.element(boundBy: 1).tap()
        eventually("второй клип ещё без правок") { nodes.count == 1 }
        // Нажатие в меню на медленной машине теряется: меню остаётся открытым, и нажать надо ещё раз.
        func paste(_ title: String) {
            let item = app.buttons[title]
            if !item.exists { copying.tap() }
            if item.waitForExistence(timeout: 10) { item.tap() }
        }
        retry("граф вставлен во второй клип", { paste("В этот клип") }) { nodes.count >= 2 }
        app.buttons["Отменить"].firstMatch.tap()
        eventually("вставка отменяется") { nodes.count == 1 }
        retry("граф вставлен во все клипы", { paste("Во все клипы сразу") }) { nodes.count >= 2 }
        clips.element(boundBy: 2).tap()
        eventually("и в наложение") { nodes.count >= 2 }
        sleep(1)
        shot("29a-pasted")
    }
}
