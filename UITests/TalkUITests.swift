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
        eventually("ответ Claude", seconds: 40) { app.descendants(matching: .any).matching(identifier: "answer").count == 1 }
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "action").count, 2)
        sleep(3)
        shot("32-chat")

        app.buttons["Настройки чата"].tap()
        XCTAssertTrue(app.buttons["Удалить ключ"].waitForExistence(timeout: 10))
        shot("33-settings")
        app.buttons["Удалить ключ"].tap()
        XCTAssertTrue(key.waitForExistence(timeout: 10), "без ключа снова форма")
    }
}
