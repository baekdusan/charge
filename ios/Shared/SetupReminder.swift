import Foundation
import UserNotifications

/// 로그인은 했지만 컴퓨터 앞이 아니라 페어링을 못 끝낸 사용자를 다시 데려오는 로컬 알림.
/// 페어링은 컴퓨터에서 명령어를 쳐야 끝나는데, 앱은 이동 중에 설치하는 경우가 많다 —
/// 그 자리에서 못 끝낸 사람은 대부분 돌아오지 않았다(가입 87명 중 65명 미연동, 재방문 5명).
enum SetupReminder {
    static let identifier = "charge.setup-reminder"
    /// 알림을 눌러 들어온 경우 설정 화면을 열라는 신호
    static let openSetup = Notification.Name("charge.open-setup")
    /// 콜드 스타트에서는 ContentView가 구독하기 전에 알림 응답이 먼저 올 수 있다 —
    /// 플래그로 남겨두고 뷰가 뜬 뒤 확인한다
    @MainActor static var pendingOpen = false

    enum Option: String, CaseIterable, Identifiable {
        case inAnHour, thisEvening, tomorrowMorning
        var id: String { rawValue }
    }

    /// 지금 고를 수 있는 선택지. "오늘 저녁"은 저녁 8시까지 1시간 넘게 남았을 때만 —
    /// 그보다 가까우면 "1시간 뒤"와 사실상 같거나 이미 지난 시각이다.
    static func availableOptions(now: Date, calendar: Calendar = .current) -> [Option] {
        Option.allCases.filter { option in
            option != .thisEvening || fireDate(for: .thisEvening, now: now, calendar: calendar)
                .timeIntervalSince(now) > 3600
        }
    }

    static func fireDate(for option: Option, now: Date, calendar: Calendar = .current) -> Date {
        func today(at hour: Int) -> Date {
            calendar.date(bySettingHour: hour, minute: 0, second: 0, of: now) ?? now
        }
        switch option {
        case .inAnHour:
            return now.addingTimeInterval(3600)
        case .thisEvening:
            return today(at: 20)
        case .tomorrowMorning:
            // 자정을 넘긴 새벽(4시 전)의 "내일 아침"은 자고 일어난 오늘 아침이다
            let morning = today(at: 9)
            if calendar.component(.hour, from: now) < 4 { return morning }
            return calendar.date(byAdding: .day, value: 1, to: morning) ?? morning.addingTimeInterval(86_400)
        }
    }

    /// 예약해둔 알림 시각 (지났으면 nil)
    static var scheduledDate: Date? {
        let t = ChargeConfig.defaults.double(forKey: "setupReminderAt")
        guard t > 0 else { return nil }
        let date = Date(timeIntervalSince1970: t)
        return date > Date() ? date : nil
    }

    /// 알림을 예약한다. 알림 권한이 거부돼 있으면 nil.
    static func schedule(_ option: Option, now: Date = Date()) async -> Date? {
        guard await ResetNotifications.requestPermission() else { return nil }
        let date = fireDate(for: option, now: now)
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Finish setting up Charge")
        content.body = String(localized: "Back at your computer? Run one command and your AI usage shows up on your iPhone.")
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: max(date.timeIntervalSince(Date()), 1), repeats: false)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
        } catch {
            return nil
        }
        ChargeConfig.defaults.set(date.timeIntervalSince1970, forKey: "setupReminderAt")
        return date
    }

    /// 페어링이 끝났거나 사용자가 취소했을 때
    static func cancel() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
        ChargeConfig.defaults.removeObject(forKey: "setupReminderAt")
    }
}
