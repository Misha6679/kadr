import XCTest

/// Чат с подставными ответами: сети и настоящего ключа здесь нет. Идёт последним.
@MainActor
final class TalkUITests: XCTestCase {
    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testChat() {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchArguments = ["-fakeClaude"]
        app.launch()
        openProject(app)
        openPage("chat", app)
        let message = app.descendants(matching: .any).matching(identifier: "message").firstMatch
        throughClaudeApp(app, message)

        app.buttons["Настройки чата"].tap()
        XCTAssertTrue(app.buttons["Приложение Claude"].waitForExistence(timeout: 10))
        shot("28b-settings-app")
        app.buttons["Opus 5.6, самая сильная"].tap()
        if !app.buttons["Начать новый чат"].exists { app.swipeUp() }
        app.buttons["Начать новый чат"].tap()

        let key = app.secureTextFields["key"]
        XCTAssertTrue(key.waitForExistence(timeout: 20))
        app.buttons["Gemini"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Ключ хранится в Keychain этого iPhone и отправляется только в Google."].waitForExistence(timeout: 10))
        shot("29-key-gemini")
        app.buttons["Claude"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Ключ хранится в Keychain этого iPhone и отправляется только в Anthropic."].waitForExistence(timeout: 10))
        shot("30-key")
        key.tap()
        key.typeText("sk-ant-test")
        app.buttons["Сохранить ключ"].tap()

        XCTAssertTrue(message.waitForExistence(timeout: 10))
        sleep(1)
        shot("31-empty")
        message.tap()
        message.typeText("Make it warmer and add a title")
        app.buttons["Отправить"].tap()
        eventually("ответ", seconds: 40) { app.descendants(matching: .any).matching(identifier: "answer").count == 1 }
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "action").count, 2)
        sleep(3)
        shot("32-chat")

        app.buttons["Настройки чата"].tap()
        XCTAssertTrue(app.buttons["Gemini Helium"].waitForExistence(timeout: 10))
        shot("33-settings")
        let delete = app.buttons["delete-key"]
        if !delete.exists { app.swipeUp() }
        XCTAssertTrue(delete.waitForExistence(timeout: 10))
        delete.tap()
        XCTAssertTrue(key.waitForExistence(timeout: 10), "без ключа снова форма")
    }

    /// Без ключа: запрос уходит в буфер, а ответ приходит из него системной кнопкой вставки.
    private func throughClaudeApp(_ app: XCUIApplication, _ message: XCUIElement) {
        XCTAssertTrue(message.waitForExistence(timeout: 20), "ключ не нужен")
        sleep(1)
        shot("28a-app-empty")
        message.tap()
        message.typeText("Add a title")
        app.buttons["Скопировать запрос и открыть Claude"].tap()
        let actions = app.descendants(matching: .any).matching(identifier: "action")
        eventually("запрос скопирован") { actions.count == 1 }

        UIPasteboard.general.string = """
        Добавил надпись вверху. Проверьте, не мешает ли она лицу.

        ```json
        {"commands": [{"name": "add_text", "input": {"text": "Лето", "start": 0, "duration": 2, "y": 0.3}}]}
        ```
        """
        let paste = app.buttons["Paste"].firstMatch
        if !paste.waitForExistence(timeout: 10) { print(app.debugDescription) }
        retry("ответ вставлен", { paste.tap() }) {
            app.descendants(matching: .any).matching(identifier: "answer").count == 1
        }
        XCTAssertEqual(actions.count, 2)
        sleep(2)
        shot("28c-app-answer")

        // Ответ вставили не кнопкой, а в поле для просьбы: правки применяются, Claude заново не открывается.
        UIPasteboard.general.string = "Ещё одна надпись.\n```json\n{\"commands\": [{\"name\": \"add_text\", \"input\": {\"text\": \"Жара\", \"start\": 1, \"duration\": 1}}]}\n```"
        let menu = app.menuItems["Paste"].firstMatch
        retry("меню вставки в поле", { message.tap(); message.press(forDuration: 1.2) }) { menu.waitForExistence(timeout: 4) }
        menu.tap()
        eventually("ответ из поля применён") { app.descendants(matching: .any).matching(identifier: "answer").count == 2 }
        XCTAssertEqual(actions.count, 3, "запрос заново не копируется")
        XCTAssertEqual(app.state, .runningForeground)
        shot("28c-field-answer")

        // Автомонтаж: сначала разбор видео, потом запрос ждёт нажатия.
        app.buttons["Автомонтаж"].firstMatch.tap()
        let deliver = app.buttons["deliver"]
        XCTAssertTrue(deliver.waitForExistence(timeout: 240), "разбор закончился")
        shot("28d-montage-ready")
        deliver.tap()
        eventually("итог разбора и скопированный запрос") { actions.count == 5 }
        shot("28e-montage-sent")
    }
}
