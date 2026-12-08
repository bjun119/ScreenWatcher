import SwiftUI
import Combine

// MARK: - macOS 권한 확인 및 설정 가이드

struct PermissionGuideView: View {

    @Environment(\.dismiss) private var dismiss
    var onClose: (() -> Void)? = nil

    @State private var status: PermissionStatus = PermissionService.shared.checkStatus()
    @State private var lastCheckedAt: Date = Date()

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            // 상단 헤더
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("macOS 권한 설정 가이드")
                        .font(.title2.bold())
                    Text("ScreenWatcher의 화면 캡쳐 및 오류 자동 클릭을 위한 권한 상태를 확인합니다.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    summaryBanner

                    // 1. 화면 녹화 권한
                    permissionCard(
                        number: "1",
                        title: "화면 녹화 및 시스템 오디오 녹음",
                        badgeText: "필수",
                        isGranted: status.screenCapture,
                        purpose: "메인 디스플레이 화면을 캡쳐해 Telegram으로 전송하기 위해 필요합니다.",
                        steps: """
                        1. 아래 [화면 녹화 설정 열기] 버튼을 클릭합니다.
                        2. 시스템 설정 > 개인정보 보호 및 보안 > 화면 녹화 및 시스템 오디오 녹음으로 이동합니다.
                        3. 목록에서 ScreenWatcher 스위치를 켭니다.
                           (목록에 없다면 하단 '+' 버튼으로 응용 프로그램 폴더의 ScreenWatcher를 추가하세요.)
                        4. 권한 허용 후 앱을 재시작하면 반영됩니다.
                        """,
                        primaryButtonTitle: "화면 녹화 설정 열기",
                        primaryAction: {
                            PermissionService.shared.requestScreenCapturePermission()
                        },
                        secondaryButtonTitle: status.screenCapture ? nil : "앱 재시작",
                        secondaryAction: status.screenCapture ? nil : {
                            PermissionService.shared.relaunchApp()
                        }
                    )

                    // 2. 손쉬운 사용 권한
                    permissionCard(
                        number: "2",
                        title: "손쉬운 사용 (Accessibility)",
                        badgeText: "자동 클릭 시 필수",
                        isGranted: status.accessibility,
                        purpose: "캡쳐 시 연결 오류 배너(\"Retrying Connection...\")가 감지되면 배너 중앙을 자동 클릭하기 위해 필요합니다.",
                        steps: """
                        1. 아래 [손쉬운 사용 설정 열기] 버튼을 클릭합니다.
                        2. 시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용으로 이동합니다.
                        3. 목록에서 ScreenWatcher 스위치를 켭니다.
                           (목록에 없다면 하단 '+' 버튼으로 응용 프로그램 폴더의 ScreenWatcher를 추가하세요.)
                        4. 허용 즉시 앱 재시작 없이 자동 반영됩니다.
                        """,
                        primaryButtonTitle: "손쉬운 사용 설정 열기",
                        primaryAction: {
                            PermissionService.shared.requestAccessibilityPermission()
                        },
                        secondaryButtonTitle: nil,
                        secondaryAction: nil
                    )

                    // 트러블슈팅 안내
                    troubleshootingBox
                }
                .padding(20)
            }

            Divider()

            // 하단 바
            HStack {
                Text("마지막 확인: \(formattedTime(lastCheckedAt))")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Spacer()

                Button("상태 다시 확인") {
                    refreshStatus()
                }
                .buttonStyle(.bordered)

                Button("닫기") {
                    if let onClose {
                        onClose()
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 580)
        .onAppear {
            refreshStatus()
        }
        .onReceive(timer) { _ in
            refreshStatus()
        }
    }

    // MARK: - 전체 상태 요약 배너

    private var summaryBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: status.allGranted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                .font(.title2)
                .foregroundColor(status.allGranted ? .green : .orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(status.allGranted ? "모든 권한이 정상 허용되었습니다." : "일부 macOS 권한 설정이 필요합니다.")
                    .font(.headline)
                Text(summarySubtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()
        }
        .padding(12)
        .background((status.allGranted ? Color.green : Color.orange).opacity(0.1))
        .cornerRadius(8)
    }

    private var summarySubtitle: String {
        if status.allGranted {
            return "화면 캡쳐와 연결 오류 배너 자동 클릭 기능을 모두 사용할 수 있습니다."
        }
        var missing: [String] = []
        if !status.screenCapture { missing.append("화면 녹화") }
        if !status.accessibility { missing.append("손쉬운 사용") }
        return "미허용 항목: \(missing.joined(separator: ", "))"
    }

    // MARK: - 권한별 카드

    private func permissionCard(
        number: String,
        title: String,
        badgeText: String,
        isGranted: Bool,
        purpose: String,
        steps: String,
        primaryButtonTitle: String,
        primaryAction: @escaping () -> Void,
        secondaryButtonTitle: String?,
        secondaryAction: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Text(number)
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(width: 24, height: 24)
                    .background(Color.accentColor)
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.headline)
                        Text(badgeText)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15))
                            .cornerRadius(4)
                    }
                }

                Spacer()

                statusBadge(isGranted: isGranted)
            }

            Text(purpose)
                .font(.callout)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Text(steps)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button(primaryButtonTitle) {
                    primaryAction()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if let secondaryTitle = secondaryButtonTitle, let secondaryAction {
                    Button(secondaryTitle) {
                        secondaryAction()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()
            }
        }
        .padding(14)
        .background(Color(NSColor.controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isGranted ? Color.green.opacity(0.35) : Color.orange.opacity(0.45), lineWidth: 1)
        )
        .cornerRadius(8)
    }

    private func statusBadge(isGranted: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: isGranted ? "checkmark.circle.fill" : "xmark.circle.fill")
            Text(isGranted ? "허용됨" : "허용 필요")
        }
        .font(.caption.bold())
        .foregroundColor(isGranted ? .green : .orange)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background((isGranted ? Color.green : Color.orange).opacity(0.12))
        .cornerRadius(6)
    }

    // MARK: - 트러블슈팅 안내

    private var troubleshootingBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("권한을 켰는데도 '허용 필요'로 보일 때", systemImage: "info.circle.fill")
                .font(.subheadline.bold())
                .foregroundColor(.secondary)

            Text("""
            • 화면 녹화 권한은 스위치를 켠 뒤 앱을 종료하고 다시 실행해야 반영됩니다.
            • 앱을 새 버전으로 덮어쓴 경우, macOS가 이전 앱 서명을 기억해 권한이 동작하지 않을 수 있습니다. 해당 권한 목록에서 ScreenWatcher를 선택한 뒤 '-' 버튼으로 삭제하고 '+' 버튼으로 다시 추가해 주세요.
            """)
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(Color(NSColor.textBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - Helpers

    private func refreshStatus() {
        status = PermissionService.shared.checkStatus()
        lastCheckedAt = Date()
    }

    private func formattedTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}
