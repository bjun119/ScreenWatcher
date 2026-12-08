import AppKit
import SwiftUI

// MARK: - 앱 델리게이트 (메뉴바 아이콘 + NSMenu 관리)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem?
    private var settingsWindowController: NSWindowController?
    private var permissionGuideWindowController: NSWindowController?
    private var coordinatorObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Dock 아이콘 숨김 (Info.plist LSUIElement=true와 이중 보장)
        NSApp.setActivationPolicy(.accessory)

        setupStatusItem()
        AppCoordinator.shared.setup()

        // AppCoordinator 상태 변경 시 메뉴 갱신
        coordinatorObserver = NotificationCenter.default.addObserver(
            forName: .init("com.screenwatcher.updateMenu"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateMenu()
            }
        }

        // @Published 변경 감지
        Task { @MainActor in
            for await _ in AppCoordinator.shared.$menuBarIconNeedsUpdate.values {
                updateMenu()
            }
        }
    }

    // MARK: - StatusItem 초기화

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateMenu()
    }

    // MARK: - NSMenuDelegate

    nonisolated func menuWillOpen(_ menu: NSMenu) {
        Task { @MainActor in
            self.updateMenu()
        }
    }

    // MARK: - 메뉴 갱신

    @MainActor
    func updateMenu() {
        guard let button = statusItem?.button else { return }
        let coordinator = AppCoordinator.shared

        // 아이콘 설정
        let imageName: String
        if coordinator.isSending {
            imageName = "arrow.up.circle.fill"
        } else if coordinator.isEnabled {
            imageName = "camera.fill"
        } else {
            imageName = "camera"
        }
        button.image = NSImage(systemSymbolName: imageName, accessibilityDescription: "ScreenWatcher")
        button.image?.isTemplate = true
        button.title = isVariationalExpired() ? " ⚠️" : ""

        // 메뉴 구성
        let menu = NSMenu()
        menu.delegate = self

        // 상태 표시 (비활성 항목)
        let statusItem = NSMenuItem(title: coordinator.statusSummary, action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)

        menu.addItem(.separator())

        // 활성화
        let enableItem = NSMenuItem(title: "활성화", action: #selector(enableCapture), keyEquivalent: "e")
        enableItem.target = self
        enableItem.state = coordinator.isEnabled ? .on : .off
        menu.addItem(enableItem)

        // 비활성화
        let disableItem = NSMenuItem(title: "비활성화", action: #selector(disableCapture), keyEquivalent: "d")
        disableItem.target = self
        disableItem.state = coordinator.isEnabled ? .off : .on
        menu.addItem(disableItem)

        // 즉시 전송
        let sendNowItem = NSMenuItem(
            title: "지금 즉시 전송",
            action: #selector(sendNow),
            keyEquivalent: "s"
        )
        sendNowItem.target = self
        sendNowItem.isEnabled = coordinator.isEnabled && !coordinator.isSending
        menu.addItem(sendNowItem)

        menu.addItem(.separator())

        // Variational 인증 상태 표시
        let walletStatusItem = NSMenuItem(title: variationalStatusText(), action: nil, keyEquivalent: "")
        walletStatusItem.isEnabled = false
        menu.addItem(walletStatusItem)

        // Variational 인증 완료
        let walletItem = NSMenuItem(
            title: "Variational 인증 완료",
            action: #selector(markVariationalAuth),
            keyEquivalent: "w"
        )
        walletItem.target = self
        menu.addItem(walletItem)

        if let snoozeDate = UserDefaults.standard.object(forKey: "variationalSnoozeUntil") as? Date,
           Date() < snoozeDate {
            let clearSnoozeItem = NSMenuItem(
                title: "알림 일시 중지 해제 (\(WalletAuthReminderService.formatTimeOnly(snoozeDate))까지)",
                action: #selector(clearVariationalSnooze),
                keyEquivalent: ""
            )
            clearSnoozeItem.target = self
            menu.addItem(clearSnoozeItem)
        }

        menu.addItem(.separator())

        // macOS 권한 확인 및 가이드
        let permStatus = PermissionService.shared.checkStatus()
        let permTitle = permStatus.allGranted
            ? "macOS 권한 가이드... (모두 허용됨)"
            : "⚠️ macOS 권한 설정 가이드..."
        let permissionGuideItem = NSMenuItem(
            title: permTitle,
            action: #selector(openPermissionGuide),
            keyEquivalent: "p"
        )
        permissionGuideItem.target = self
        menu.addItem(permissionGuideItem)

        // 설정
        let settingsItem = NSMenuItem(
            title: "설정...",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        // 종료
        let quitItem = NSMenuItem(
            title: "종료",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        self.statusItem?.menu = menu
    }

    // MARK: - Actions

    @objc private func enableCapture() {
        AppCoordinator.shared.isEnabled = true
    }

    @objc private func disableCapture() {
        AppCoordinator.shared.isEnabled = false
    }

    @objc private func markVariationalAuth() {
        let alert = NSAlert()
        alert.messageText = "Variational 인증 완료"
        alert.informativeText = "Variational 지갑 인증을 실제로 완료하셨나요?\n인증 타이머가 오늘 날짜로 초기화됩니다."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "확인")
        alert.addButton(withTitle: "취소")

        if alert.runModal() == .alertFirstButtonReturn {
            AppCoordinator.shared.markVariationalAuthenticated()
        }
    }

    @objc private func clearVariationalSnooze() {
        AppCoordinator.shared.clearVariationalSnooze()
    }

    @objc private func sendNow() {
        Task { @MainActor in
            AppCoordinator.shared.sendNow()
        }
    }

    private func isVariationalExpired() -> Bool {
        guard AppSettings.shared.variationalReminderEnabled,
              let lastAuth = UserDefaults.standard.object(forKey: "variationalLastAuthDate") as? Date else {
            return false
        }
        return Date().timeIntervalSince(lastAuth) >= WalletAuthReminderService.authDurationSeconds
    }

    private func variationalStatusText() -> String {
        guard AppSettings.shared.variationalReminderEnabled else {
            return "Variational 알림 비활성화"
        }
        guard let lastAuth = UserDefaults.standard.object(forKey: "variationalLastAuthDate") as? Date else {
            return "인증 기록 없음"
        }
        let elapsed = max(0, Date().timeIntervalSince(lastAuth))
        let days = Int(elapsed / 86400)
        let hours = Int((elapsed.truncatingRemainder(dividingBy: 86400)) / 3600)
        let minutes = Int((elapsed.truncatingRemainder(dividingBy: 3600)) / 60)

        if elapsed >= 7 * 86400 {
            return "🚨 만료 초과 (\(days)일 \(hours)시간 \(minutes)분 경과)"
        } else if elapsed >= 6 * 86400 {
            let remainHours = Int((7 * 86400 - elapsed) / 3600)
            return "⚠️ \(days)일 \(hours)시간 경과 (\(remainHours)h 후 만료)"
        } else {
            let remainDays = 7 - days
            return "\(days)일 \(hours)시간 \(minutes)분 경과 (D-\(remainDays))"
        }
    }

    @objc private func openPermissionGuide() {
        if let controller = permissionGuideWindowController {
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 580),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "macOS 권한 설정 가이드"
        window.contentView = NSHostingView(rootView: PermissionGuideView(onClose: { [weak window] in
            window?.close()
        }))
        window.center()
        window.isReleasedWhenClosed = false

        let controller = NSWindowController(window: window)
        permissionGuideWindowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openSettings() {
        if let controller = settingsWindowController {
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "ScreenWatcher 설정"
        window.contentView = NSHostingView(rootView: SettingsView())
        window.center()
        window.isReleasedWhenClosed = false

        let controller = NSWindowController(window: window)
        settingsWindowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
