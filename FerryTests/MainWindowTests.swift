import XCTest
import SwiftUI
@testable import Ferry

/// Główne okno: pierwsze otwarcie ma mieć zawartość (wcześniej było szare do ponownego otwarcia).
final class MainWindowTests: XCTestCase {
    @MainActor
    func testFirstOpenHasContentAndReopenToo() throws {
        let model = FerryModel()
        MainWindow.show(model: model)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Ferry" })
        XCTAssertNotNil(window.contentViewController, "Zawartość SwiftUI wstawiona przy pierwszym otwarciu")
        XCTAssertFalse(window.contentView?.subviews.isEmpty ?? true)
        XCTAssertGreaterThanOrEqual(window.frame.size.width, 860, "Rozmiar okna nie skacze do rozmiaru zawartości")
        window.close()
        XCTAssertNil(window.contentViewController, "Zamknięte okno nic nie liczy w tle")
        MainWindow.show(model: model)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertNotNil(window.contentViewController)
        window.close()
    }
}
