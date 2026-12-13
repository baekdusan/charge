import SwiftUI
import Charts
import WidgetKit

struct ContentView: View {
    @State private var daily: [DailyUsage] = []
    @State private var live: ActiveBlock?
    @State private var liveBlocks: [DeviceActiveBlock] = []
    @State private var providers: [Provider] = []
    @State private var devices: [CollectorDevice] = []
    @State private var quotaBlocks: [QuotaBlock] = []
    @State private var generatedAt: Date?
    @State private var error: String?
    @State private var loading = false
    @State private var segment = "all"
    @State private var showSettings = false
    @State private var showOnboarding = false
    /// 첫 조회가 성공했는지 — 그 전에는 "연결된 컴퓨터 없음"을 단정하지 않는다
    @State private var hasLoaded = false
    @State private var hidden: Set<String> = []
    /// 현재 providers/devices 페이로드를 조회하기 시작한 시점의 세션 세대
    @State private var payloadEpoch = ChargeAuth.sessionEpoch
    /// 위젯에 마지막으로 반영한 "표시 콘텐츠" 지문 — 실제 값이 바뀔 때만 위젯을 리로드한다
    @State private var lastWidgetSync: String?
    /// 백그라운드를 거쳐 돌아왔는지 — 최초 실행 시의 불필요한 재로드를 막는다
    @State private var wasBackgrounded = false
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("warnThreshold") private var warnThreshold = 70.0
    @AppStorage("critThreshold") private var critThreshold = 90.0
    @AppStorage("chartDays") private var chartDays = 14

    /// 세그먼트 선택에 따른 프로바이더 필터 (nil = 전체)
    private var pid: String? { segment == "all" ? nil : segment }

    private var today: DailyUsage? {
        daily.first { $0.period == ChargeDate.todayString() }
    }

    private var weekCost: Double {
        daily.suffix(7).reduce(0) { $0 + $1.cost(for: pid) }
    }

    private var hasUsageHistory: Bool {
        guard let pid else { return !daily.isEmpty }
        return daily.contains { day in
            day.models.contains { providerId(forModel: $0.modelName) == pid }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                content
                    // SwiftUI의 .refreshable은 손을 떼는 순간 태스크를 취소하고 인디케이터를
                    // 접는다(iOS 17~26 재현) — UIKit UIRefreshControl을 직접 달아
                    // 로드가 끝나 렌더된 뒤에만 인디케이터가 풀리게 한다
                    .background(RefreshControlAttacher {
                        await load(reloadWidgets: true)
                    })
            }
            .background(ChargeTheme.background.ignoresSafeArea())
            .navigationTitle("Charge")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityIdentifier("settingsButton")
                }
            }
            .sheet(isPresented: $showSettings, onDismiss: {
                syncProviderVisibility()
                Task { await load(reloadWidgets: true) }
            }) {
                SettingsView(generatedAt: generatedAt, providers: providers, devices: devices,
                             snapshotEpoch: payloadEpoch,
                             onProviderVisibilityChanged: syncProviderVisibility)
            }
            .task {
                syncProviderVisibility()
                if !ChargeAuth.hasUsableData {
                    showOnboarding = true
                }
                await load(reloadWidgets: true)
                await openSetupFromReminderIfNeeded()
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(nanoseconds: 60_000_000_000)
                    } catch {
                        break
                    }
                    if ChargeAuth.hasUsableData {
                        await load()
                    } else if !showOnboarding {
                        // 위젯 프로세스가 무효 세션을 감지해 로그아웃했을 수 있다 —
                        // 앱도 이전 계정 데이터를 지우고 로그인 화면으로 유도한다
                        clearPayload()
                        error = String(localized: "Sign in to see your usage.")
                        showOnboarding = true
                    }
                }
            }
            .fullScreenCover(isPresented: $showOnboarding) {
                // 첫 실행/재로그인: 이미 연결된 기기가 있으면 새 페어링 없이 바로 통과
                OnboardingView(requiresNewDevice: false) {
                    showOnboarding = false
                    // 로그아웃이 공유 저장소의 숨김 목록을 비웠으므로 로컬 상태도 다시 읽는다 —
                    // 안 그러면 이전 계정에서 숨긴 id가 새 계정에서도 계속 숨는다
                    syncProviderVisibility()
                    Task { await load(reloadWidgets: true) }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(ChargeTheme.accent)
        .onReceive(NotificationCenter.default.publisher(for: SetupReminder.openSetup)) { _ in
            Task { await openSetupFromReminderIfNeeded() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active where wasBackgrounded:
                // 백그라운드에서 돌아옴 — 최신 데이터로 새로고침하고 위젯도 맞춘다
                wasBackgrounded = false
                syncProviderVisibility()
                Task { await load(reloadWidgets: true) }
            case .background:
                // 앱을 나가기 직전 위젯이 최신 데이터로 타임라인을 다시 만들게 한다
                // (홈·잠금화면 위젯이 곧바로 최신값을 보이도록)
                wasBackgrounded = true
                WidgetCenter.shared.reloadAllTimelines()
            default:
                break
            }
        }
    }

    /// 로그인은 했지만 연결된 컴퓨터도 데이터도 없는 계정. 0달러 카드와 빈 차트를 보여주면
    /// 고장 난 앱처럼 보이고 다음에 할 일도 알 수 없다, 설정 안내 하나만 보여준다.
    private var needsSetup: Bool {
        hasLoaded && devices.isEmpty && providers.isEmpty && daily.isEmpty
    }

    @ViewBuilder private var content: some View {
        if needsSetup {
            VStack(spacing: 16) {
                setupCard
                if let error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .padding()
        } else {
            dashboard
        }
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "desktopcomputer.and.arrow.down")
                .font(.system(size: 34))
                .foregroundStyle(ChargeTheme.accent)
            Text("Connect your computer")
                .font(.title3.bold())
            Text("Charge reads your AI usage from your computer. Run one command there and your limits show up here.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                showOnboarding = true
            } label: {
                Text("Set up now")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("setupNow")
            Button {
                ChargeConfig.setDemoMode(true)
                Task { await load(reloadWidgets: true) }
            } label: {
                Text("Preview with sample data")
                    .font(.subheadline.bold())
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.bordered)
        }
        .cardStyle()
    }

    /// 샘플 데이터를 보는 중임을 알리고 실제 설정으로 돌아가는 길을 항상 열어둔다
    private var demoBanner: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("You're viewing sample data")
                    .font(.caption.weight(.semibold))
                Text("Connect your computer to see your own usage.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Finish setup") { finishSetupFromDemo() }
                .font(.caption.bold())
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityIdentifier("finishSetup")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChargeTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
    }

    private func finishSetupFromDemo() {
        ChargeConfig.setDemoMode(false)
        clearPayload()
        hasLoaded = false
        showOnboarding = true
    }

    /// 설정 리마인더 알림을 눌러 들어온 경우: 샘플 데이터를 보던 중이면 끄고,
    /// 아직 연결된 컴퓨터가 없을 때만 페어링 화면을 연다(이미 연결했다면 대시보드 그대로).
    private func openSetupFromReminderIfNeeded() async {
        guard SetupReminder.pendingOpen else { return }
        SetupReminder.pendingOpen = false
        if ChargeConfig.showsDemoBanner {
            ChargeConfig.setDemoMode(false)
            clearPayload()
            hasLoaded = false
        }
        await load(reloadWidgets: true)
        if devices.isEmpty { showOnboarding = true }
    }

    private var dashboard: some View {
        let duplicates = duplicateProviderIds
        let showsUsageHistory = hasUsageHistory
        return VStack(spacing: 16) {
            if ChargeConfig.showsDemoBanner {
                demoBanner
            }
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(spacing: 12) {
                    connectionStatus(at: context.date)
                    ForEach(recoverySuggestions(at: context.date)) { suggestion in
                        collectionRecoveryCard(suggestion, now: context.date)
                    }
                }
            }
            if segmentProviders.count > 1 {
                Picker("Provider", selection: $segment) {
                    Text("All").tag("all")
                    ForEach(segmentProviders) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.segmented)
            }
            if showsUsageHistory {
                todayCard
            }
            ForEach(visibleProviders.filter { pid == nil || $0.id == pid }, id: \.uid) {
                providerCard($0, duplicates: duplicates)
            }
            if !hidden.contains("claude") && (pid == nil || pid == "claude") {
                ForEach(displayLiveBlocks) { item in
                    liveCard(item.block, deviceLabel: displayLiveBlocks.count > 1 ? item.deviceLabel : nil)
                }
            }
            if showsUsageHistory {
                streakCard
                chartCard
            }
            let models = today?.mergedModels.filter { pid == nil || providerId(forModel: $0.modelName) == pid } ?? []
            if !models.isEmpty {
                modelCard(models)
            }
            if let error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding()
    }

    private var todayCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Today")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline) {
                Text(fmtUSD(today?.cost(for: pid) ?? 0))
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                Spacer()
                VStack(alignment: .trailing) {
                    Text("\(fmtTokens(today?.tokens(for: pid) ?? 0)) tokens")
                    Text("7d \(fmtUSD(weekCost))")
                    Text("30d \(fmtUSD(daily.suffix(30).reduce(0) { $0 + $1.cost(for: pid) }))")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .cardStyle()
    }

    private func todayCost(of p: Provider) -> Double {
        today?.cost(for: p.id) ?? 0
    }

    /// 화면에 그릴 카드. 오래된 카드 정리(hidingOutdatedCards)는 여기서만 한다,
    /// `providers` 자체는 스트릭 보호의 계정 목록이 쓰도록 걸러지지 않은 채로 둔다.
    private var visibleProviders: [Provider] {
        providers.hidingOutdatedCards().filter { !hidden.contains($0.id) }
    }

    /// Visibility is a local preference. Apply it immediately, including the
    /// selected tab, even when the next network refresh is slow or fails.
    private func syncProviderVisibility() {
        hidden = ChargeConfig.hiddenProviders
        if let pid, hidden.contains(pid) { segment = "all" }
    }

    /// 화면에 보이는 계정 스냅샷(페이로드에서 온 값 전부)을 비운다.
    /// 새 페이로드 필드를 추가하면 load()의 대입과 여기 둘 다에 넣는다.
    /// payloadEpoch, lastWidgetSync, segment, error, showOnboarding은 건드리지 않고
    /// 위젯 리로드나 알림 재예약도 하지 않는다, 그건 호출부가 각자 정한다.
    private func clearPayload() {
        daily = []
        live = nil
        liveBlocks = []
        providers = []
        devices = []
        quotaBlocks = []
        generatedAt = nil
        // 비운 뒤에는 "연결된 컴퓨터 없음"도 모르는 상태다, 다음 성공 조회가 다시 정한다
        hasLoaded = false
    }

    /// 같은 프로바이더가 계정별 카드로 2개 이상인 id 집합 — 카드마다 전체를 재스캔하지 않게 한 번만 계산
    private var duplicateProviderIds: Set<String> {
        var seen = Set<String>()
        var dups = Set<String>()
        for p in visibleProviders where !seen.insert(p.id).inserted { dups.insert(p.id) }
        return dups
    }

    /// 세그먼트용: 같은 프로바이더의 계정별 카드가 여러 개여도 세그먼트는 하나만
    private var segmentProviders: [Provider] {
        var seen = Set<String>()
        return visibleProviders.filter { seen.insert($0.id).inserted }
    }

    /// last_seen이 갱신될 때마다 행이 뒤바뀌지 않게 이름 기준 고정 정렬
    private var sortedDevices: [CollectorDevice] {
        devices.sorted { ($0.shortLabel ?? "", $0.id) < ($1.shortLabel ?? "", $1.id) }
    }

    /// 새 페이로드는 활성 블록을 기기별로 모두 주고, 구버전 캐시는 대표 live 하나만 가진다.
    private var displayLiveBlocks: [DeviceActiveBlock] {
        if !liveBlocks.isEmpty { return liveBlocks }
        guard let live else { return [] }
        return [DeviceActiveBlock(deviceId: "legacy", deviceLabel: nil, block: live, collectedAt: nil)]
    }

    private func connectionStatus(at now: Date) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                if devices.isEmpty {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(Color.secondary)
                            .frame(width: 9, height: 9)
                        Text(loading ? "Checking PC connection" : "No PC paired")
                            .font(.caption.weight(.semibold))
                    }
                } else {
                    ForEach(sortedDevices) { device in
                        deviceStatusRow(device, at: now)
                    }
                }
            }
            Spacer(minLength: 8)
            if loading {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func deviceStatusRow(_ device: CollectorDevice, at now: Date) -> some View {
        let isTracking = device.isTracking(at: now)
        let displayName = device.shortLabel ?? String(localized: "Linked PC")
        // 수집 경고는 추적 중일 때만 — 오프라인 기기는 주황 점(Waiting)이 이미 상태를 말해준다
        let issues = isTracking ? device.visibleCollectIssues(hidden: hidden) : []
        // 상태를 안 보내는 구버전 수집기는 "이상 없음"이 아니라 "모름"이다, 초록불로 단언하지 않는다
        let statusUnknown = isTracking && issues.isEmpty && device.isLegacyCollector
        // 최신 수집기인데 볼 프로바이더가 하나도 없는 PC(자격증명 전무), 구버전과 같은 안내를 하면
        // "업데이트하세요"라는, 해봐야 아무것도 안 바뀌는 말이 된다
        let noProviders = isTracking && issues.isEmpty && device.hasNoProviders
        return HStack(spacing: 10) {
            Circle()
                .fill(!isTracking ? Color.orange
                      : !issues.isEmpty ? Color.yellow
                      : statusUnknown || noProviders ? Color.secondary : Color.green)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(!isTracking ? "Waiting for PC"
                     : statusUnknown ? "Tracking (status unknown)"
                     : noProviders ? "Tracking (no AI tools found)" : "PC tracking active")
                    .font(.caption.weight(.semibold))
                ForEach(issues) { issue in
                    VStack(alignment: .leading, spacing: 1) {
                        // 확인된 Claude 로그인 문제는 문턱 없이 바로 "확인 필요"다(기다려도 낫지 않는다).
                        // 요청 제한과 그 밖의 오류는 5회, 20분 문턱을 넘기 전까지 "다시 확인 중"이다.
                        switch issue.headline(lastAttempt: device.lastSeenDate) {
                        case .setup:
                            Text("Check \(issue.providerName) setup on this PC")
                        case .needsAttention:
                            Text("\(issue.providerName) usage needs attention")
                        case .retrying:
                            Text("Retrying \(issue.providerName) usage")
                        case .unreadable:
                            // Older collectors have no failure count; don't invent one.
                            Text("Charge can't read \(issue.providerName) usage on this PC")
                        }
                        // 만료는 "Claude Code를 한 번 여세요", 폐기와 끝난 로그인은 "다시 로그인", 요청 제한은 다음 시도 시각.
                        // 실패 횟수가 붙는 새 수집기에서도 사용자가 할 일은 같으므로 항상 붙인다.
                        // 일반 설정 안내(credentials_missing)에는 힌트가 없다(actionHint가 nil).
                        if let hint = issue.actionHint(at: now) {
                            Text(hint)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.yellow)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("collectionIssue-\(device.id)-\(issue.providerId)")
                }
                if statusUnknown {
                    Text("Update the collector on this PC to see per-provider status")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
                if noProviders {
                    // 수집기는 멀쩡하다, 읽을 도구가 없는 것이라 할 수 있는 조치가 다르다
                    Text("Sign in to an AI tool on this PC to see usage")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
                if let lastSeen = device.lastSeenDate {
                    let relative = lastSeen.formatted(
                        .relative(presentation: .numeric, unitsStyle: .abbreviated)
                    )
                    Text(verbatim: "\(displayName) · \(relative)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(displayName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private struct RecoverySuggestion: Identifiable {
        let device: CollectorDevice
        let issue: CollectorDevice.CollectIssue
        let hasHealthyDevice: Bool
        var id: String { issue.providerId }
    }

    private func recoverySuggestions(at now: Date) -> [RecoverySuggestion] {
        var seen = Set<String>()
        return sortedDevices.filter { $0.isTracking(at: now) }.flatMap { device in
            device.visibleCollectIssues(hidden: hidden).compactMap { issue -> RecoverySuggestion? in
                guard issue.needsSetup || issue.isPersistent(lastAttempt: device.lastSeenDate),
                      seen.insert(issue.providerId).inserted else { return nil }
                // 다른 기기가 ok를 보낼 때만 정상이다. shared는 수집하지 않은 기기라 세지 않는다(hasHealthyPeer 참고).
                let healthy = device.hasHealthyPeer(for: issue.providerId, among: devices, at: now)
                return RecoverySuggestion(device: device, issue: issue, hasHealthyDevice: healthy)
            }
        }
    }

    private func collectionRecoveryCard(_ suggestion: RecoverySuggestion, now: Date) -> some View {
        let issue = suggestion.issue
        return VStack(alignment: .leading, spacing: 10) {
            Label("Check \(issue.providerName) usage", systemImage: "exclamationmark.circle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.yellow)
            if let label = suggestion.device.shortLabel {
                Text(verbatim: label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // 횟수는 말하지 않는다. 수집기는 요청을 보내지 않은 사이클(만료 사전 확인, 요청 제한 대기)도
            // 연속 실패로 세므로 "N회 연속 실패"는 보내지 않은 요청까지 실패로 센다. 지속 시간만은 늘 참이다.
            if !issue.needsSetup, let duration = issue.failingDuration(lastAttempt: suggestion.device.lastSeenDate) {
                Text("Usage couldn't be collected for at least \(CollectorDevice.CollectIssue.atLeastDurationText(duration)).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(issue.guidance(at: now))
                .font(.footnote)
            if suggestion.hasHealthyDevice {
                Text("Another PC is reporting this provider normally. Check the PC shown above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("No longer using it? Hide its cards, warnings, and reset notifications. You can show it again in Settings. PC collection continues.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Hide \(issue.providerName)") {
                    hideProvider(issue)
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
                .accessibilityIdentifier("hideProvider-\(issue.providerId)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("collectionRecovery-\(issue.providerId)")
    }

    private func hideProvider(_ issue: CollectorDevice.CollectIssue) {
        var known = ChargeConfig.knownProviders
        known[issue.providerId] = issue.providerName
        ChargeConfig.knownProviders = known
        ChargeConfig.setHidden(issue.providerId, true)
        syncProviderVisibility()
        ResetNotifications.cancelProvider(id: issue.providerId)
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: 스트릭 (잔디)

    /// 프로바이더 스트릭은 현재 관측 중인 모든 계정이 하루 전체 차단된 경우에만 보호한다.
    /// 계정 하나라도 사용 가능했거나 서버가 차단 이력을 모르면 보호하지 않는 보수적 규칙이다.
    private func protectedPeriods(for pid: String?) -> Set<String> {
        guard let pid else { return [] } // 전체 스트릭은 특정 프로바이더 한도 때문에 보호하지 않는다
        // 화면용 정리(오래된 카드 숨김) 전의 목록을 쓴다. 카드가 가려졌다고 그 계정이 사라진 것은 아니다.
        let accounts = Set(providers.filter { $0.id == pid }.map { $0.account ?? "" })
        return StreakProtection.protectedPeriods(
            providerId: pid,
            accounts: accounts,
            blocks: quotaBlocks
        )
    }

    private func streak(for pid: String?) -> Int {
        let costByDay = Dictionary(uniqueKeysWithValues: daily.map { ($0.period, $0.cost(for: pid)) })
        let protected = protectedPeriods(for: pid)
        var count = 0
        var cursor = Date()
        // 오늘은 아직 끝나지 않았으므로 기록도 보호도 없으면 어제부터 센다.
        // 보호일은 건너뛰되 활동일처럼 count를 올리지는 않는다.
        let todayPeriod = ChargeDate.day.string(from: cursor)
        if (costByDay[todayPeriod] ?? 0) <= 0 && !protected.contains(todayPeriod) {
            cursor = Calendar.current.date(byAdding: .day, value: -1, to: cursor)!
        }
        var scanned = 0
        while scanned < 120 {
            let period = ChargeDate.day.string(from: cursor)
            if (costByDay[period] ?? 0) > 0 {
                count += 1
            } else if !protected.contains(period) {
                break
            }
            scanned += 1
            cursor = Calendar.current.date(byAdding: .day, value: -1, to: cursor)!
        }
        return count
    }

    private var streakCard: some View {
        let f = ChargeDate.day
        let costByDay = Dictionary(uniqueKeysWithValues: daily.map { ($0.period, $0.cost(for: pid)) })
        let weeks = ChargeDate.streakWeeks
        let start = Calendar.current.date(byAdding: .day, value: -(weeks * 7 - 1), to: Date())!
        let maxCost = max(costByDay.values.max() ?? 0, 0.01)
        let todayRatio = (today?.cost(for: pid) ?? 0) / maxCost
        let protected = protectedPeriods(for: pid)
        let todayProtected = protected.contains(ChargeDate.todayString())

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Streak")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("🔥 \(streak(for: pid)) day streak")
                    .font(.caption.bold())
            }
            HStack(alignment: .top, spacing: 4) {
                ForEach(0..<weeks, id: \.self) { col in
                    VStack(spacing: 4) {
                        ForEach(0..<7, id: \.self) { row in
                            let date = Calendar.current.date(byAdding: .day, value: col * 7 + row, to: start)!
                            let period = f.string(from: date)
                            let cost = costByDay[period] ?? 0
                            let isProtected = cost <= 0 && protected.contains(period)
                            let future = date > Date()
                            ZStack {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(future ? .clear
                                          : isProtected ? Color.blue.opacity(0.32)
                                          : cost <= 0 ? Color.white.opacity(0.07)
                                          : ChargeTheme.accent.opacity(max(0.18, cost / maxCost)))
                                if isProtected && !future {
                                    Image(systemName: "shield.fill")
                                        .font(.system(size: 5, weight: .bold))
                                        .foregroundStyle(Color.blue.opacity(0.95))
                                }
                            }
                                .frame(maxWidth: .infinity)
                                .aspectRatio(1, contentMode: .fit)
                                .accessibilityLabel(isProtected
                                    ? String(localized: "Streak protected")
                                    : period)
                        }
                    }
                }
            }
            if todayProtected {
                Label("Streak protected today", systemImage: "shield.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.blue)
            }
            if (today?.cost(for: pid) ?? 0) > 0 {
                Text(String(format: String(localized: "today_peak_ratio"), Int(min(todayRatio, 1) * 100)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .cardStyle()
    }

    private func providerCard(_ p: Provider, duplicates: Set<String>) -> some View {
        // 나이 문구와 게이지 톤은 같은 판정을 봐야 한다, 한 번만 재서 둘 다에 넘긴다
        let freshness = p.freshness()
        let providerLimit = p.providerWideLimit()

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                HStack(spacing: 6) {
                    ProviderGlyph(providerId: p.id, name: p.name)
                        .frame(width: 15, height: 15)
                    Text(p.name)
                        .font(.headline)
                }
                if let plan = p.plan {
                    Text(plan)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(ChargeTheme.accent)
                        .background(ChargeTheme.accent.opacity(0.15), in: Capsule())
                }
                if duplicates.contains(p.id), let context = p.accountContextLabel {
                    Label(context, systemImage: "person.crop.circle")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if let st = p.status, !st.isHealthy {
                    Circle()
                        .fill(st.indicator == "critical" ? .red : st.indicator == "major" ? .orange : .yellow)
                        .frame(width: 8, height: 8)
                }
                Spacer()
                // daily 비용에는 account 키가 없으므로 계정 카드가 여러 개일 때 같은
                // 프로바이더 합계를 각 카드의 비용인 것처럼 반복 표시하지 않는다.
                let cost = duplicates.contains(p.id) ? 0 : todayCost(of: p)
                if cost > 0 {
                    Text("Today \(fmtUSD(cost))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let st = p.status, !st.isHealthy, let desc = st.description {
                Text(desc)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            collectionAgeLine(freshness)
            availabilityBanner(p, freshness: freshness)
            // 창 표시 상태도 같은 신선도 판정으로 만든다: 묵은 스냅샷의 리셋 시각 없는 창은 값 미상.
            // unavailable은 추정값(state.window.percent)으로 판정한다, 위젯은 원값을 쓰지만 카드는 리셋이 지난 창을 추정치로 그린다
            ForEach(p.drawableWindows(stale: freshness.isStale), id: \.window.id) { item in
                gaugeRow(
                    title: item.window.title,
                    state: item.state,
                    stale: freshness.isStale,
                    unavailable: providerLimit != nil && item.state.window.percent < 100
                )
            }
        }
        .cardStyle()
    }

    /// 게이지 중 하나만 보지 않고 계정 전체 차단을 카드의 첫 상태로 말한다.
    /// 모델별 extras 100%는 "Claude 전체 사용 불가"로 과장하지 않고 범위를 이름에 남긴다.
    @ViewBuilder
    private func availabilityBanner(_ provider: Provider, freshness: CollectionFreshness) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            if let limit = provider.activeLimit(at: context.date) {
                let title = limit.isProviderWide
                    ? String(localized: "Unavailable · \(limit.title) limit reached")
                    : String(localized: "\(limit.title) unavailable")
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: limit.symbolName)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.caption.bold())
                        if freshness.isStale {
                            Text("Last checked status")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if let reset = limit.resetDate {
                            Text("Available \(reset.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Reset time unavailable")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(limit.tint)
                .padding(9)
                .background(limit.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// 수집된 지 오래된 스냅샷, 게이지가 현재 상태가 아닐 수 있음을 알린다.
    /// 임계값은 위젯과 공유한다(ChargeFreshness), 안 그러면 같은 데이터가 위젯에선 경고, 앱에선 정상이다.
    /// 문구 규칙(미상은 침묵, 믿을 수 없는 시각은 "오래된 데이터")은 CollectionFreshness.ageText에 있다
    @ViewBuilder
    private func collectionAgeLine(_ freshness: CollectionFreshness) -> some View {
        if let text = freshness.ageText {
            Text(text)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    /// stale: 이 프로바이더의 스냅샷이 묵었을 때, 위젯과 같은 톤으로 게이지를 낮춘다.
    /// 임계값만 공유하고 처리가 갈리면(위젯은 흐리게, 앱은 밝게) 같은 데이터가 두 곳에서 다르게 읽힌다.
    private func gaugeRow(
        title: String,
        state: RateWindowDisplayState,
        stale: Bool = false,
        unavailable: Bool = false
    ) -> some View {
        let window = state.window

        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if state.isEstimated {
                    Label("Estimated", systemImage: "clock")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                if let reset = window.resetText {
                    Text(reset)
                        .font(.caption)
                        .foregroundStyle(state.isEstimated ? .tertiary : .secondary)
                }
            }
            if window.timeProgress != nil {
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    usageGauge(window, isEstimated: state.isEstimated, stale: stale, unknown: state.isUnknown)
                }
            } else {
                usageGauge(window, isEstimated: state.isEstimated, stale: stale, unknown: state.isUnknown)
            }
            HStack(spacing: 3) {
                if state.isUnknown {
                    // 묵은 스냅샷에 리셋 시각도 없다, 그 사이 창이 어떻게 됐는지 모르므로 숫자를 쓰지 않는다
                    Text("No recent data")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                } else {
                    Text("\(Int(window.percent))%")
                        .font(.caption.monospacedDigit())
                        // 막대만 흐리고 숫자가 밝으면 숫자가 현재 값처럼 읽힌다
                        .foregroundStyle(stale ? .secondary : .primary)
                    if state.isEstimated {
                        Text("estimated")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text("used")
                            .font(.caption)
                            .foregroundStyle(stale ? .tertiary : .secondary)
                    }
                    Spacer()
                }
                if !state.isUnknown, !state.isEstimated, window.percent >= 100 {
                    Text("Limit reached")
                        .font(.caption.bold())
                        .foregroundStyle(.red)
                } else if let eta = state.paceWarning {
                    Text("⚡ On pace to run out in \(paceShort(eta))")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .opacity(unavailable ? 0.52 : 1)
    }

    private func usageGauge(
        _ window: RateWindow,
        isEstimated: Bool,
        stale: Bool = false,
        unknown: Bool = false
    ) -> some View {
        // 값을 모르는 창은 채우지 않은 빈 트랙만 그린다(0%로 채운 막대와 구분되도록 흐리게)
        let usage = unknown ? 0 : min(1, max(0, window.percent / 100))
        let timeProgress = window.timeProgress
        let tint: Color = window.percent >= critThreshold ? .red
            : window.percent >= warnThreshold ? .orange
            : .green
        // 추정값이든 묵은 스냅샷이든 "지금 상태가 아니다"는 같은 말이라 시각 처리를 하나로 쓴다
        // (낡음은 바로 위 나이 문구가 별도 요소로 읽히므로 접근성 라벨은 건드리지 않는다)
        let faded = isEstimated || stale || unknown

        return GeometryReader { geo in
            ZStack {
                Capsule()
                    .fill(.white.opacity(faded ? 0.07 : 0.13))
                    .frame(height: 5)
                Capsule()
                    .fill(tint.opacity(faded ? 0.45 : 1))
                    .frame(width: geo.size.width * usage, height: 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .blur(radius: faded ? 0.45 : 0)
                if let timeProgress {
                    let markerWidth = 2.0
                    let markerCenter = min(
                        geo.size.width - markerWidth / 2,
                        max(markerWidth / 2, geo.size.width * timeProgress)
                    )
                    RoundedRectangle(cornerRadius: 1)
                        .fill(.white.opacity(faded ? 0.45 : 0.9))
                        .frame(width: markerWidth, height: 10)
                        .position(x: markerCenter, y: geo.size.height / 2)
                        .blur(radius: faded ? 0.45 : 0)
                }
            }
        }
        .frame(height: 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isEstimated ? "Estimated usage" : "Usage")
        .accessibilityValue(unknown ? Text("No recent data") : Text("\(Int(window.percent)) percent"))
    }

    private func paceShort(_ d: Date) -> String {
        let sec = max(0, Int(d.timeIntervalSinceNow))
        let day = sec / 86400, h = (sec % 86400) / 3600, m = (sec % 3600) / 60
        if day > 0 { return "\(day)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }

    private func liveCard(_ block: ActiveBlock, deviceLabel: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle().fill(.green).frame(width: 8, height: 8)
                Text("Current 5h window")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let deviceLabel {
                    Label(deviceLabel, systemImage: "desktopcomputer")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer()
                if let end = block.end {
                    Text("Resets \(end.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(fmtUSD(block.costUSD))
                    .font(.title2.bold())
                Spacer()
                if let rate = block.burnRate {
                    Text("\(fmtUSD(rate.costPerHour))/hr")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            ProgressView(value: block.windowProgress)
                .tint(.green)
            if let proj = block.projection {
                Text("Projected \(fmtUSD(proj.totalCost)) by window end")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .cardStyle()
    }

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Cost, last \(chartDays) days")
                .font(.caption)
                .foregroundStyle(.secondary)
            Chart(daily.suffix(chartDays)) { day in
                BarMark(
                    x: .value("Date", day.date, unit: .day),
                    y: .value("Cost", day.cost(for: pid))
                )
                .foregroundStyle(.tint)
                .cornerRadius(3)
            }
            .frame(height: 160)
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: 3)) { _ in
                    AxisValueLabel(format: .dateTime.month(.defaultDigits).day())
                }
            }
        }
        .cardStyle()
    }

    private func modelCard(_ models: [ModelBreakdown]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Today by model")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(models.prefix(5)) { m in
                HStack {
                    Text(m.modelName)
                        .font(.footnote)
                        .lineLimit(1)
                    Spacer()
                    Text(fmtUSD(m.cost))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .cardStyle()
    }

    /// 위젯이 실제 렌더링하는 값만 추린 지문. 기기 last_seen_at·generatedAt처럼 매 사이클
    /// 변하는 값은 제외해, 표시 내용이 그대로면 불필요한 위젯 리로드를 하지 않는다.
    /// (generatedAt = charge_live 타임스탬프에만 의존하면 백엔드 ingest 방식에 결합되므로 사용하지 않는다.)
    private func widgetFingerprint(_ payload: UsagePayload) -> String {
        func win(_ w: RateWindow?) -> String {
            guard let w else { return "-" }
            return "\(w.percent):\(w.resetsAt ?? "")"
        }
        let provs = (payload.providers ?? [])
            .sorted { $0.uid < $1.uid }
            .map { p -> String in
                let extras = (p.extras ?? [])
                    .map { "\($0.name)=\(win($0.window))" }
                    .joined(separator: ",")
                return "\(p.uid)|\(p.plan ?? "")|\(p.status?.indicator ?? "")|S\(win(p.session))|W\(win(p.weekly))|E[\(extras)]"
            }
            .joined(separator: ";")
        let today = payload.daily.first { $0.period == ChargeDate.todayString() }?.totalCost ?? 0
        let live = payload.live?.costUSD ?? -1
        return "\(provs)#today:\(today)#live:\(live)"
    }

    // Swift 5 모드에서 nonisolated async는 백그라운드 실행자에서 돌므로 @State 변경이
    // 메인 스레드를 벗어난다 — loading 인디케이터가 안 그려지는 원인. 명시적으로 메인에 격리한다.
    @MainActor
    private func load(reloadWidgets: Bool = false) async {
        syncProviderVisibility()
        // 이미 로드 중이면 끝날 때까지 기다렸다가 새로 로드한다 (풀 리프레시가 즉시 끝나 보이는 것 방지)
        while loading {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        loading = true
        defer { loading = false }
        do {
            // 로드 시작 시점의 세션 세대 — 로그아웃/재로그인을 건너온 응답인지 판별용
            let epoch = ChargeAuth.sessionEpoch
            let payload = try await ChargeAPI.fetchAll()
            daily = payload.daily
            live = payload.live
            liveBlocks = payload.liveBlocks ?? []
            // 사용자 순서는 데이터가 바뀔 때만 변한다 — 렌더마다가 아니라 로드 시 한 번 정렬
            // (설정 시트에서 순서를 바꾸면 onDismiss의 load()가 다시 반영한다)
            providers = ChargeConfig.sortedByUserOrder(payload.providers ?? [])
            devices = payload.devices ?? []
            quotaBlocks = payload.quotaBlocks ?? []
            payloadEpoch = epoch
            hasLoaded = true
            ChargeConfig.rememberProviders(providers)
            // 숨긴 프로바이더는 알림도 받지 않는다 — 예약 시점의 공유 저장소 설정으로 거른다.
            // (데모 모드 처리는 reschedule 내부에서 — 예약 대신 기존 알림까지 정리한다)
            ResetNotifications.reschedule(
                providers: providers.filter { !ChargeConfig.hiddenProviders.contains($0.id) },
                warnThreshold: warnThreshold,
                sessionEpoch: epoch
            )
            // 선택 중인 세그먼트가 숨겨졌거나 사라졌으면 전체로 복귀
            if let pid, !visibleProviders.contains(where: { $0.id == pid }) {
                segment = "all"
            }
            if let g = payload.generatedAt {
                generatedAt = ChargeDate.instant(g)
            }
            error = nil
            // 위젯이 실제 보여주는 값이 바뀌었거나(60초 폴링 포함) 명시적 요청이면 리로드한다.
            // reloadAllTimelines()는 위젯 프로세스가 자기 타임라인을 다시 만들며 최신 데이터를 받아온다.
            let fingerprint = widgetFingerprint(payload)
            if reloadWidgets || fingerprint != lastWidgetSync {
                lastWidgetSync = fingerprint
                WidgetCenter.shared.reloadAllTimelines()
            }
        } catch ChargeError.notConfigured {
            // 로그아웃 상태 — 이전 계정 데이터를 화면에서 지우고 온보딩으로 유도
            clearPayload()
            self.error = String(localized: "Sign in to see your usage.")
            showOnboarding = true
        } catch is CancellationError {
            // 뷰 전환 등으로 취소된 로드 — 에러 아님
        } catch let e as URLError where e.code == .cancelled {
            // 위와 동일
        } catch {
            self.error = String(localized: "Failed to load: \(error.localizedDescription)")
            // 캐시가 무효화된 상태(기기 삭제 직후 등)라면 화면의 이전 스냅샷도 함께 비운다 —
            // 남겨두면 삭제된 컴퓨터의 사용량이 다음 성공 로드까지 계속 보인다
            if !ChargeAPI.hasCache {
                clearPayload()
            }
        }
    }
}

/// SwiftUI ScrollView의 배킹 UIScrollView에 UIKit UIRefreshControl을 단다.
///
/// SwiftUI의 `.refreshable`은 (iOS 17~26에서) 손을 떼는 순간 액션 태스크를 취소하고
/// 인디케이터를 즉시 접어버려, "로드가 끝날 때까지 동글뱅이 유지"가 불가능하다.
/// UIRefreshControl은 endRefreshing()을 부를 때까지 인디케이터가 유지되는 것이
/// 보장되므로, 로드 완료(+상태 반영) 후에만 해제한다.
private struct RefreshControlAttacher: UIViewRepresentable {
    let onRefresh: @MainActor () async -> Void

    func makeUIView(context: Context) -> HelperView {
        let view = HelperView()
        view.onRefresh = onRefresh
        return view
    }

    func updateUIView(_ uiView: HelperView, context: Context) {
        uiView.onRefresh = onRefresh
    }

    final class HelperView: UIView {
        var onRefresh: (@MainActor () async -> Void)?
        private weak var attached: UIScrollView?
        private let control = UIRefreshControl()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // didMoveToWindow 시점엔 아직 스크롤뷰 밖일 수 있고, SwiftUI가 렌더링 중
            // refreshControl을 되돌릴 수도 있어 레이아웃마다 재확인한다
            attachIfNeeded()
        }

        private func attachIfNeeded() {
            guard window != nil else { return }
            if attached == nil {
                var ancestor = superview
                while let current = ancestor, !(current is UIScrollView) {
                    ancestor = current.superview
                }
                guard let scrollView = ancestor as? UIScrollView else { return }
                control.addTarget(self, action: #selector(handleRefresh(_:)), for: .valueChanged)
                attached = scrollView
            }
            // SwiftUI가 렌더링 중 refreshControl을 nil로 되돌리므로 매 레이아웃마다 복원한다
            if let scrollView = attached, scrollView.refreshControl !== control {
                scrollView.refreshControl = control
            }
        }

        @objc private func handleRefresh(_ control: UIRefreshControl) {
            // 분리된 태스크라 제스처/뷰 갱신에 취소되지 않고, 로드와 상태 반영이
            // 끝난 뒤에야 endRefreshing으로 인디케이터를 해제한다
            Task { @MainActor in
                await onRefresh?()
                control.endRefreshing()
            }
        }
    }
}

private extension View {
    func cardStyle() -> some View {
        self
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(ChargeTheme.card, in: RoundedRectangle(cornerRadius: 16))
    }
}
