import Foundation
import os.log

// MARK: - 스케줄 서비스 (타이머 + 조건 판단)

@MainActor
final class ScheduleService: ObservableObject {

    static let shared = ScheduleService()
    private init() {}

    private let logger = Logger(subsystem: "com.screenwatcher.app", category: "Schedule")
    private var timer: Timer?

    // MARK: - 타이머 시작 (컴퓨터 시간 00초 기준 정렬)

    func start(coordinator: AppCoordinator) {
        stop()
        let intervalMinutes = AppSettings.shared.effectiveIntervalMinutes
        logger.info("스케줄 시작: \(intervalMinutes)분 간격 (00초 기준 정렬)")
        scheduleNext(coordinator: coordinator, after: Date())
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        logger.info("스케줄 중지")
    }

    func restart(coordinator: AppCoordinator) {
        start(coordinator: coordinator)
    }

    // MARK: - 다음 00초 기준 발동 시각 계산 및 단발성 타이머 예약

    private func scheduleNext(coordinator: AppCoordinator, after referenceDate: Date) {
        timer?.invalidate()
        timer = nil

        let intervalMinutes = AppSettings.shared.effectiveIntervalMinutes
        let fireDate = nextAlignedFireDate(after: referenceDate, intervalMinutes: intervalMinutes)

        logger.debug("다음 캡쳐 예정 시각: \(fireDate.formatted(date: .omitted, time: .standard))")

        let nextTimer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self, weak coordinator] _ in
            Task { @MainActor [weak self, weak coordinator] in
                guard let self, let coordinator else { return }

                // 시스템 타이머가 목표 00초보다 몇 ms 일찍 깨어난 경우 00초 도달까지 미세 대기
                let remaining = fireDate.timeIntervalSinceNow
                if remaining > 0 && remaining < 1.0 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }

                // 다음 00초 회차를 현재 시각(+1초 버퍼) 기준으로 재예약 (드리프트 방지)
                if AppSettings.shared.isEnabled {
                    let nextRef = max(Date(), fireDate).addingTimeInterval(1.0)
                    self.scheduleNext(coordinator: coordinator, after: nextRef)
                }

                await coordinator.triggerCapture()
            }
        }
        nextTimer.tolerance = 0
        RunLoop.main.add(nextTimer, forMode: .common)
        self.timer = nextTimer
    }

    /// 자정(00:00:00) 기준 intervalMinutes 배수의 다음 정각 00초 시각 계산
    func nextAlignedFireDate(after referenceDate: Date, intervalMinutes: Int) -> Date {
        let cal = Calendar.current
        let interval = max(1, intervalMinutes)
        let startOfDay = cal.startOfDay(for: referenceDate)
        let comps = cal.dateComponents([.hour, .minute], from: referenceDate)
        let minutesSinceMidnight = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        let nextBucketMinutes = ((minutesSinceMidnight / interval) + 1) * interval

        return cal.date(byAdding: .minute, value: nextBucketMinutes, to: startOfDay)
            ?? referenceDate.addingTimeInterval(TimeInterval(interval * 60))
    }

    // MARK: - 조건 판단

    func shouldCapture(now: Date = Date()) -> SkipReason? {
        let settings = AppSettings.shared
        guard settings.isEnabled else { return .disabled }
        guard settings.isWithinOperatingHours(now: now) else { return .outsideTimeRange }
        guard settings.isActiveDay(now: now) else { return .inactiveDay }
        return nil
    }
}
