import Foundation
import os.log

// MARK: - Telegram 원격 제어 서비스 (인라인 버튼 / 명령어 롱폴링)

actor TelegramBotPollingService {

    static let shared = TelegramBotPollingService()
    private init() {}

    private let logger = Logger(subsystem: "com.screenwatcher.app", category: "TelegramBot")
    private let lastUpdateIdKey = "telegramLastProcessedUpdateId"

    private var pollingTask: Task<Void, Never>?

    private var lastUpdateId: Int {
        get { UserDefaults.standard.integer(forKey: lastUpdateIdKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastUpdateIdKey) }
    }

    // MARK: - 시작 / 중지

    func startIfNeeded() {
        let settings = AppSettings.shared
        guard settings.variationalRemoteControlEnabled,
              settings.isTelegramConfigured else {
            stop()
            return
        }

        if pollingTask != nil { return }

        logger.info("Telegram 원격 제어 롱폴링 시작")
        pollingTask = Task { [weak self] in
            await self?.runPollingLoop()
        }
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        logger.info("Telegram 원격 제어 롱폴링 중지")
    }

    func refreshState() {
        let settings = AppSettings.shared
        if settings.variationalRemoteControlEnabled && settings.isTelegramConfigured {
            startIfNeeded()
        } else {
            stop()
        }
    }

    // MARK: - 롱폴링 루프

    private func runPollingLoop() async {
        // 최초 기동 시 기존에 쌓여있던 오래된 업데이트의 offset을 최신으로 동기화
        if lastUpdateId == 0 {
            if let pending = try? await TelegramService.shared.getUpdates(offset: nil, timeout: 0),
               let maxId = pending.map(\.updateId).max() {
                lastUpdateId = maxId
                logger.debug("초기 update_id 동기화: \(maxId)")
            }
        }

        while !Task.isCancelled {
            let settings = AppSettings.shared
            guard settings.variationalRemoteControlEnabled,
                  settings.isTelegramConfigured else {
                break
            }

            let nextOffset: Int? = lastUpdateId > 0 ? lastUpdateId + 1 : nil

            do {
                let updates = try await TelegramService.shared.getUpdates(offset: nextOffset, timeout: 20)
                for update in updates {
                    if update.updateId > lastUpdateId {
                        lastUpdateId = update.updateId
                    }
                    await handleUpdate(update, allowedChatId: settings.chatId)
                }
            } catch is CancellationError {
                break
            } catch let error as SendError {
                if case .networkError(let code) = error, code == 409 {
                    logger.warning("Telegram getUpdates 409 충돌 — 30초 후 재시도")
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                } else {
                    logger.debug("Telegram 폴링 일시 오류: \(error.errorDescription ?? "unknown")")
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                }
            } catch {
                logger.debug("Telegram 폴링 네트워크 오류: \(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }

        pollingTask = nil
    }

    // MARK: - 업데이트 처리

    private func handleUpdate(_ update: TelegramUpdate, allowedChatId: String) async {
        // 보안: 설정된 Chat ID에서 온 요청만 처리
        guard let chatId = update.chatId, chatId == allowedChatId else {
            return
        }

        // 1. 인라인 버튼 콜백 처리
        if let callbackId = update.callbackQueryId, let data = update.callbackData {
            await handleCallback(callbackId: callbackId, data: data)
            return
        }

        // 2. 텍스트 명령어 처리 (5분 이상 지난 오래된 메시지는 무시)
        if let rawText = update.messageText {
            if let msgDate = update.messageDate, Date().timeIntervalSince(msgDate) > 300 {
                return
            }
            await handleCommand(rawText)
        }
    }

    private func handleCallback(callbackId: String, data: String) async {
        switch data {
        case WalletAuthReminderService.callbackAuthDone:
            let now = Date()
            await WalletAuthReminderService.shared.markAuthenticated(at: now)
            let expireText = WalletAuthReminderService.formatExpirationDate(now)

            try? await TelegramService.shared.answerCallbackQuery(
                callbackQueryId: callbackId,
                text: "Variational 인증 완료로 기록되었습니다."
            )
            try? await TelegramService.shared.sendMessage(
                text: "✅ Variational 인증 완료로 기록되었습니다.\n• 다음 만료 예정: \(expireText)",
                silent: true
            )
            await notifyMenuUpdate()

        case WalletAuthReminderService.callbackSnooze1h:
            let until = await WalletAuthReminderService.shared.snooze(minutes: 60)
            let untilText = WalletAuthReminderService.formatTimeOnly(until)

            try? await TelegramService.shared.answerCallbackQuery(
                callbackQueryId: callbackId,
                text: "\(untilText)까지 알림을 일시 중지합니다."
            )
            try? await TelegramService.shared.sendMessage(
                text: "⏰ Variational 재인증 알림을 1시간 일시 중지했습니다. (\(untilText)까지)",
                silent: true
            )
            await notifyMenuUpdate()

        default:
            try? await TelegramService.shared.answerCallbackQuery(
                callbackQueryId: callbackId,
                text: nil
            )
        }
    }

    private func handleCommand(_ rawText: String) async {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return }

        // "/auth@my_bot" 형태도 지원
        let firstToken = trimmed.split(separator: " ").first.map(String.init) ?? trimmed
        let command = firstToken.split(separator: "@").first.map { String($0).lowercased() } ?? ""

        switch command {
        case "/auth":
            let now = Date()
            await WalletAuthReminderService.shared.markAuthenticated(at: now)
            let expireText = WalletAuthReminderService.formatExpirationDate(now)
            try? await TelegramService.shared.sendMessage(
                text: "✅ Variational 인증 완료로 기록되었습니다.\n• 다음 만료 예정: \(expireText)",
                silent: true
            )
            await notifyMenuUpdate()

        case "/status":
            let statusText = await WalletAuthReminderService.shared.detailedStatusMessage()
            try? await TelegramService.shared.sendMessage(text: statusText, silent: true)

        case "/snooze":
            let until = await WalletAuthReminderService.shared.snooze(minutes: 60)
            let untilText = WalletAuthReminderService.formatTimeOnly(until)
            try? await TelegramService.shared.sendMessage(
                text: "⏰ Variational 재인증 알림을 1시간 일시 중지했습니다. (\(untilText)까지)",
                silent: true
            )
            await notifyMenuUpdate()

        default:
            break
        }
    }

    @MainActor
    private func notifyMenuUpdate() {
        NotificationCenter.default.post(name: .init("com.screenwatcher.updateMenu"), object: nil)
    }
}
