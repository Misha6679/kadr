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

        let message = app.descendants(matching: .any).matching(identifier: "message").firstMatch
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
}
