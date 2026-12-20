import SwiftUI
import XCTest
@testable import WhaleDock

final class PanelTests: XCTestCase {
    @MainActor func testPopoverMatchesContentBeforeOpeningAndAfterScreenChange() throws {
        _ = NSApplication.shared
        let popover = NSPopover()
        let model = Monitor(defaults: isolatedDefaults())
        model.demo()
        for (visibleHeight, expectedHeight) in [(1000.0, 550.0), (500.0, 468.0), (1000.0, 550.0)] {
            Panel.prepare(popover, model: model, visibleHeight: visibleHeight)
            XCTAssertEqual(popover.contentSize, NSSize(width: 398, height: expectedHeight))
            let view = try XCTUnwrap(popover.contentViewController?.view)
            XCTAssertEqual(view.fittingSize, popover.contentSize)
        }
    }
}
