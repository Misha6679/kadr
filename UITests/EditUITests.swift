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
        openProject(app)
        openPage("edit", app)
        let clips = app.descendants(matching: .any).matching(identifier: "editclip")
        XCTAssertTrue(clips.firstMatch.waitForExistence(timeout: 20))
        sleep(3)
        shot("7-edit")
        let canvas = app.descendants(matching: .any).matching(identifier: "canvas").firstMatch
        let size = canvas.frame.size

        // Все дорожки помещаются: вверх и вниз лента не ездит, даже если вести по ней наискосок.
        let ruler = app.descendants(matching: .any).matching(identifier: "ruler").firstMatch
        let level = clips.firstMatch.frame.minY, line = ruler.frame.minY
        let middle = clips.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for shift in [CGVector(dx: 0, dy: -60), CGVector(dx: -30, dy: 60)] {
            middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(shift), withVelocity: .default, thenHoldForDuration: 0.3)
            XCTAssertEqual(clips.firstMatch.frame.minY, level, accuracy: 1, "дорожки стоят на месте")
            XCTAssertEqual(ruler.frame.minY, line, accuracy: 1, "линейка стоит на месте")
        }
        XCTAssertGreaterThanOrEqual(ruler.frame.height, 36, "по линейке легко попасть")
        // Палец на линейке ведёт курсор.
        let clock = app.staticTexts.matching(NSPredicate(format: "label MATCHES '0:0[0-9][.,][0-9]'")).firstMatch
        let before = clock.label
        retry("курсор едет за пальцем") {
            ruler.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: ruler.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)))
        } until: { clock.label != before }
        shot("7b-ruler")

        /// Поднимает панель инструмента и ждёт её.
        func open(_ tool: String) {
            let close = app.buttons["Закрыть панель"]
            if close.exists { close.tap(); eventually("панель закрылась") { !close.exists } }
            app.buttons[tool].firstMatch.tap()
            XCTAssertTrue(close.waitForExistence(timeout: 5), tool)
        }
        func closePanel() {
            app.buttons["Закрыть панель"].tap()
            eventually("панель закрылась") { !app.buttons["Закрыть панель"].exists }
        }

        clips.element(boundBy: 1).tap()
        XCTAssertTrue(app.buttons["Скорость"].waitForExistence(timeout: 5), "под дорожками инструменты клипа")
        sleep(1)
        shot("7a-tools")
        open("Движение")
        app.sliders["Масштаб"].adjust(toNormalizedSliderPosition: 0.1)
        app.buttons["Добавить ключ"].tap()
        XCTAssertTrue(app.staticTexts["Ключей: 1"].waitForExistence(timeout: 5))
        XCTAssertEqual(canvas.frame.size, size, "видео не меняет размер, когда открыта панель")
        shot("8-motion")

        open("Скорость")
        shot("9-speed")
        app.buttons["Кривая"].tap()
        let curve = app.descendants(matching: .any)["Кривая скорости"]
        XCTAssertTrue(curve.waitForExistence(timeout: 5))
        XCTAssertEqual(curve.value as? String, "Точек: 2")
        app.buttons["Замедлить середину"].tap()
        eventually("готовая форма") { curve.value as? String == "Точек: 6" }
        retry("касание ставит точку") {
            curve.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.7)).tap()
        } until: { curve.value as? String == "Точек: 7" }
        sleep(2)
        shot("9a-ramp")
        closePanel()
        sleep(1)
        shot("9b-ramp-track")

        open("Переход")
        app.buttons["Шторка"].tap()
        XCTAssertTrue(app.sliders["Длина, с"].waitForExistence(timeout: 5))
        sleep(1)
        shot("10-transition")

        // Установка из каталога по сети.
        app.buttons["Каталог"].tap()
        let install = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Установить '")).firstMatch
        XCTAssertTrue(install.waitForExistence(timeout: 10))
        shot("10a-catalog")
        let name = String(install.label.dropFirst("Установить ".count))
        install.tap()
        eventually("плагин установлен", seconds: 60) { app.images["Установлен"].exists }
        app.buttons["Готово"].tap()
        let plugin = app.buttons[name]
        XCTAssertTrue(plugin.waitForExistence(timeout: 10), "установленный переход в списке")
        app.buttons["Растворение"].swipeLeft()
        plugin.tap()
        sleep(3)
        shot("10b-plugin")
        open("Плагины")
        shot("10c-effects")
        closePanel()

        let overlays = app.descendants(matching: .any).matching(identifier: "overlay")
        XCTAssertEqual(overlays.count, 1)
        overlays.firstMatch.tap()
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

        open("Движение")
        let right = app.sliders["Вправо"]
        let scale = app.sliders["Масштаб"]
        let zoom = scale.value as? String
        retry("размер меняется двумя пальцами") {
            canvas.pinch(withScale: 1.5, velocity: 1)
        } until: { scale.value as? String != zoom }
        sleep(1)
        shot("19-overlay-pinched")
        undo.tap()
        eventually("щипок отменяется одним нажатием") { scale.value as? String == zoom }

        let shift = right.value as? String
        retry("наложение двигается пальцем по кадру") {
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.6)))
        } until: { right.value as? String != shift }
        sleep(1)
        shot("16-overlay-moved")
        closePanel()
        app.buttons["Разрезать"].firstMatch.tap()
        eventually("режется выбранное наложение") { overlays.count == 2 }
        XCTAssertEqual(clips.count, 2)
        undo.tap()
        eventually("отмена разреза наложения") { overlays.count == 1 }
        open("Плавность")
        XCTAssertTrue(app.sliders["Появление, с"].waitForExistence(timeout: 5))
        shot("17-overlay-fade")
        closePanel()

        app.buttons["Снять выделение"].tap()
        app.buttons["Текст"].firstMatch.tap()
        let field = app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "панель текста открывается сама")
        field.tap()
        field.typeText(" Hello")
        sleep(1)
        shot("11-typing")
        app.buttons["Готово"].tap()
        sleep(1)
        shot("12-text")
        closePanel()
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "text").count, 1)

        app.descendants(matching: .any).matching(identifier: "music").firstMatch.tap()
        open("Звук")
        XCTAssertTrue(app.sliders["Затухание"].waitForExistence(timeout: 5))
        shot("13-music")
        closePanel()
        app.buttons["Играть"].firstMatch.tap()
        sleep(2)
        shot("14-playing")
    }
}
