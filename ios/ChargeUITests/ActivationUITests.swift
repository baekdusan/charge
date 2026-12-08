import XCTest

/// 로그인만 하고 컴퓨터를 연결하지 못한 사용자의 경로: 빈 대시보드 대신 설정 안내,
/// 페어링 화면의 "나중에 알림", 샘플 데이터 화면의 "설정 마무리" 배너.
final class ActivationUITests: XCTestCase {
    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-charge-demo"] + extra + ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        return app
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testUnpairedAccountSeesSetupCardInsteadOfEmptyDashboard() {
        let app = launch(["-charge-demo-unpaired", "-charge-pairing-preview"])
        XCTAssertTrue(app.staticTexts["Connect your computer"].waitForExistence(timeout: 10))
        // 0달러 카드와 "No PC paired" 한 줄만 있는 빈 대시보드는 그리지 않는다
        XCTAssertFalse(app.staticTexts["Today"].exists)
        XCTAssertFalse(app.staticTexts["No PC paired"].exists)
        attach(app, "Unpaired account: setup card")

        app.buttons["setupNow"].tap()
        XCTAssertTrue(app.staticTexts["Run the pairing command"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["npx charge-connect DEMO2345"].exists)
    }

    func testReminderCanBeScheduledAndCancelledFromPairingScreen() {
        let app = launch(["-charge-demo-unpaired", "-charge-pairing-preview"])
        XCTAssertTrue(app.buttons["setupNow"].waitForExistence(timeout: 10))
        app.buttons["setupNow"].tap()

        let remind = app.buttons["remindMeLater"]
        XCTAssertTrue(remind.waitForExistence(timeout: 5))
        app.swipeUp()
        // 이전 실행이 남긴 예약이 있으면 지우고 시작한다
        if app.buttons["Cancel reminder"].exists { app.buttons["Cancel reminder"].tap() }
        attach(app, "Pairing screen: not at your computer")
        remind.tap()
        app.buttons["In 1 hour"].tap()

        // 첫 실행이면 시스템 알림 권한 창이 뜬다
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // 버튼 문구는 시뮬레이터의 시스템 언어를 따른다("Allow", "허용"), 위치로 고른다(둘째가 허용)
        let alert = springboard.alerts.firstMatch
        if alert.waitForExistence(timeout: 3) { alert.buttons.element(boundBy: 1).tap() }

        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Reminder set for'"))
            .firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(remind.exists)
        attach(app, "Pairing screen: reminder set")

        app.buttons["Cancel reminder"].tap()
        XCTAssertTrue(remind.waitForExistence(timeout: 5))
    }

    func testSampleDataBannerLeadsBackToSetup() {
        let app = launch(["-charge-demo-banner"])
        XCTAssertTrue(app.staticTexts["You're viewing sample data"].waitForExistence(timeout: 10))
        attach(app, "Sample data banner")
        app.buttons["finishSetup"].tap()
        XCTAssertTrue(app.navigationBars["Setup"].waitForExistence(timeout: 5))
    }

    func testScreenshotDemoHasNoBanner() {
        // App Store 스크린샷은 -charge-demo만으로 찍는다, 배너가 섞이면 안 된다
        let app = launch([])
        XCTAssertTrue(app.staticTexts["Today"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["You're viewing sample data"].exists)
    }
}
