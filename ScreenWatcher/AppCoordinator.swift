import Foundation
import SwiftUI
import ServiceManagement
import os.log

// MARK: - 앱 전체 오케스트레이터

@MainActor
final class AppCoordinator: ObservableObject {

    static let shared = AppCoordinator()
    private init() {}

    private let logger = Logger(subsystem: "com.screenwatcher.app", category: "Coordinator")

    private var reminderTimer: Timer?
    private var sendingStartedAt: Date?
    private var activeSendTask: Task<Void, Never>?
    private let maxSendDurationSeconds: TimeInterval = 90

    // MARK: - 발행 속성 (메뉴바 UI 업데이트용)

    @Published var isEnabled: Bool = false {
        didSet {
            AppSettings.shared.isEnabled = isEnabled
            isEnabled ? startSchedule() : stopSchedule()
            updateMenuBarIcon()
        }
    }

    @Published var lastResult: SendResult? = nil
    @Published var isSending: Bool = false
    @Published var isTestingConnection: Bool = false
    @Published var connectionTestMessage: String? = nil

    // MARK: - 초기화

    func setup() {
        isEnabled = AppSettings.shared.isEnabled
        if isEnabled { startSchedule() }
        startReminderTimer()
        refreshTelegramBotPolling()
    }

    // MARK: - Variational 재인증 알림 타이머 (1분 주기 정밀 점검)

    private func startReminderTimer() {
        reminderTimer?.invalidate()
        reminderTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await WalletAuthReminderService.shared.checkAndNotify()
                self?.updateMenuBarIcon()
            }
        }
        RunLoop.main.add(reminderTimer!, forMode: .common)
        // 앱 시작 직후 1회 즉시 점검
        Task {
            await WalletAuthReminderService.shared.checkAndNotify()
            updateMenuBarIcon()
        }
    }

    func markVariationalAuthenticated(at date: Date = Date()) {
        Task {
            await WalletAuthReminderService.shared.markAuthenticated(at: date)
            updateMenuBarIcon()
        }
    }

    func resetVariationalAuthentication() {
        Task {
            await WalletAuthReminderService.shared.resetAuthentication()
            updateMenuBarIcon()
        }
    }

    func clearVariationalSnooze() {
        Task {
            await WalletAuthReminderService.shared.clearSnooze()
            updateMenuBarIcon()
        }
    }

    func refreshTelegramBotPolling() {
        Task {
            await TelegramBotPollingService.shared.refreshState()
        }
    }

    // MARK: - 스케줄 제어

    private func startSchedule() {
        ScheduleService.shared.start(coordinator: self)
    }

    private func stopSchedule() {
        ScheduleService.shared.stop()
    }

    func restartSchedule() {
        guard isEnabled else { return }
        ScheduleService.shared.restart(coordinator: self)
    }

    // MARK: - 캡쳐 + 전송 (스케줄러에서 호출)

    func triggerCapture() async {
        if let skipReason = ScheduleService.shared.shouldCapture() {
            logger.debug("캡쳐 스킵: \(skipReason.description)")
            lastResult = .skipped(reason: skipReason, at: Date())
            return
        }
        await performCaptureSend()
    }

    // MARK: - 즉시 전송

    func sendNow() {
        Task {
            await performCaptureSend()
        }
    }

    // MARK: - 캡쳐 + 전송 핵심 로직 (90초 Watchdog으로 영구 멈춤 방지)

    private func performCaptureSend() async {
        if isSending {
            if let startedAt = sendingStartedAt,
               Date().timeIntervalSince(startedAt) >= maxSendDurationSeconds {
                logger.error("이전 전송 작업이 \(Int(self.maxSendDurationSeconds))초 이상 응답 없음 — 강제 복구 후 재시작")
                activeSendTask?.cancel()
                activeSendTask = nil
                isSending = false
                sendingStartedAt = nil
            } else {
                return
            }
        }

        let runID = UUID()
        isSending = true
        sendingStartedAt = Date()
        updateMenuBarIcon()

        let workTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeCaptureAndSendPipeline()
        }
        activeSendTask = workTask

        // 90초 Watchdog: 어떤 내부 API가 영구 행에 빠져도 isSending 상태를 반드시 복구
        let watchdogTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.maxSendDurationSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self.isSending, self.activeSendTask == workTask {
                self.logger.error("캡쳐/전송 Watchdog 타임아웃 (\(Int(self.maxSendDurationSeconds))초, id=\(runID.uuidString)) — 강제 복구")
                workTask.cancel()
                self.activeSendTask = nil
                self.isSending = false
                self.sendingStartedAt = nil
                self.lastResult = .failure(
                    error: .captureFailure(underlying: NSError(
                        domain: "com.screenwatcher.watchdog",
                        code: -1001,
                        userInfo: [NSLocalizedDescriptionKey: "캡쳐/전송 시간 초과(90초)로 자동 복구됨"]
                    )),
                    at: Date()
                )
                self.updateMenuBarIcon()
            }
        }

        await workTask.value
        watchdogTask.cancel()

        if activeSendTask == workTask {
            activeSendTask = nil
            isSending = false
            sendingStartedAt = nil
            updateMenuBarIcon()
        }
    }

    private func executeCaptureAndSendPipeline() async {

        do {
            let captured = try await CaptureService.shared.captureMainDisplayWithMetadata()
            var latestImage = captured.cgImage
            var latestBounds = captured.displayBounds
            var imageDataToSend = captured.jpegData
            var captionNotes: [String] = []

            let settings = AppSettings.shared
            let shouldDetectBanner = settings.autoClickErrorBanner
            let shouldDismissPopups = settings.dismissNotificationPopupsBeforeCapture
            let shouldDetectSession = settings.variationalReminderEnabled && settings.detectSessionExpiredOnCapture

            if shouldDetectBanner || shouldDismissPopups || shouldDetectSession {
                let analysis = await ErrorBannerService.shared.analyzeScreen(
                    in: latestImage,
                    detectErrorBanner: shouldDetectBanner,
                    detectNotificationPopups: shouldDismissPopups,
                    detectSessionExpired: shouldDetectSession
                )

                var popupsToDismiss = analysis.notificationPopups

                // 1) 빨간색 연결 오류 배너 감지 → 배너 중앙 클릭 → 5초 대기 후 재캡쳐
                if let detection = analysis.errorBanner {
                    logger.info("연결 오류 배너 감지: \(detection.matchedTexts.joined(separator: " | "))")

                    if ErrorBannerService.shared.hasAccessibilityPermission() {
                        let clicked = await ErrorBannerService.shared.click(
                            normalizedPoint: detection.normalizedCenter,
                            in: latestBounds
                        )
                        if clicked {
                            logger.info("배너 중앙 클릭 완료 — 커서를 배너 위쪽으로 이동 후 5초 대기")
                            // 빨간 배너 자리에 새로 뜰 파란색 Connected 배너 위에 커서가 호버되지 않도록
                            // 같은 브라우저 창 내부(배너 바로 위쪽)로 커서를 즉시 빼둠
                            let safeY = min(0.88, detection.normalizedCenter.y + 0.14)
                            let safeX = min(max(0.08, detection.normalizedCenter.x), 0.92)
                            let awayPoint = ErrorBannerService.shared.screenPoint(
                                for: CGPoint(x: safeX, y: safeY),
                                in: latestBounds
                            )
                            ErrorBannerService.shared.movePointer(to: awayPoint)

                            try? await Task.sleep(nanoseconds: 5_000_000_000)
                            let recaptured = try await CaptureService.shared.captureMainDisplayWithMetadata()
                            latestImage = recaptured.cgImage
                            latestBounds = recaptured.displayBounds
                            imageDataToSend = recaptured.jpegData
                            captionNotes.append("🔄 연결 오류 배너 감지 → 자동 클릭 후 재캡쳐")

                            // 재캡쳐 직후 새로 뜬 파란색/녹색 알림 팝업 확인
                            // (빨간 배너 소멸 후 1~3초 늦게 파란 배너가 뜨는 경우도 포착)
                            if shouldDismissPopups {
                                popupsToDismiss = await ErrorBannerService.shared.detectNotificationPopups(in: latestImage)
                                if popupsToDismiss.isEmpty {
                                    for retry in 1...2 {
                                        try? await Task.sleep(nanoseconds: 1_500_000_000)  // 1.5초 대기
                                        let followUp = try await CaptureService.shared.captureMainDisplayImageOnly()
                                        latestImage = followUp.cgImage
                                        latestBounds = followUp.displayBounds
                                        let found = await ErrorBannerService.shared.detectNotificationPopups(in: latestImage)
                                        if !found.isEmpty {
                                            logger.info("빨간 배너 복구 후 지연 출현한 알림 팝업 감지 (\(retry)차 재확인)")
                                            popupsToDismiss = found
                                            break
                                        }
                                    }
                                    // 지연 확인 중 팝업이 없었더라도 가장 최신 화면으로 전송
                                    if popupsToDismiss.isEmpty {
                                        imageDataToSend = try await CaptureService.shared.encodeToJPEG(latestImage)
                                    }
                                }
                            }
                        }
                    } else {
                        logger.warning("손쉬운 사용 권한이 없어 오류 배너 자동 클릭을 건너뜁니다.")
                        captionNotes.append("⚠️ 연결 오류 배너 감지 (손쉬운 사용 권한 필요)")
                    }
                }

                // 2) 녹색/파란색 알림 팝업 감지 → 1회 클릭 후 없어질 때까지 포인터 이동 → 최종 캡쳐
                if shouldDismissPopups && !popupsToDismiss.isEmpty {
                    if let finalJPEG = try? await dismissNotificationPopupsAndRecapture(
                        initialPopups: popupsToDismiss,
                        displayBounds: latestBounds
                    ) {
                        imageDataToSend = finalJPEG
                    }
                }

                // 3) OCR로 실제 세션 만료 / 지갑 재연결 문구 감지
                if let sessionExpired = analysis.sessionExpired {
                    captionNotes.append("🚨 화면에서 지갑 세션 만료 감지")
                    await WalletAuthReminderService.shared.notifySessionExpiredDetected(
                        matchedText: sessionExpired.matchedText
                    )
                }
            }

            // 4) Variational 지갑 인증 만료 초과 시 주기 캡쳐 메시지에 경고 문구 추가
            if let expiredWarning = await WalletAuthReminderService.shared.expiredCaptionWarning() {
                captionNotes.append(expiredWarning)
            }

            let combinedCaption = captionNotes.isEmpty ? nil : captionNotes.joined(separator: "\n")
            try await TelegramService.shared.sendPhoto(imageDataToSend, captionNote: combinedCaption)
            lastResult = .success(sentAt: Date())
            logger.info("전송 성공")
        } catch let error as SendError {
            lastResult = .failure(error: error, at: Date())
            logger.error("전송 실패: \(error.errorDescription ?? "unknown")")

            if case .capturePermissionDenied = error {
                CaptureService.shared.openScreenCapturePreferences()
            }
        } catch {
            lastResult = .failure(error: .captureFailure(underlying: error), at: Date())
        }

        // 전송 완료 후 디스플레이 잠자기 복원 (설정에서 활성화된 경우만)
        if AppSettings.shared.sleepDisplayAfterCapture {
            await CaptureService.shared.sleepDisplayIfWoken()
        }

        updateMenuBarIcon()
    }

    // MARK: - 녹색/파란색 알림 팝업 1회 클릭 후 소멸까지 포인터 이동 + 재캡쳐

    private func dismissNotificationPopupsAndRecapture(
        initialPopups: [NotificationPopupDetection],
        displayBounds: CGRect
    ) async throws -> Data? {
        guard let firstPopup = initialPopups.first else { return nil }
        guard ErrorBannerService.shared.hasAccessibilityPermission() else {
            logger.warning("손쉬운 사용 권한이 없어 알림 팝업 자동 해제를 건너뜁니다.")
            return nil
        }

        let kinds = initialPopups.map(\.kind.rawValue).joined(separator: ",")
        logger.info("알림 팝업 감지 (\(initialPopups.count)개: \(kinds)) — 1회 클릭 후 사라질 때까지 포인터 이동")

        let clicked = await ErrorBannerService.shared.click(
            normalizedPoint: firstPopup.normalizedCenter,
            in: displayBounds
        )
        guard clicked else { return nil }

        // 팝업 바깥의 안전한 기준점으로 포인터 이동
        let anchor = ErrorBannerService.shared.safeOutsideAnchorPoint(
            avoiding: initialPopups,
            in: displayBounds
        )
        let offsets: [CGPoint] = [
            CGPoint(x: 45, y: 0),
            CGPoint(x: 0, y: 30),
            CGPoint(x: -45, y: 0),
            CGPoint(x: 0, y: -30)
        ]

        let deadline = Date().addingTimeInterval(20)
        var latestCGImage: CGImage?

        while Date() < deadline {
            // 1.2초 동안 팝업 바깥 영역에서 포인터를 부드럽게 4회 이동
            for offset in offsets {
                let target = CGPoint(
                    x: min(max(displayBounds.minX + 10, anchor.x + offset.x), displayBounds.maxX - 10),
                    y: min(max(displayBounds.minY + 10, anchor.y + offset.y), displayBounds.maxY - 10)
                )
                ErrorBannerService.shared.movePointer(to: target)
                try? await Task.sleep(nanoseconds: 300_000_000)  // 0.3초
            }

            let check = try await CaptureService.shared.captureMainDisplayImageOnly()
            latestCGImage = check.cgImage
            let remaining = await ErrorBannerService.shared.detectNotificationPopups(in: check.cgImage)

            if remaining.isEmpty {
                logger.info("녹색/파란색 알림 팝업 소멸 확인 — 최종 화면 캡쳐")
                try? await Task.sleep(nanoseconds: 300_000_000)  // 페이드아웃 마무리 0.3초
                let finalShot = try await CaptureService.shared.captureMainDisplayImageOnly()
                return try await CaptureService.shared.encodeToJPEG(finalShot.cgImage)
            }
        }

        logger.warning("알림 팝업 소멸 대기 타임아웃(20초) — 현재 화면으로 캡쳐 진행")
        if let cgImage = latestCGImage {
            return try await CaptureService.shared.encodeToJPEG(cgImage)
        }
        return nil
    }

    // MARK: - 연결 테스트

    func testConnection(token: String) async {
        isTestingConnection = true
        connectionTestMessage = nil
        defer { isTestingConnection = false }

        do {
            let botName = try await TelegramService.shared.testConnection(token: token)
            connectionTestMessage = "연결 성공: \(botName)"
            _ = KeychainHelper.shared.saveToken(token)
        } catch let error as SendError {
            connectionTestMessage = "실패: \(error.errorDescription ?? "오류")"
        } catch {
            connectionTestMessage = "실패: \(error.localizedDescription)"
        }
    }

    // MARK: - LaunchAtLogin

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            AppSettings.shared.launchAtLogin = enabled
        } catch {
            logger.error("LaunchAtLogin 설정 실패: \(error.localizedDescription)")
        }
    }

    // MARK: - 상태 문자열 (메뉴 표시용)

    var statusSummary: String {
        if isSending { return "전송 중..." }
        switch lastResult {
        case .success(let date):
            return "마지막 전송: \(timeString(date))"
        case .failure(let error, let date):
            return "실패 (\(timeString(date))): \(error.errorDescription ?? "")"
        case .skipped(let reason, _):
            return "스킵: \(reason.description)"
        case nil:
            return isEnabled ? "대기 중" : "비활성화"
        }
    }

    private func timeString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    // MARK: - 메뉴바 아이콘 업데이트 (AppDelegate에서 관찰)

    @Published var menuBarIconNeedsUpdate: Bool = false

    private func updateMenuBarIcon() {
        menuBarIconNeedsUpdate.toggle()
    }
}
