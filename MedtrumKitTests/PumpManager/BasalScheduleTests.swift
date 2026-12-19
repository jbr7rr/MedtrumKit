import LoopKit
@testable import MedtrumKit
import XCTest

final class BasalScheduleTests: XCTestCase {
    func testScheduleToData() throws {
        let input: [LoopKit.RepeatingScheduleValue<Double>] = [
            LoopKit.RepeatingScheduleValue(startTime: .hours(0), value: 2.1),
            LoopKit.RepeatingScheduleValue(startTime: .hours(4), value: 1.9),
            LoopKit.RepeatingScheduleValue(startTime: .hours(6), value: 1.7),
            LoopKit.RepeatingScheduleValue(startTime: .hours(8), value: 1.5),
            LoopKit.RepeatingScheduleValue(startTime: .hours(16), value: 1.6),
            LoopKit.RepeatingScheduleValue(startTime: .hours(21), value: 1.7),
            LoopKit.RepeatingScheduleValue(startTime: .hours(23), value: 2)
        ]

        let schedule = BasalSchedule(entries: input)
        let actual = schedule.toData()

        let expected = Data([7, 0, 160, 2, 240, 96, 2, 104, 33, 2, 224, 225, 1, 192, 3, 2, 236, 36, 2, 100, 133, 2])
        print(expected.hexEncodedString())
        print(actual.hexEncodedString())
        XCTAssert(actual.elementsEqual(expected))
    }
}
