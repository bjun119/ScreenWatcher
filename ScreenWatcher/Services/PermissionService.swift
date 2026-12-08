import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

// MARK: - macOS 권한 상태 모델

struct PermissionStatus: Equatable {
    let screenCapture: Bool
    let accessibility: Bool

    var allGranted: Bool {
        screenCapture && accessibility
    }
}

// MARK: - macOS 권한 확인 및 설정 이동 서비스

final class PermissionService: Sendable {

    static let shared = PermissionService()
    private init() {}

    // MARK: - 권한 상태 확인 (시스템 팝업 없이 즉시 조회)

    func checkStatus() -> PermissionStatus {
        PermissionStatus(
            screenCapture: hasScreenCapturePermission(),
            accessibility: hasAccessibilityPermission()
        )
    }

    func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    // MARK: - 화면 녹화 권한 요청 / 설정 열기

    @MainActor
    func requestScreenCapturePermission() {
        _ = CGRequestScreenCaptureAccess()
        openScreenCapturePreferences()
    }

    @MainActor
    func openScreenCapturePreferences() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 손쉬운 사용 권한 요청 / 설정 열기

    @MainActor
    func requestAccessibilityPermission() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openAccessibilityPreferences()
    }

    @MainActor
    func openAccessibilityPreferences() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 앱 재시작 (화면 녹화 권한 변경 후 반영용)

    @MainActor
    func relaunchApp() {
        let appURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, _ in
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }
}
