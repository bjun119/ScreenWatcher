import Foundation
import os.log

// MARK: - Variational 재인증 알림 서비스

actor WalletAuthReminderService {

    static let shared = WalletAuthReminderService()
    private init() {}

    static let authDurationSeconds: TimeInterval = 7 * 86400
    static let callbackAuthDone = "variational_auth_done"
    static let callbackSnooze1h = "variational_snooze_1h"

    private let logger = Logger(subsystem: "com.screenwatcher.app", category: "WalletReminder")
    private let ocrAlertCooldownSeconds: TimeInterval = 30 * 60

    // MARK: - 단계 정의

    enum ReminderStage {
        /// 아직 알림 불필요 (6일 미만)
        case safe
        /// 1단계: 6일 ~ 6일12h — 12시간 간격
        case stage1(elapsed: TimeInterval)
        /// 2단계: 6일12h ~ 6일21h — 3시간 간격
        case stage2(elapsed: TimeInterval)
        /// 3단계: 6일21h ~ 7일 — 1시간 간격 (긴급)
        case stage3(elapsed: TimeInterval)
        /// 4단계: 7일 초과 — 30분 간격 (긴급)
        case expired(elapsed: TimeInterval)

        var rank: Int {
            switch self {
            case .safe:    return 0
            case .stage1:  return 1
            case .stage2:  return 2
            case .stage3:  return 3
            case .expired: return 4
            }
        }

        var isUrgent: Bool {
            switch self {
            case .stage3, .expired: return true
            default: return false
            }
        }

        var notifyInterval: TimeInterval {
            switch self {
            case .safe:    return .infinity
            case .stage1:  return 12 * 3600
            case .stage2:  return 3 * 3600
            case .stage3:  return 1 * 3600
            case .expired: return 30 * 60
            }
        }

        func message(expirationText: String?) -> String {
            let expireSuffix = expirationText.map { "\n만료 예정: \($0)" } ?? ""
            switch self {
            case .safe:
                return ""
            case .stage1(let elapsed):
                let remaining = max(0, authDurationSeconds - elapsed)
                let hours = Int(remaining / 3600)
                return "⚠️ [Variational 재인증] \(elapsedDescription(elapsed)) 경과 — 약 \(hours)시간 후 만료\(expireSuffix)"
            case .stage2(let elapsed):
                let remaining = max(0, authDurationSeconds - elapsed)
                let hours = Int(remaining / 3600)
                return "⚠️⚠️ [Variational 재인증] \(elapsedDescription(elapsed)) 경과 — \(hours)시간 후 만료\(expireSuffix)"
            case .stage3(let elapsed):
                let remaining = max(0, authDurationSeconds - elapsed)
                let minutes = max(1, Int(remaining / 60))
                return "🚨 [Variational 재인증 긴급] \(elapsedDescription(elapsed)) 경과 — \(minutes)분 후 만료\(expireSuffix)"
            case .expired(let elapsed):
                let over = overExpirationDescription(elapsed - authDurationSeconds)
                return "🚨🚨 [Variational 재인증 만료 초과] 만료 후 \(over) 경과\(expireSuffix)"
            }
        }

        var isActive: Bool {
            if case .safe = self { return false }
            return true
        }
    }

    // MARK: - 상태 계산

    func currentStage(now: Date = Date()) -> ReminderStage {
        guard let lastAuth = lastAuthDate else { return .safe }
        let elapsed = now.timeIntervalSince(lastAuth)

        let day6    = 6 * 86400.0
        let day6h12 = (6 * 24 + 12) * 3600.0
        let day6h21 = (6 * 24 + 21) * 3600.0
        let day7    = Self.authDurationSeconds

        switch elapsed {
        case ..<day6:           return .safe
        case day6..<day6h12:    return .stage1(elapsed: elapsed)
        case day6h12..<day6h21: return .stage2(elapsed: elapsed)
        case day6h21..<day7:    return .stage3(elapsed: elapsed)
        default:                return .expired(elapsed: elapsed)
        }
    }

    // MARK: - 알림 전송 판단 (단계 격상 즉시 발송 + 야간 방해금지 + 스누즈)

    func checkAndNotify(now: Date = Date()) async {
        let settings = AppSettings.shared
        guard settings.variationalReminderEnabled else { return }

        let stage = currentStage(now: now)
        guard stage.isActive else { return }

        // 스누즈(일시 중지) 확인
        if let snoozeDate = snoozeUntil, now < snoozeDate {
            return
        }

        // 야간 방해금지 시간대 확인 (긴급 단계 예외 지원)
        if settings.isInVariationalQuietHours(now: now) {
            if !(stage.isUrgent && settings.variationalBypassQuietOnUrgent) {
                logger.debug("야간 방해금지 시간대 — Variational 알림 보류 (stage=\(stage.rank))")
                return
            }
        }

        // 단계가 격상된 경우 이전 알림 간격과 무관하게 즉시 발송
        let escalated = stage.rank > lastNotifiedStageRank
        if !escalated,
           let lastNotified = lastNotifiedDate,
           now.timeIntervalSince(lastNotified) < stage.notifyInterval {
            return
        }

        let expireText = lastAuthDate.map { Self.formatExpirationDate($0) }
        let message = stage.message(expirationText: expireText)
        let buttons = buildReminderInlineButtons()

        logger.info("Variational 재인증 알림 전송 (stage=\(stage.rank), escalated=\(escalated))")

        do {
            let silent = !settings.variationalNotificationSound
            try await TelegramService.shared.sendMessage(
                text: message,
                silent: silent,
                inlineButtons: buttons
            )
            lastNotifiedDate = now
            lastNotifiedStageRank = stage.rank
        } catch {
            logger.error("알림 전송 실패: \(error.localizedDescription)")
        }
    }

    // MARK: - OCR 세션 만료 감지 긴급 알림 (30분 쿨다운)

    func notifySessionExpiredDetected(matchedText: String, now: Date = Date()) async {
        let settings = AppSettings.shared
        guard settings.variationalReminderEnabled, settings.detectSessionExpiredOnCapture else { return }

        if let lastOcrAlert = lastOcrAlertDate,
           now.timeIntervalSince(lastOcrAlert) < ocrAlertCooldownSeconds {
            return
        }

        let message = "🚨 [Variational 세션 만료 감지]\n감지 문구: \"\(matchedText)\""
        let buttons = buildReminderInlineButtons()

        do {
            let silent = !settings.variationalNotificationSound
            try await TelegramService.shared.sendMessage(
                text: message,
                silent: silent,
                inlineButtons: buttons
            )
            lastOcrAlertDate = now
            logger.info("OCR 세션 만료 긴급 알림 전송 완료")
        } catch {
            logger.error("OCR 세션 만료 알림 전송 실패: \(error.localizedDescription)")
        }
    }

    // MARK: - 주기 캡쳐 사진 캡션용 만료 경고 문구

    func expiredCaptionWarning(now: Date = Date()) -> String? {
        guard AppSettings.shared.variationalReminderEnabled else { return nil }
        guard case .expired(let elapsed) = currentStage(now: now) else { return nil }
        let over = overExpirationDescription(elapsed - Self.authDurationSeconds)
        return "🚨 Variational 지갑 인증 만료 초과 (\(over) 경과)"
    }

    // MARK: - 인증 완료 / 시각 수정 / 초기화 / 스누즈

    func markAuthenticated(at date: Date = Date()) {
        lastAuthDate = date
        lastNotifiedDate = nil
        lastNotifiedStageRank = 0
        snoozeUntil = nil
        lastOcrAlertDate = nil
        logger.info("Variational 인증 시각 기록: \(date)")
    }

    func resetAuthentication() {
        lastAuthDate = nil
        lastNotifiedDate = nil
        lastNotifiedStageRank = 0
        snoozeUntil = nil
        lastOcrAlertDate = nil
        logger.info("Variational 인증 기록 초기화")
    }

    @discardableResult
    func snooze(minutes: Int, from now: Date = Date()) -> Date {
        let until = now.addingTimeInterval(TimeInterval(max(1, minutes) * 60))
        snoozeUntil = until
        logger.info("Variational 알림 스누즈 설정: \(until)")
        return until
    }

    func clearSnooze() {
        snoozeUntil = nil
        logger.info("Variational 알림 스누즈 해제")
    }

    // MARK: - 텔레그램 /status 명령어용 상세 상태 텍스트

    func detailedStatusMessage(now: Date = Date()) -> String {
        let settings = AppSettings.shared
        guard settings.variationalReminderEnabled else {
            return "ℹ️ Variational 재인증 알림이 비활성화되어 있습니다."
        }
        guard let lastAuth = lastAuthDate else {
            return "ℹ️ Variational 인증 기록이 없습니다.\n/auth 명령으로 인증 시각을 등록할 수 있습니다."
        }

        let elapsed = max(0, now.timeIntervalSince(lastAuth))
        let expireStr = Self.formatExpirationDate(lastAuth)
        var lines: [String] = []

        switch currentStage(now: now) {
        case .safe:
            let remain = Self.authDurationSeconds - elapsed
            lines.append("✅ Variational 지갑 인증 정상")
            lines.append("• 경과: \(elapsedDescription(elapsed))")
            lines.append("• 남은 시간: 약 \(remainingDescription(remain))")
        case .stage1, .stage2, .stage3:
            let remain = max(0, Self.authDurationSeconds - elapsed)
            lines.append("⚠️ Variational 지갑 인증 만료 임박")
            lines.append("• 경과: \(elapsedDescription(elapsed))")
            lines.append("• 남은 시간: 약 \(remainingDescription(remain))")
        case .expired:
            let over = overExpirationDescription(elapsed - Self.authDurationSeconds)
            lines.append("🚨 Variational 지갑 인증 만료 초과")
            lines.append("• 만료 후 \(over) 경과")
        }

        lines.append("• 만료 예정: \(expireStr)")

        if let snoozeDate = snoozeUntil, now < snoozeDate {
            lines.append("• 알림 일시 중지: \(Self.formatTimeOnly(snoozeDate))까지")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - UserDefaults 영속화

    private let authDateKey          = "variationalLastAuthDate"
    private let notifiedDateKey      = "variationalLastNotifiedDate"
    private let notifiedStageRankKey = "variationalLastNotifiedStageRank"
    private let snoozeUntilKey       = "variationalSnoozeUntil"
    private let ocrAlertDateKey      = "variationalLastOcrAlertDate"

    var lastAuthDate: Date? {
        get { UserDefaults.standard.object(forKey: authDateKey) as? Date }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: authDateKey)
            } else {
                UserDefaults.standard.removeObject(forKey: authDateKey)
            }
        }
    }

    var lastNotifiedDate: Date? {
        get { UserDefaults.standard.object(forKey: notifiedDateKey) as? Date }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: notifiedDateKey)
            } else {
                UserDefaults.standard.removeObject(forKey: notifiedDateKey)
            }
        }
    }

    var lastNotifiedStageRank: Int {
        get { UserDefaults.standard.integer(forKey: notifiedStageRankKey) }
        set { UserDefaults.standard.set(newValue, forKey: notifiedStageRankKey) }
    }

    var snoozeUntil: Date? {
        get { UserDefaults.standard.object(forKey: snoozeUntilKey) as? Date }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: snoozeUntilKey)
            } else {
                UserDefaults.standard.removeObject(forKey: snoozeUntilKey)
            }
        }
    }

    var lastOcrAlertDate: Date? {
        get { UserDefaults.standard.object(forKey: ocrAlertDateKey) as? Date }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: ocrAlertDateKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ocrAlertDateKey)
            }
        }
    }

    // MARK: - 포맷팅 헬퍼 (UI 공용)

    static func expirationDate(from authDate: Date) -> Date {
        authDate.addingTimeInterval(authDurationSeconds)
    }

    static func formatExpirationDate(_ authDate: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "M/d(E) HH:mm"
        return formatter.string(from: expirationDate(from: authDate))
    }

    static func formatTimeOnly(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private func buildReminderInlineButtons() -> [[TelegramInlineButton]]? {
        guard AppSettings.shared.variationalRemoteControlEnabled else { return nil }
        return [[
            TelegramInlineButton(text: "✅ 인증 완료", callbackData: Self.callbackAuthDone),
            TelegramInlineButton(text: "⏰ 1시간 뒤 알림", callbackData: Self.callbackSnooze1h)
        ]]
    }
}

// MARK: - Private Helper

private func elapsedDescription(_ elapsed: TimeInterval) -> String {
    let clamped = max(0, elapsed)
    let totalHours = Int(clamped / 3600)
    let days = totalHours / 24
    let hours = totalHours % 24
    if days == 0 {
        let mins = Int((clamped.truncatingRemainder(dividingBy: 3600)) / 60)
        return hours == 0 ? "\(mins)분" : "\(hours)시간 \(mins)분"
    }
    if hours == 0 { return "\(days)일" }
    return "\(days)일 \(hours)시간"
}

private func remainingDescription(_ remaining: TimeInterval) -> String {
    let clamped = max(0, remaining)
    let totalMinutes = Int(clamped / 60)
    let days = totalMinutes / 1440
    let hours = (totalMinutes % 1440) / 60
    let minutes = totalMinutes % 60

    if days > 0 {
        return hours > 0 ? "\(days)일 \(hours)시간" : "\(days)일"
    } else if hours > 0 {
        return minutes > 0 ? "\(hours)시간 \(minutes)분" : "\(hours)시간"
    } else {
        return "\(max(1, minutes))분"
    }
}

private func overExpirationDescription(_ overSeconds: TimeInterval) -> String {
    let totalMinutes = max(1, Int(overSeconds / 60))
    let hours = totalMinutes / 60
    let minutes = totalMinutes % 60
    if hours > 0 {
        return minutes > 0 ? "\(hours)시간 \(minutes)분" : "\(hours)시간"
    }
    return "\(totalMinutes)분"
}
