import SwiftUI
import AuthenticationServices

/// 첫 실행 셋업: Apple 로그인 → 페어링 코드 → `npx charge-connect <코드>` 한 줄.
struct OnboardingView: View {
    /// UI 테스트·화면 확인 전용(`-charge-pairing-preview`): 로그인·네트워크 없이 페어링 단계를 그린다
    private static let preview = CommandLine.arguments.contains("-charge-pairing-preview")
    /// 서버의 코드 수명은 10분, 그 전에 새 코드로 갈아끼운다
    private static let codeLifetime: TimeInterval = 9 * 60

    @State private var signedIn = ChargeAuth.session != nil || OnboardingView.preview
    @State private var pairingCode: String? = OnboardingView.preview ? "DEMO2345" : nil
    /// 화면의 코드를 발급받은 시각. 앱을 띄워둔 채 자리를 떴다 돌아오면 화면에는 만료된 코드가
    /// 그대로 남는다, 그걸 컴퓨터에 치면 실패하고 사용자는 이유를 알 수 없다.
    @State private var codeIssuedAt: Date?
    @State private var reminderDate = SetupReminder.scheduledDate
    @State private var reminderDenied = false
    @State private var issuingCode = false
    @State private var codeError: String?
    @State private var testing = false
    @State private var connectionCheckInFlight = false
    @State private var lastCheckFailed = false
    @State private var message: String?
    /// 가이드를 연 시점의 디바이스 목록 — "새" 기기가 추가돼야만 연결 성공으로 판정한다
    /// (이미 데이터가 있는 계정이 두 번째 컴퓨터를 페어링할 때 기존 데이터로 즉시 닫히는 것 방지)
    @State private var baselineDeviceIDs: Set<String>?
    /// 가이드를 연 시점에 last_seen이 살아 있던(업로드 이력이 있는) 기기들.
    /// 이미 연결된 기기를 다시 페어링하면 서버는 새 기기를 만들지 않고 기존 레코드의
    /// last_seen을 null로 리셋한다 — 이게 재페어링의 유일한 지문이다(정상 업로드는 절대 null로
    /// 되돌리지 않는다). 그래서 "새 기기 등장"에 더해 "기존 활성 기기의 last_seen이 null로
    /// 리셋됨"도 연결로 인정해, 같은 컴퓨터를 다시 연동해도 화면이 자동으로 닫히게 한다.
    @State private var baselineActiveIDs: Set<String>?
    /// 설정의 "다른 컴퓨터 페어링"은 true(새 기기 필수), 첫 실행 온보딩은 false —
    /// 재로그인한 기존 계정은 이미 연결된 기기만으로 바로 통과해야 한다
    var requiresNewDevice = true
    var onConnected: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if signedIn {
                        pairingView
                    } else {
                        welcome
                    }
                }
                .padding()
            }
            .refreshable {
                guard signedIn else { return }
                _ = await checkAccountData(showProgress: false, showFailure: true)
            }
            .background(ChargeTheme.background.ignoresSafeArea())
            .navigationTitle("Setup")
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
        .tint(ChargeTheme.accent)
        .task(id: signedIn) {
            guard signedIn, !Self.preview else { return }
            // 기존 기기만으로 통과하는 모드에선 baseline이 쓰이지 않는다 — 조회 한 번을 아낀다
            if requiresNewDevice { await captureBaseline() }
            // 성공 폴링은 3초, 실패(네트워크·인증)가 이어지면 30초까지 백오프 —
            // 죽은 세션으로 3초마다 refresh를 시도하면 Auth rate limit에 걸린다
            var delaySeconds: Double = 3
            while !Task.isCancelled {
                if ChargeAuth.session == nil {
                    // 세션이 폐기됨(refresh 영구 실패) — 로그인 화면으로 복귀
                    signedIn = false
                    pairingCode = nil
                    return
                }
                if await checkAccountData(showProgress: false, showFailure: false) {
                    return
                }
                // 백그라운드에 있던 동안 이 루프도 멈춘다, 돌아오면 첫 바퀴에서 만료 코드를 갈아끼운다
                if let issued = codeIssuedAt, Date().timeIntervalSince(issued) > Self.codeLifetime {
                    await issueCode()
                }
                delaySeconds = lastCheckFailed ? min(delaySeconds * 2, 30) : 3
                do {
                    try await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                } catch {
                    return
                }
            }
        }
    }

    // MARK: 로그인

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("⚡ Welcome to Charge")
                .font(.title2.bold())
            Text("See your AI coding usage on your iPhone. Sign in, run one command on your computer, done.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            SignInWithAppleButton(.signIn) { req in
                req.requestedScopes = [.email]
            } onCompletion: { result in
                handleAppleResult(result)
            }
            .signInWithAppleButtonStyle(.white)
            .frame(height: 48)
            Button {
                // setDemoMode가 캐시 정리·위젯 리로드까지 함께 처리한다
                ChargeConfig.setDemoMode(true)
                onConnected()
            } label: {
                Text("Browse the demo")
                    .font(.subheadline.bold())
                    .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.bordered)
            Text("Sample data only — sign in anytime to see your real usage.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func handleAppleResult(_ result: Result<ASAuthorization, Error>) {
        guard case .success(let auth) = result,
              let cred = auth.credential as? ASAuthorizationAppleIDCredential,
              let tokenData = cred.identityToken,
              let idToken = String(data: tokenData, encoding: .utf8) else {
            message = String(localized: "Sign in failed. Please try again.")
            return
        }
        Task {
            do {
                try await ChargeAuth.signIn(appleIDToken: idToken)
                message = nil
                codeError = nil
                signedIn = true
            } catch {
                message = String(localized: "Sign in failed. Please try again.")
            }
        }
    }

    // MARK: 페어링

    private var pairingView: some View {
        Group {
            StepCard(number: 1, title: "Install Node.js") {
                Text("If you don’t have Node.js yet, install the LTS from nodejs.org.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Link(destination: URL(string: "https://nodejs.org")!) {
                    Label("nodejs.org", systemImage: "arrow.up.right.square")
                        .font(.footnote.bold())
                }
            }
            StepCard(number: 2, title: "Run the pairing command") {
                Text("Paste this into Terminal (Mac: ⌘ + Space → “Terminal”, Windows: Win + X → “Terminal”).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let pairingCode {
                    TerminalBlock(prompt: "$", lines: ["npx charge-connect \(pairingCode)"])
                    HStack {
                        Text("The code expires in 10 minutes.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("New code") { Task { await issueCode() } }
                            .font(.caption.bold())
                    }
                } else if let codeError {
                    // 발급 실패 — 스피너를 계속 돌리지 않고 원인 + 재시도 버튼을 보여준다
                    Text(codeError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("Retry") { Task { await issueCode() } }
                        .font(.caption.bold())
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .task { await issueCode() }
                }
            }
            StepCard(number: 3, title: "Connect this app") {
                // 백그라운드 폴링이 조용히 돌고 있다는 것을 계속 보여준다 —
                // 인디케이터가 없으면 연결될 때까지 멈춘 화면처럼 보인다
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(connectionCheckInFlight ? "Checking now…" : "Waiting for your computer to connect…")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                }
                .animation(.default, value: connectionCheckInFlight)
                Text("It checks every few seconds and opens Charge as soon as your PC connects. Pull down to check now.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Button {
                    Task {
                        _ = await checkAccountData(showProgress: true, showFailure: true)
                    }
                } label: {
                    if testing {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        Text("Test connection")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(testing)
                if let message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            laterCard
            Button("Sign out") {
                ChargeAuth.signOut()
                signedIn = false
                pairingCode = nil
                // 이전 시도의 에러가 남으면 재로그인 후 자동 코드 발급이 막힌다
                codeError = nil
                message = nil
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: 나중에 끝내기

    /// 컴퓨터 앞이 아닌 사용자를 위한 출구. 이 카드가 없으면 로그인한 사용자는 끝없이 도는
    /// "연결 대기" 화면에 갇히고, 앱을 닫은 뒤 돌아올 계기가 없다.
    private var laterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Not at your computer?")
                .font(.headline)
            Text("Pairing takes about a minute once you're back at your desk. We can nudge you then.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let reminderDate {
                HStack {
                    Label {
                        Text("Reminder set for \(reminderDate.formatted(.dateTime.weekday(.abbreviated).hour().minute()))")
                    } icon: {
                        Image(systemName: "bell.badge.fill")
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChargeTheme.accent)
                    .accessibilityIdentifier("reminderSet")
                    Spacer()
                    Button("Cancel reminder") {
                        SetupReminder.cancel()
                        self.reminderDate = nil
                    }
                    .font(.caption.bold())
                }
            } else {
                Menu {
                    ForEach(SetupReminder.availableOptions(now: Date())) { option in
                        Button(Self.label(for: option)) {
                            Task {
                                let date = await SetupReminder.schedule(option)
                                reminderDate = date
                                reminderDenied = date == nil
                            }
                        }
                    }
                } label: {
                    Label("Remind me later", systemImage: "bell")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("remindMeLater")
                if reminderDenied {
                    Text("Turn on notifications for Charge in Settings to get a reminder.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            // 첫 실행 온보딩에서만: 기다리는 동안 앱이 어떤 모습인지 둘러본다.
            // (설정의 "다른 컴퓨터 페어링"은 이미 실제 데이터가 있는 계정이다)
            if !requiresNewDevice {
                Button {
                    ChargeConfig.setDemoMode(true)
                    onConnected()
                } label: {
                    Text("Preview with sample data")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("previewSampleData")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(ChargeTheme.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private static func label(for option: SetupReminder.Option) -> String {
        switch option {
        case .inAnHour: return String(localized: "In 1 hour")
        case .thisEvening: return String(localized: "This evening")
        case .tomorrowMorning: return String(localized: "Tomorrow morning")
        }
    }

    private func issueCode() async {
        guard !issuingCode, !Self.preview else { return }
        issuingCode = true
        codeError = nil
        defer { issuingCode = false }
        pairingCode = try? await ChargeAuth.createPairingCode()
        codeIssuedAt = pairingCode == nil ? nil : Date()
        if pairingCode == nil {
            if ChargeAuth.session == nil {
                // refresh 영구 실패로 세션이 지워짐 — 로그인 화면으로 복귀
                signedIn = false
            } else {
                codeError = String(localized: "Couldn't get a code. Check your connection and retry.")
            }
        }
    }

    /// 기준선: 가이드를 연 시점에 이미 존재하던 디바이스들.
    /// 조회 실패 시 기준선을 비워두지 않고 nil로 남겨 다음 폴링에서 재시도한다
    /// (빈 기준선으로 오인하면 기존 디바이스가 전부 "새 기기"로 보여 가이드가 잘못 닫힌다)
    private func captureBaseline() async {
        guard baselineDeviceIDs == nil else { return }
        if let payload = try? await ChargeAPI.fetchAll() {
            let devices = payload.devices ?? []
            baselineDeviceIDs = Set(devices.map(\.id))
            baselineActiveIDs = Set(devices.filter { $0.lastSeenDate != nil }.map(\.id))
        }
    }

    @discardableResult
    private func checkAccountData(showProgress: Bool, showFailure: Bool) async -> Bool {
        guard !connectionCheckInFlight else { return false }
        connectionCheckInFlight = true
        if showProgress { testing = true }
        defer {
            connectionCheckInFlight = false
            if showProgress { testing = false }
        }

        if requiresNewDevice, baselineDeviceIDs == nil { await captureBaseline() }
        if requiresNewDevice, baselineDeviceIDs == nil {
            lastCheckFailed = true
            if showFailure {
                message = String(localized: "No data yet — run the command above, wait a moment, and try again.")
            }
            return false
        }
        do {
            let devices = try await ChargeAPI.fetchAll().devices ?? []
            lastCheckFailed = false
            let baseline = baselineDeviceIDs ?? []
            let activeBaseline = baselineActiveIDs ?? []
            // 새 기기가 붙었거나(다른 컴퓨터 추가), 기존 활성 기기의 last_seen이 null로
            // 리셋됐으면(같은 컴퓨터 재페어링) 연결로 본다. 후자는 서버가 재페어링 때만
            // 만드는 상태라 정상 업로드로는 오탐하지 않는다.
            let connected = requiresNewDevice
                ? devices.contains { !baseline.contains($0.id) }
                    || devices.contains { activeBaseline.contains($0.id) && $0.lastSeenDate == nil }
                : !devices.isEmpty
            if connected {
                message = nil
                // 연결됐으니 "설정을 마무리하세요" 알림은 더 필요 없다
                SetupReminder.cancel()
                reminderDate = nil
                onConnected()
                return true
            }
            if showFailure {
                message = String(localized: "No data yet — run the command above, wait a moment, and try again.")
            }
        } catch {
            lastCheckFailed = true
            if showFailure {
                message = String(localized: "Couldn't reach the server. Check your connection and try again.")
            }
        }
        return false
    }
}

// MARK: - 구성 요소

/// 번호 배지 + 제목 + 내용 카드
private struct StepCard<Content: View>: View {
    let number: Int
    let title: LocalizedStringKey
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("\(number)")
                    .font(.caption.bold().monospacedDigit())
                    .frame(width: 24, height: 24)
                    .background(ChargeTheme.accent.opacity(0.2), in: Circle())
                    .foregroundStyle(ChargeTheme.accent)
                Text(title)
                    .font(.headline)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(ChargeTheme.card, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// 터미널풍 명령어 블록 — 복사 버튼 포함
private struct TerminalBlock: View {
    let prompt: String
    let lines: [String]
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                ForEach([Color.red, .yellow, .green], id: \.self) {
                    Circle().fill($0.opacity(0.8)).frame(width: 8, height: 8)
                }
                Spacer()
                Button {
                    UIPasteboard.general.string = lines.joined(separator: "\n")
                    copied = true
                } label: {
                    Label(copied ? "Copied ✓" : "Copy", systemImage: "doc.on.doc")
                        .font(.caption2)
                }
            }
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .top, spacing: 6) {
                    Text(prompt)
                        .foregroundStyle(ChargeTheme.accent)
                    Text(line)
                        .textSelection(.enabled)
                }
                .font(.caption.monospaced())
            }
        }
        .padding(12)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
    }
}
