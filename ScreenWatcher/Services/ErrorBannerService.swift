import Foundation
import Vision
import CoreGraphics
import AppKit
import ApplicationServices
import os.log

// MARK: - 화면 OCR 분석 결과 (오류 배너 + 알림 팝업 + 세션 만료)

struct ErrorBannerDetection: Sendable {
    /// Vision 정규화 좌표계 (0.0~1.0, 좌하단 원점) 기준 배너 중앙 좌표
    let normalizedCenter: CGPoint
    /// 감지된 텍스트 목록 (로깅용)
    let matchedTexts: [String]
}

enum NotificationPopupKind: String, Sendable {
    /// 파란색 Connected / Realtime connection has been established. 팝업
    case blue
    /// 녹색 Order Completed 팝업
    case green
}

struct NotificationPopupDetection: Sendable {
    let kind: NotificationPopupKind
    /// Vision 정규화 좌표계 (0.0~1.0, 좌하단 원점) 기준 팝업 영역
    let normalizedBounds: CGRect
    /// 클릭 대상 중앙 좌표 (Vision 정규화 좌표계)
    var normalizedCenter: CGPoint {
        CGPoint(x: normalizedBounds.midX, y: normalizedBounds.midY)
    }
    let matchedTexts: [String]
}

struct SessionExpiredDetection: Sendable {
    /// 감지된 세션 만료/재인증 문구
    let matchedText: String
}

struct ScreenAnalysisResult: Sendable {
    let errorBanner: ErrorBannerDetection?
    let notificationPopups: [NotificationPopupDetection]
    let sessionExpired: SessionExpiredDetection?
}

// MARK: - 연결 오류 배너 감지 및 자동 클릭 서비스

final class ErrorBannerService: Sendable {

    static let shared = ErrorBannerService()
    private init() {}

    private let logger = Logger(subsystem: "com.screenwatcher.app", category: "ErrorBanner")

    /// 첨부 오류 배너("Retrying Connection..." 계열)의 시그니처 종류
    private enum Signature: Hashable {
        case retryingConnection
        case notWorkingProperly
        case tryReloading
    }

    /// 파란색/녹색 토스트 알림 팝업 시그니처 종류
    private enum PopupSignature: Hashable {
        case blueConnectedTitle
        case blueRealtimeEstablished
        case greenOrderCompleted
        case greenOrderTradeLine

        var kind: NotificationPopupKind {
            switch self {
            case .blueConnectedTitle, .blueRealtimeEstablished:
                return .blue
            case .greenOrderCompleted, .greenOrderTradeLine:
                return .green
            }
        }
    }

    private enum ToastBackgroundColor {
        case red
        case blue
        case green
    }

    private struct MatchedObservation {
        let signature: Signature
        let boundingBox: CGRect
        let text: String
    }

    private struct MatchedPopupObservation {
        let signature: PopupSignature
        let boundingBox: CGRect
        let text: String
    }

    // MARK: - 손쉬운 사용 권한 확인 / 요청

    func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    @MainActor
    func requestAccessibilityPermission() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @MainActor
    func openAccessibilityPreferences() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 화면 통합 분석 (Vision OCR 1회 실행으로 오류 배너 + 알림 팝업 + 세션 만료 동시 감지)

    func analyzeScreen(
        in cgImage: CGImage,
        detectErrorBanner: Bool,
        detectNotificationPopups: Bool = false,
        detectSessionExpired: Bool
    ) async -> ScreenAnalysisResult {
        guard detectErrorBanner || detectNotificationPopups || detectSessionExpired else {
            return ScreenAnalysisResult(errorBanner: nil, notificationPopups: [], sessionExpired: nil)
        }
        return await Task.detached(priority: .userInitiated) { [self] in
            self.analyzeScreenSync(
                in: cgImage,
                detectErrorBanner: detectErrorBanner,
                detectNotificationPopups: detectNotificationPopups,
                detectSessionExpired: detectSessionExpired
            )
        }.value
    }

    func detectErrorBanner(in cgImage: CGImage) async -> ErrorBannerDetection? {
        await analyzeScreen(
            in: cgImage,
            detectErrorBanner: true,
            detectNotificationPopups: false,
            detectSessionExpired: false
        ).errorBanner
    }

    func detectNotificationPopups(in cgImage: CGImage) async -> [NotificationPopupDetection] {
        await analyzeScreen(
            in: cgImage,
            detectErrorBanner: false,
            detectNotificationPopups: true,
            detectSessionExpired: false
        ).notificationPopups
    }

    private func analyzeScreenSync(
        in cgImage: CGImage,
        detectErrorBanner: Bool,
        detectNotificationPopups: Bool,
        detectSessionExpired: Bool
    ) -> ScreenAnalysisResult {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = true
        // 큰 해상도(4K 등) 화면에서도 작은 토스트 알림 텍스트를 놓치지 않도록 낮게 설정
        request.minimumTextHeight = 0.008

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            logger.error("Vision OCR 실행 실패: \(error.localizedDescription)")
            return ScreenAnalysisResult(errorBanner: nil, notificationPopups: [], sessionExpired: nil)
        }

        guard let observations = request.results, !observations.isEmpty else {
            return ScreenAnalysisResult(errorBanner: nil, notificationPopups: [], sessionExpired: nil)
        }

        let bannerResult = detectErrorBanner
            ? findErrorBanner(in: cgImage, observations: observations)
            : nil
        let popupResults = detectNotificationPopups
            ? findNotificationPopups(in: cgImage, observations: observations)
            : []
        let sessionResult = detectSessionExpired
            ? findSessionExpired(in: observations)
            : nil

        return ScreenAnalysisResult(
            errorBanner: bannerResult,
            notificationPopups: popupResults,
            sessionExpired: sessionResult
        )
    }

    private func findErrorBanner(
        in cgImage: CGImage,
        observations: [VNRecognizedTextObservation]
    ) -> ErrorBannerDetection? {
        // 1. 동일 계열 오류 문구 매칭
        var matches: [MatchedObservation] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let rawText = candidate.string
            guard let signature = matchSignature(for: rawText) else { continue }

            matches.append(MatchedObservation(
                signature: signature,
                boundingBox: observation.boundingBox,
                text: rawText
            ))
        }

        guard !matches.isEmpty else { return nil }

        // 2. 공간적으로 인접한 텍스트 줄끼리 같은 배너 클러스터로 그룹핑
        let clusters = clusterMatches(matches)

        // 3. 유효한 배너 클러스터 선택 (2종 이상 시그니처 매칭 또는 붉은 오류 배너 배경 확인)
        var bestCluster: [MatchedObservation]?
        var bestScore = 0

        for cluster in clusters {
            let uniqueSignatures = Set(cluster.map(\.signature))
            let unionBox = cluster.reduce(cluster[0].boundingBox) { $0.union($1.boundingBox) }
            let hasRedBannerBg = hasToastBackground(in: cgImage, normalizedBox: unionBox, color: .red)

            let isValid: Bool
            if uniqueSignatures.count >= 2 {
                // 동일 배너 내 2개 이상 문구 동시 감지 (예: "Retrying Connection" + "App might not be working properly")
                isValid = true
            } else if hasRedBannerBg {
                // 1개 문구만 OCR로 잡혔더라도 주변이 붉은 오류 배너 배경인 경우
                isValid = true
            } else {
                isValid = false
            }

            guard isValid else { continue }

            let score = uniqueSignatures.count * 10 + (hasRedBannerBg ? 5 : 0)
            if score > bestScore {
                bestScore = score
                bestCluster = cluster
            }
        }

        guard let selected = bestCluster else { return nil }

        let unionBox = selected.reduce(selected[0].boundingBox) { $0.union($1.boundingBox) }
        let center = CGPoint(x: unionBox.midX, y: unionBox.midY)
        let texts = selected.map(\.text)

        logger.debug("오류 배너 감지 완료: center=(\(center.x, format: .fixed(precision: 3)), \(center.y, format: .fixed(precision: 3))), texts=\(texts.joined(separator: " | "))")

        return ErrorBannerDetection(
            normalizedCenter: center,
            matchedTexts: texts
        )
    }

    // MARK: - 파란색(Connected) · 녹색(Order Completed) 알림 팝업 감지

    private func findNotificationPopups(
        in cgImage: CGImage,
        observations: [VNRecognizedTextObservation]
    ) -> [NotificationPopupDetection] {
        var matches: [MatchedPopupObservation] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let rawText = candidate.string
            guard let signature = matchPopupSignature(for: rawText) else { continue }

            matches.append(MatchedPopupObservation(
                signature: signature,
                boundingBox: observation.boundingBox,
                text: rawText
            ))
        }

        guard !matches.isEmpty else { return [] }

        // 같은 색상 종류(blue / green)이면서 공간적으로 인접한 줄끼리 클러스터링
        let clusters = clusterPopupMatches(matches)
        var detected: [NotificationPopupDetection] = []

        for cluster in clusters {
            guard let kind = cluster.first?.signature.kind else { continue }
            let uniqueSignatures = Set(cluster.map(\.signature))
            let unionBox = cluster.reduce(cluster[0].boundingBox) { $0.union($1.boundingBox) }
            let targetColor: ToastBackgroundColor = (kind == .blue) ? .blue : .green
            let hasMatchingBg = hasToastBackground(in: cgImage, normalizedBox: unionBox, color: targetColor)

            let isValid: Bool
            if uniqueSignatures.count >= 2 && hasMatchingBg {
                isValid = true
            } else if uniqueSignatures.count >= 2 {
                // 텍스트 2종(예: Connected + Realtime connection...)이 함께 모여 있으면 색상 변동에도 인정
                isValid = true
            } else if hasMatchingBg {
                // 단일 줄이라도 명확한 파란색/녹색 팝업 배경이 확인되면 인정
                isValid = true
            } else {
                isValid = false
            }

            guard isValid else { continue }

            detected.append(NotificationPopupDetection(
                kind: kind,
                normalizedBounds: unionBox,
                matchedTexts: cluster.map(\.text)
            ))
        }

        // 화면 상단 팝업이 먼저 오도록 정렬 (Vision Y는 클수록 위)
        detected.sort { $0.normalizedBounds.midY > $1.normalizedBounds.midY }

        if !detected.isEmpty {
            let summary = detected.map { "\($0.kind.rawValue): \($0.matchedTexts.joined(separator: " / "))" }
            logger.debug("알림 팝업 감지 (\(detected.count)개): \(summary.joined(separator: " || "))")
        }

        return detected
    }

    private func matchPopupSignature(for rawText: String) -> PopupSignature? {
        let normalized = rawText
            .lowercased()
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 파란색 팝업: "Connected" / "Realtime connection has been established."
        if normalized.contains("realtime connection") ||
            normalized.contains("connection has been established") {
            return .blueRealtimeEstablished
        }
        if normalized == "connected" ||
            (normalized.hasPrefix("connected") && !normalized.contains("disconnected")) {
            return .blueConnectedTitle
        }

        // 녹색 팝업: "Order Completed" / "Bought ... PERP @" / "Sold ... PERP @"
        if normalized.contains("order completed") ||
            normalized.contains("order filled") {
            return .greenOrderCompleted
        }
        if (normalized.contains("bought") || normalized.contains("sold")) &&
            (normalized.contains("perp") || normalized.contains("@")) {
            return .greenOrderTradeLine
        }

        return nil
    }

    private func clusterPopupMatches(_ matches: [MatchedPopupObservation]) -> [[MatchedPopupObservation]] {
        var visited = Array(repeating: false, count: matches.count)
        var clusters: [[MatchedPopupObservation]] = []

        for i in matches.indices where !visited[i] {
            var queue = [i]
            visited[i] = true
            var cluster: [MatchedPopupObservation] = []

            while !queue.isEmpty {
                let current = queue.removeFirst()
                cluster.append(matches[current])
                let itemA = matches[current]

                for j in matches.indices where !visited[j] {
                    let itemB = matches[j]
                    guard itemA.signature.kind == itemB.signature.kind else { continue }
                    if areInSameToastPopup(itemA.boundingBox, itemB.boundingBox) {
                        visited[j] = true
                        queue.append(j)
                    }
                }
            }
            clusters.append(cluster)
        }

        return clusters
    }

    private func areInSameToastPopup(_ a: CGRect, _ b: CGRect) -> Bool {
        let lineHeight = max(a.height, b.height)
        let verticalGap = max(0, max(a.minY - b.maxY, b.minY - a.maxY))
        // 인접한 별도 녹색 토스트 카드끼리 합쳐지지 않도록 한 카드 내 줄 간격(약 2.2배) 이내만 결합
        let verticalTolerance = max(lineHeight * 2.2, 0.03)

        let horizontalMargin = max(a.width, b.width) * 0.25 + 0.04
        let horizontallyAligned = (a.minX <= b.maxX + horizontalMargin) && (b.minX <= a.maxX + horizontalMargin)

        return verticalGap <= verticalTolerance && horizontallyAligned
    }

    // MARK: - 지갑 세션 만료 / 재인증 화면 감지

    private func findSessionExpired(
        in observations: [VNRecognizedTextObservation]
    ) -> SessionExpiredDetection? {
        let patterns = [
            "session expired",
            "session has expired",
            "signature expired",
            "authentication expired",
            "login expired",
            "please reconnect",
            "reconnect your wallet",
            "reconnect wallet",
            "wallet disconnected",
            "re-authenticate",
            "reauthenticate"
        ]

        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let rawText = candidate.string
            let normalized = rawText
                .lowercased()
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if patterns.contains(where: { normalized.contains($0) }) {
                logger.info("화면 세션 만료 문구 감지: \(rawText)")
                return SessionExpiredDetection(matchedText: rawText)
            }
        }

        return nil
    }

    // MARK: - 텍스트 시그니처 매칭

    private func matchSignature(for rawText: String) -> Signature? {
        let normalized = rawText
            .lowercased()
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 1) "Retrying Connection..."
        if normalized.contains("retrying connection") ||
            (normalized.contains("retrying") && normalized.contains("connection")) {
            return .retryingConnection
        }

        // 2) "App might not be working properly."
        if normalized.contains("not be working properly") ||
            normalized.contains("might not be working") {
            return .notWorkingProperly
        }

        // 3) "Please try reloading if the issue persists."
        if normalized.contains("try reloading if the issue") ||
            (normalized.contains("try reloading") && normalized.contains("persists")) {
            return .tryReloading
        }

        return nil
    }

    // MARK: - 인접 텍스트 박스 클러스터링

    private func clusterMatches(_ matches: [MatchedObservation]) -> [[MatchedObservation]] {
        var visited = Array(repeating: false, count: matches.count)
        var clusters: [[MatchedObservation]] = []

        for i in matches.indices where !visited[i] {
            var queue = [i]
            visited[i] = true
            var cluster: [MatchedObservation] = []

            while !queue.isEmpty {
                let current = queue.removeFirst()
                cluster.append(matches[current])
                let boxA = matches[current].boundingBox

                for j in matches.indices where !visited[j] {
                    let boxB = matches[j].boundingBox
                    if areInSameBanner(boxA, boxB) {
                        visited[j] = true
                        queue.append(j)
                    }
                }
            }
            clusters.append(cluster)
        }

        return clusters
    }

    private func areInSameBanner(_ a: CGRect, _ b: CGRect) -> Bool {
        let lineHeight = max(a.height, b.height)
        // 두 박스 사이의 수직 여백 (겹치면 0)
        let verticalGap = max(0, max(a.minY - b.maxY, b.minY - a.maxY))
        let verticalTolerance = max(lineHeight * 3.5, 0.05)

        // 수평으로 겹치거나 좌측 정렬이 유사한 경우
        let horizontalMargin = max(a.width, b.width) * 0.25 + 0.04
        let horizontallyAligned = (a.minX <= b.maxX + horizontalMargin) && (b.minX <= a.maxX + horizontalMargin)

        return verticalGap <= verticalTolerance && horizontallyAligned
    }

    // MARK: - 토스트 배너 배경색 검증 (빨강 / 파랑 / 녹색)

    private func hasToastBackground(
        in cgImage: CGImage,
        normalizedBox: CGRect,
        color: ToastBackgroundColor
    ) -> Bool {
        let imgWidth = CGFloat(cgImage.width)
        let imgHeight = CGFloat(cgImage.height)

        // 텍스트 영역 주변 여백을 포함해 샘플링 (Vision 좌하단 원점 -> CGImage 좌상단 원점)
        let padX = max(normalizedBox.width * 0.15, 0.01)
        let padY = max(normalizedBox.height * 0.4, 0.01)

        let minX = max(0, (normalizedBox.minX - padX) * imgWidth)
        let maxX = min(imgWidth, (normalizedBox.maxX + padX) * imgWidth)
        let minY = max(0, (1.0 - min(1.0, normalizedBox.maxY + padY)) * imgHeight)
        let maxY = min(imgHeight, (1.0 - max(0.0, normalizedBox.minY - padY)) * imgHeight)

        let cropRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).integral
        guard cropRect.width >= 4, cropRect.height >= 4,
              let cropped = cgImage.cropping(to: cropRect) else {
            return false
        }

        // 작은 버퍼(32x16)로 다운샘플링해 빠르게 픽셀 색상 비율 계산
        let sampleW = 32
        let sampleH = 16
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }

        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var matchedPixels = 0
        let totalPixels = sampleW * sampleH

        for idx in 0..<totalPixels {
            let offset = idx * 4
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])

            let isMatch: Bool
            switch color {
            case .red:
                // 어두운 적갈색/빨강 오류 배너 배경 판별
                isMatch = r >= 45 && r > Int(Double(g) * 1.45) && r > Int(Double(b) * 1.45)
            case .blue:
                // 어두운 남색/파란색 Connected 알림 배너 배경 판별
                isMatch = b >= 50 && b > Int(Double(r) * 1.45) && b > Int(Double(g) * 1.15)
            case .green:
                // 어두운 녹색 Order Completed 알림 배너 배경 판별
                isMatch = g >= 35 && g > Int(Double(r) * 1.35) && g > Int(Double(b) * 1.35)
            }

            if isMatch {
                matchedPixels += 1
            }
        }

        let ratio = Double(matchedPixels) / Double(totalPixels)
        return ratio >= 0.15
    }

    // MARK: - 배너 중앙 마우스 클릭 & 포인터 이동

    func screenPoint(for normalizedPoint: CGPoint, in displayBounds: CGRect) -> CGPoint {
        CGPoint(
            x: displayBounds.origin.x + normalizedPoint.x * displayBounds.width,
            y: displayBounds.origin.y + (1.0 - normalizedPoint.y) * displayBounds.height
        )
    }

    func movePointer(to screenPoint: CGPoint) {
        guard hasAccessibilityPermission() else { return }
        guard let source = CGEventSource(stateID: .hidSystemState),
              let moveEvent = CGEvent(
                mouseEventSource: source,
                mouseType: .mouseMoved,
                mouseCursorPosition: screenPoint,
                mouseButton: .left
              )
        else { return }
        moveEvent.post(tap: .cghidEventTap)
    }

    /// 감지된 팝업 바깥의 안전한 기준 화면 좌표 계산 (포인터 이동용)
    func safeOutsideAnchorPoint(
        avoiding popups: [NotificationPopupDetection],
        in displayBounds: CGRect
    ) -> CGPoint {
        guard let first = popups.first else {
            return CGPoint(x: displayBounds.midX, y: displayBounds.midY)
        }
        let unionBox = popups.dropFirst().reduce(first.normalizedBounds) { $0.union($1.normalizedBounds) }
        // 팝업이 화면 오른쪽에 있으면 왼쪽 25% 지점, 왼쪽에 있으면 오른쪽 75% 지점으로 이동
        let anchorNormX: CGFloat = unionBox.midX >= 0.5 ? 0.25 : 0.75
        let anchorNormY: CGFloat = 0.5
        return screenPoint(for: CGPoint(x: anchorNormX, y: anchorNormY), in: displayBounds)
    }

    func click(normalizedPoint: CGPoint, in displayBounds: CGRect) async -> Bool {
        guard hasAccessibilityPermission() else {
            logger.warning("손쉬운 사용 권한 없음 — 마우스 클릭 스킵")
            return false
        }

        // Vision 좌표계(좌하단 원점, 0~1) -> CGEvent 글로벌 디스플레이 포인트 좌표계(좌상단 원점)
        let screenPoint = CGPoint(
            x: displayBounds.origin.x + normalizedPoint.x * displayBounds.width,
            y: displayBounds.origin.y + (1.0 - normalizedPoint.y) * displayBounds.height
        )

        logger.info("오류 배너 클릭 실행: (\(screenPoint.x, format: .fixed(precision: 1)), \(screenPoint.y, format: .fixed(precision: 1)))")

        guard let source = CGEventSource(stateID: .hidSystemState),
              let moveEvent = CGEvent(
                mouseEventSource: source,
                mouseType: .mouseMoved,
                mouseCursorPosition: screenPoint,
                mouseButton: .left
              ),
              let downEvent = CGEvent(
                mouseEventSource: source,
                mouseType: .leftMouseDown,
                mouseCursorPosition: screenPoint,
                mouseButton: .left
              ),
              let upEvent = CGEvent(
                mouseEventSource: source,
                mouseType: .leftMouseUp,
                mouseCursorPosition: screenPoint,
                mouseButton: .left
              )
        else {
            logger.error("CGEvent 생성 실패")
            return false
        }

        moveEvent.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 50_000_000)  // 50ms
        downEvent.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 60_000_000)  // 60ms
        upEvent.post(tap: .cghidEventTap)

        return true
    }
}
