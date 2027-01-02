import LoopKit
@testable import MedtrumKit
import XCTest

final class MedtrumAlertTests: XCTestCase {
    func testRemindersDoNotBreakThroughFocus() {
        XCTAssertEqual(MedtrumAlert.patchExpiredNotification(after: .hours(72)).alert.interruptionLevel, .active)
        XCTAssertEqual(MedtrumAlert.lowReservoir(level: 20).alert.interruptionLevel, .active)
        XCTAssertEqual(MedtrumAlert.reservoirEmptyNotification.alert.interruptionLevel, .timeSensitive)
        XCTAssertEqual(MedtrumAlert.occlusionNotification.alert.interruptionLevel, .timeSensitive)
    }
}
