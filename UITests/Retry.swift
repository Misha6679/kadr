import XCTest

/// Машины GitHub бывают в разы медленнее телефона: жест теряется, экран обновляется с опозданием.
@MainActor
extension XCTestCase {
    /// Самый свежий проект в списке.
    func openProject(_ app: XCUIApplication) {
        let card = app.buttons["project"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "список проектов")
        card.tap()
        XCTAssertTrue(app.buttons["pages"].waitForExistence(timeout: 20), "проект открылся")
    }

    /// Страница через сворачиваемое меню: cut, edit, color или chat.
    func openPage(_ name: String, _ app: XCUIApplication) {
        app.buttons["pages"].tap()
        let item = app.buttons["page-\(name)"]
        XCTAssertTrue(item.waitForExistence(timeout: 10))
        item.tap()
        eventually("меню свернулось") { !item.exists }
    }

    /// Ждёт, пока условие выполнится.
    func eventually(_ message: String, seconds: Double = 15, _ done: () -> Bool) {
        let limit = Date().addingTimeInterval(seconds)
        repeat {
            if done() { return }
            usleep(300_000)
        } while Date() < limit
        XCTFail(message)
    }

    /// Повторяет жест, пока не появится его результат.
    func retry(_ message: String, _ gesture: () -> Void, until done: () -> Bool) {
        for attempt in 1...4 {
            gesture()
            let limit = Date().addingTimeInterval(6)
            repeat {
                if done() { return }
                usleep(300_000)
            } while Date() < limit
            print("Повтор \(attempt): \(message)")
        }
        XCTFail(message)
    }
}
