import XCTest
@testable import VaultGuard

final class VaultProgressWindowControllerTests: XCTestCase {
    private let controller = VaultProgressWindowController(title: "Locking…")

    override func tearDown() { controller.dismiss() }

    /// Work queued on main before this returns has run.
    private func flushMain() {
        let flushed = expectation(description: "main queue")
        DispatchQueue.main.async { flushed.fulfill() }
        wait(for: [flushed], timeout: 2)
    }

    func testUpdatesFromAnyThreadShowTheLatestProgressWithoutOpeningThePanel() {
        XCTAssertTrue(controller.progressBar.isIndeterminate)
        DispatchQueue.global().sync {
            controller.update(fraction: 0.3, status: "Step 1")
            controller.update(fraction: 0.7, status: "Step 2")
        }
        flushMain()
        XCTAssertFalse(controller.progressBar.isIndeterminate)
        XCTAssertEqual(controller.progressBar.doubleValue, 0.7, accuracy: 0.001)
        XCTAssertEqual(controller.statusLabel.stringValue, "Step 2")
        XCTAssertFalse(controller.isVisible)
    }

    func testDismissClosesThePanelFromMainAndFromABackgroundThread() {
        controller.show()
        XCTAssertTrue(controller.isVisible)
        controller.dismiss()
        XCTAssertFalse(controller.isVisible, "at once on main")

        controller.show()
        DispatchQueue.global().sync { controller.dismiss() }
        flushMain()
        XCTAssertFalse(controller.isVisible)
    }
}
