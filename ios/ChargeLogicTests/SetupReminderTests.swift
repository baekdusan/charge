import XCTest
@testable import Charge

/// 설정 리마인더의 시각 계산. 알림 예약 자체(UNUserNotificationCenter)는 UI 테스트가 확인한다.
final class SetupReminderTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return c
    }()

    private func date(_ hour: Int, _ minute: Int = 0, day: Int = 8) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    func testInAnHourIsExactlyOneHourLater() {
        let now = date(14, 30)
        XCTAssertEqual(SetupReminder.fireDate(for: .inAnHour, now: now, calendar: calendar), date(15, 30))
    }

    func testThisEveningIsEightPMToday() {
        XCTAssertEqual(SetupReminder.fireDate(for: .thisEvening, now: date(9), calendar: calendar), date(20))
    }

    func testTomorrowMorningIsNineAMNextDay() {
        XCTAssertEqual(SetupReminder.fireDate(for: .tomorrowMorning, now: date(14), calendar: calendar), date(9, day: 9))
        XCTAssertEqual(SetupReminder.fireDate(for: .tomorrowMorning, now: date(23, 50), calendar: calendar), date(9, day: 9))
    }

    func testTomorrowMorningAfterMidnightMeansTheComingMorning() {
        // 새벽 1시의 "내일 아침"은 32시간 뒤가 아니라 8시간 뒤다
        XCTAssertEqual(SetupReminder.fireDate(for: .tomorrowMorning, now: date(1), calendar: calendar), date(9))
        XCTAssertEqual(SetupReminder.fireDate(for: .tomorrowMorning, now: date(4), calendar: calendar), date(9, day: 9))
    }

    func testThisEveningIsOfferedOnlyWhenMoreThanAnHourAway() {
        XCTAssertEqual(SetupReminder.availableOptions(now: date(12), calendar: calendar),
                       [.inAnHour, .thisEvening, .tomorrowMorning])
        XCTAssertEqual(SetupReminder.availableOptions(now: date(18, 59), calendar: calendar),
                       [.inAnHour, .thisEvening, .tomorrowMorning])
        // 저녁 7시부터는 "1시간 뒤"와 겹치거나 이미 지난 시각이다
        XCTAssertEqual(SetupReminder.availableOptions(now: date(19), calendar: calendar),
                       [.inAnHour, .tomorrowMorning])
        XCTAssertEqual(SetupReminder.availableOptions(now: date(22), calendar: calendar),
                       [.inAnHour, .tomorrowMorning])
    }

    func testEveryOfferedOptionFiresInTheFuture() {
        for hour in 0..<24 {
            let now = date(hour, 17)
            for option in SetupReminder.availableOptions(now: now, calendar: calendar) {
                XCTAssertGreaterThan(SetupReminder.fireDate(for: option, now: now, calendar: calendar), now,
                                     "\(option) at \(hour):17")
            }
        }
    }

    func testUnpairedDemoFixtureHasNoDevicesOrData() {
        let payload = DemoData.make(now: Date(), arguments: ["-charge-demo-unpaired"])
        XCTAssertEqual(payload.devices?.count, 0)
        XCTAssertEqual(payload.providers?.count, 0)
        XCTAssertTrue(payload.daily.isEmpty)
        XCTAssertNil(payload.live)
    }
}
