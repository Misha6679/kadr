import XCTest

/// Машины GitHub бывают в разы медленнее телефона: жест теряется, экран обновляется с опозданием.
@MainActor
extension XCTestCase {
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
