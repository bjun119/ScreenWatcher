import SwiftUI

// MARK: - 설정 메인 화면

struct SettingsView: View {

    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var coordinator = AppCoordinator.shared

    @State private var tokenInput: String = ""
    @State private var showToken: Bool = false
    @State private var showBotGuide: Bool = false
    @State private var showPermissionGuide: Bool = false
    @State private var showSavedConfirmation: Bool = false
    @State private var showAuthConfirmation: Bool = false
    @State private var showResetAuthConfirmation: Bool = false
    @State private var showManualAuthEditor: Bool = false
    @State private var manualAuthDate: Date = Date()
    @State private var now: Date = Date()
    @State private var permissionStatus: PermissionStatus = PermissionService.shared.checkStatus()

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    telegramSection
                    Divider()
                    variationalSection
                    Divider()
                    intervalSection
                    Divider()
                    filterSection
                    Divider()
                    permissionSection
                    Divider()
                    systemSection
                }
                .padding(20)
            }

            Divider()

            // 하단 버튼
            HStack {
                Button("봇 만들기 가이드") {
                    showBotGuide = true
                }
                .buttonStyle(.link)

                Button("권한 설정 가이드") {
                    showPermissionGuide = true
                }
                .buttonStyle(.link)

                Spacer()

                if showSavedConfirmation {
                    Text("저장됨")
                        .foregroundColor(.green)
                        .transition(.opacity)
                }

                Button("저장") {
                    saveSettings()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(tokenInput.isEmpty && KeychainHelper.shared.readToken() == nil)

                Button("닫기") {
                    NSApp.keyWindow?.close()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 480)
        .onAppear {
            tokenInput = KeychainHelper.shared.readToken() ?? ""
            permissionStatus = PermissionService.shared.checkStatus()
        }
        .onReceive(timer) { date in
            now = date
            permissionStatus = PermissionService.shared.checkStatus()
        }
        .sheet(isPresented: $showBotGuide) {
            BotGuideView()
        }
        .sheet(isPresented: $showPermissionGuide) {
            PermissionGuideView()
        }
    }

    // MARK: - Telegram 섹션

    private var telegramSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Telegram 설정", systemImage: "paperplane.fill")
                .font(.headline)

            // Bot Token
            HStack {
                Text("Bot Token")
                    .frame(width: 80, alignment: .leading)

                if showToken {
                    TextField("123456789:ABCdef...", text: $tokenInput)
                        .textFieldStyle(.roundedBorder)
                } else {
                    SecureField("Bot Token 입력", text: $tokenInput)
                        .textFieldStyle(.roundedBorder)
                }

                Button(showToken ? "숨기기" : "보기") {
                    showToken.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("테스트") {
                    Task {
                        await coordinator.testConnection(token: tokenInput)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(tokenInput.isEmpty || coordinator.isTestingConnection)
            }

            // 테스트 결과
            if coordinator.isTestingConnection {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("연결 확인 중...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else if let msg = coordinator.connectionTestMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundColor(msg.hasPrefix("연결 성공") ? .green : .red)
            }

            // Chat ID
            HStack {
                Text("Chat ID")
                    .frame(width: 80, alignment: .leading)
                TextField("예: 123456789 또는 -100...", text: $settings.chatId)
                    .textFieldStyle(.roundedBorder)
            }
        }
    }

    // MARK: - Variational 재인증 섹션

    private var variationalSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Variational 재인증 관리", systemImage: "key.fill")
                    .font(.headline)

                Spacer()

                Toggle("알림 사용", isOn: $settings.variationalReminderEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(walletStatusText)
                    .font(.subheadline)
                    .foregroundColor(walletStatusColor)

                if let lastAuth = currentLastAuthDate {
                    Text("만료 예정: \(WalletAuthReminderService.formatExpirationDate(lastAuth))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if let snoozeDate = currentSnoozeUntil, now < snoozeDate {
                    HStack(spacing: 8) {
                        Label("알림 일시 중지 중 (\(WalletAuthReminderService.formatTimeOnly(snoozeDate))까지)", systemImage: "bell.slash.fill")
                            .font(.caption)
                            .foregroundColor(.orange)

                        Button("해제") {
                            coordinator.clearVariationalSnooze()
                            now = Date()
                        }
                        .buttonStyle(.link)
                        .controlSize(.small)
                    }
                }
            }

            HStack(spacing: 8) {
                Button("Variational 인증 완료") {
                    showAuthConfirmation = true
                }
                .buttonStyle(.borderedProminent)
                .alert("Variational 인증 완료", isPresented: $showAuthConfirmation) {
                    Button("확인", role: .destructive) {
                        coordinator.markVariationalAuthenticated()
                        showManualAuthEditor = false
                        now = Date()
                    }
                    Button("취소", role: .cancel) {}
                } message: {
                    Text("Variational 지갑 인증을 실제로 완료하셨나요?\n인증 타이머가 현재 시각으로 초기화됩니다.")
                }

                Button(showManualAuthEditor ? "시각 수정 닫기" : "인증 시각 수정") {
                    manualAuthDate = currentLastAuthDate ?? Date()
                    showManualAuthEditor.toggle()
                }
                .buttonStyle(.bordered)

                if currentLastAuthDate != nil {
                    Button("초기화") {
                        showResetAuthConfirmation = true
                    }
                    .buttonStyle(.bordered)
                    .alert("인증 기록 초기화", isPresented: $showResetAuthConfirmation) {
                        Button("초기화", role: .destructive) {
                            coordinator.resetVariationalAuthentication()
                            showManualAuthEditor = false
                            now = Date()
                        }
                        Button("취소", role: .cancel) {}
                    } message: {
                        Text("저장된 Variational 인증 기록을 삭제하시겠습니까?")
                    }
                }
            }

            if showManualAuthEditor {
                HStack(spacing: 8) {
                    DatePicker(
                        "인증 일시",
                        selection: $manualAuthDate,
                        in: ...Date(),
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .labelsHidden()

                    Button("적용") {
                        coordinator.markVariationalAuthenticated(at: manualAuthDate)
                        showManualAuthEditor = false
                        now = Date()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(6)
            }

            if settings.variationalReminderEnabled {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("알림음 켜기 (무음 해제)", isOn: $settings.variationalNotificationSound)

                    Toggle("텔레그램 원격 제어 (버튼 / /auth, /status, /snooze)", isOn: Binding(
                        get: { settings.variationalRemoteControlEnabled },
                        set: { newValue in
                            settings.variationalRemoteControlEnabled = newValue
                            coordinator.refreshTelegramBotPolling()
                        }
                    ))

                    Toggle("캡쳐 시 화면에서 세션 만료 문구 자동 감지", isOn: $settings.detectSessionExpiredOnCapture)

                    Toggle("야간 방해금지 시간대 사용", isOn: $settings.variationalQuietHoursEnabled)

                    if settings.variationalQuietHoursEnabled {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("방해금지:")
                                    .font(.caption)
                                    .foregroundColor(.secondary)

                                Picker("시작 시", selection: $settings.variationalQuietStartHour) {
                                    ForEach(0..<24, id: \.self) { Text("\($0)시") }
                                }
                                .labelsHidden()
                                .frame(width: 70)

                                Text("~")

                                Picker("종료 시", selection: $settings.variationalQuietEndHour) {
                                    ForEach(0..<24, id: \.self) { Text("\($0)시") }
                                }
                                .labelsHidden()
                                .frame(width: 70)
                            }

                            Toggle("긴급 단계(만료 3시간 전·만료 초과)는 방해금지 무시", isOn: $settings.variationalBypassQuietOnUrgent)
                                .font(.caption)
                        }
                        .padding(.leading, 16)
                    }
                }
            }

            Text("6일 경과 시 단계별 알림을 전송하며, 만료 초과 시 주기 캡쳐 메시지에도 경고 문구를 함께 표시합니다.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var currentLastAuthDate: Date? {
        UserDefaults.standard.object(forKey: "variationalLastAuthDate") as? Date
    }

    private var currentSnoozeUntil: Date? {
        UserDefaults.standard.object(forKey: "variationalSnoozeUntil") as? Date
    }

    private var walletStatusColor: Color {
        guard settings.variationalReminderEnabled else { return .secondary }
        guard let lastAuth = currentLastAuthDate else {
            return .secondary
        }
        let elapsed = max(0, now.timeIntervalSince(lastAuth))
        if elapsed >= 7 * 86400 { return .red }
        if elapsed >= 6 * 86400 { return .orange }
        return .green
    }

    private var walletStatusText: String {
        guard settings.variationalReminderEnabled else {
            return "Variational 재인증 알림이 꺼져 있습니다."
        }
        guard let lastAuth = currentLastAuthDate else {
            return "인증 기록 없음 — 인증 완료 버튼을 눌러 시작하세요."
        }
        let elapsed = max(0, now.timeIntervalSince(lastAuth))
        let days = Int(elapsed / 86400)
        let hours = Int((elapsed.truncatingRemainder(dividingBy: 86400)) / 3600)
        let minutes = Int((elapsed.truncatingRemainder(dividingBy: 3600)) / 60)
        let seconds = Int(elapsed.truncatingRemainder(dividingBy: 60))

        if elapsed >= 7 * 86400 {
            return "⚠️ 만료 초과: \(days)일 \(hours)시간 \(minutes)분 \(seconds)초 경과"
        } else if elapsed >= 6 * 86400 {
            let remainHours = Int((7 * 86400 - elapsed) / 3600)
            return "경고: \(days)일 \(hours)시간 \(minutes)분 \(seconds)초 경과 (약 \(remainHours)시간 후 만료)"
        } else {
            let remainDays = 7 - days
            return "정상: \(days)일 \(hours)시간 \(minutes)분 \(seconds)초 경과 (\(remainDays)일 후 만료)"
        }
    }

    // MARK: - 캡쳐 주기 섹션

    private var intervalSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("캡쳐 주기", systemImage: "clock.fill")
                .font(.headline)

            let presets = [1, 2, 3, 4, 5, 10, 20, 30, 60, 0]
            let presetLabels = ["1분", "2분", "3분", "4분", "5분", "10분", "20분", "30분", "1시간", "직접 입력"]
            let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 5)

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(zip(presets, presetLabels)), id: \.0) { preset, label in
                    Toggle(isOn: Binding(
                        get: { settings.captureIntervalPreset == preset },
                        set: { if $0 { settings.captureIntervalPreset = preset } }
                    )) {
                        Text(label)
                            .frame(maxWidth: .infinity)
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                }
            }

            if settings.captureIntervalPreset == 0 {
                HStack {
                    Text("직접 입력:")
                    TextField("분", value: $settings.customIntervalMinutes, formatter: NumberFormatter())
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 60)
                    Text("분 (최소 1분)")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
            }
        }
    }

    // MARK: - 필터 섹션

    private var filterSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("운영 조건 필터", systemImage: "line.3.horizontal.decrease.circle.fill")
                .font(.headline)

            // 시간대 필터
            VStack(alignment: .leading, spacing: 8) {
                Toggle("시간대 제한 사용", isOn: $settings.useTimeFilter)

                if settings.useTimeFilter {
                    HStack {
                        Text("운영 시간:")
                            .foregroundColor(.secondary)

                        Picker("시작 시", selection: $settings.timeFilterStartHour) {
                            ForEach(0..<24, id: \.self) { Text("\($0)시") }
                        }
                        .frame(width: 70)

                        Picker("시작 분", selection: $settings.timeFilterStartMinute) {
                            ForEach([0, 10, 15, 20, 30, 40, 45, 50], id: \.self) { Text("\($0)분") }
                        }
                        .frame(width: 60)

                        Text("~")

                        Picker("종료 시", selection: $settings.timeFilterEndHour) {
                            ForEach(0..<24, id: \.self) { Text("\($0)시") }
                        }
                        .frame(width: 70)

                        Picker("종료 분", selection: $settings.timeFilterEndMinute) {
                            ForEach([0, 10, 15, 20, 30, 40, 45, 50], id: \.self) { Text("\($0)분") }
                        }
                        .frame(width: 60)
                    }
                }
            }

            // 요일 필터
            VStack(alignment: .leading, spacing: 8) {
                Toggle("요일 제한 사용", isOn: $settings.useDayFilter)

                if settings.useDayFilter {
                    HStack(spacing: 6) {
                        ForEach(Weekday.allCases) { day in
                            let isActive = settings.activeDays.contains(day)
                            Button(day.displayName) {
                                var days = settings.activeDays
                                if isActive { days.remove(day) } else { days.insert(day) }
                                settings.activeDays = days
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .foregroundColor(isActive ? .white : .primary)
                            .background(isActive ? Color.accentColor : Color.clear)
                            .cornerRadius(4)
                        }

                        Spacer()

                        Button("평일") { settings.activeDays = Weekday.weekdays }
                            .buttonStyle(.link).controlSize(.small)
                        Button("주말") { settings.activeDays = Weekday.weekends }
                            .buttonStyle(.link).controlSize(.small)
                        Button("전체") { settings.activeDays = Weekday.all }
                            .buttonStyle(.link).controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - macOS 권한 상태 섹션

    private var permissionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("macOS 권한 상태", systemImage: "lock.shield.fill")
                    .font(.headline)

                Spacer()

                Button("권한 설정 가이드") {
                    showPermissionGuide = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 12) {
                permissionStatusRow(
                    title: "화면 녹화",
                    isGranted: permissionStatus.screenCapture,
                    action: { PermissionService.shared.requestScreenCapturePermission() }
                )

                Divider()
                    .frame(height: 24)

                permissionStatusRow(
                    title: "손쉬운 사용",
                    isGranted: permissionStatus.accessibility,
                    action: { PermissionService.shared.requestAccessibilityPermission() }
                )
            }
            .padding(10)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(6)
        }
    }

    private func permissionStatusRow(
        title: String,
        isGranted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(isGranted ? .green : .orange)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.bold())
                Text(isGranted ? "허용됨" : "허용 필요")
                    .font(.caption2)
                    .foregroundColor(isGranted ? .green : .orange)
            }

            Spacer(minLength: 4)

            if !isGranted {
                Button("설정") {
                    action()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 시스템 섹션

    private var systemSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("시스템", systemImage: "gear")
                .font(.headline)

            Toggle("로그인 시 자동 시작", isOn: Binding(
                get: { settings.launchAtLogin },
                set: { coordinator.setLaunchAtLogin($0) }
            ))

            Toggle("캡쳐 전 모니터 잠자기 해제", isOn: $settings.wakeDisplayBeforeCapture)

            Toggle("전송 후 모니터 잠자기 복원", isOn: $settings.sleepDisplayAfterCapture)
                .disabled(!settings.wakeDisplayBeforeCapture)

            Divider()
                .padding(.vertical, 4)

            Toggle("연결 오류 배너 자동 클릭", isOn: $settings.autoClickErrorBanner)

            Text("캡쳐 시 \"Retrying Connection...\" 오류 배너가 감지되면 배너 중앙을 클릭하고 5초 뒤 다시 캡쳐해 전송합니다.")
                .font(.caption)
                .foregroundColor(.secondary)

            Toggle("알림 팝업(녹색·파란색) 자동 해제 후 캡쳐", isOn: $settings.dismissNotificationPopupsBeforeCapture)

            Text("캡쳐 시 Connected(파란색)·Order Completed(녹색) 팝업이 떠 있으면 1회 클릭 후 사라질 때까지 포인터를 움직인 뒤 캡쳐합니다.")
                .font(.caption)
                .foregroundColor(.secondary)

            if (settings.autoClickErrorBanner || settings.dismissNotificationPopupsBeforeCapture) && !permissionStatus.accessibility {
                HStack(spacing: 8) {
                    Label("자동 클릭·포인터 이동을 위해 손쉬운 사용 권한이 필요합니다.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.orange)

                    Spacer()

                    Button("가이드 보기") {
                        showPermissionGuide = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - 저장

    private func saveSettings() {
        if !tokenInput.isEmpty {
            _ = KeychainHelper.shared.saveToken(tokenInput)
        }
        coordinator.restartSchedule()
        coordinator.refreshTelegramBotPolling()

        withAnimation {
            showSavedConfirmation = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            withAnimation { showSavedConfirmation = false }
        }
    }
}
