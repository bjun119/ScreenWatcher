import Foundation
@preconcurrency import Vision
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

        // 전체 화면 OCR 입력은 최대 폭 1920px로 제한해 고해상도 Vision 행/과부하 방지
        let ocrImage = resizeImage(cgImage, maxWidth: 1920) ?? cgImage

        // 1차 전체 화면 OCR (최대 12초 하드 타임아웃 + CPU 실행으로 Metal/ANE 데드락 차단)
        let observations = await performTextRecognition(
            in: ocrImage,
            minimumTextHeight: 0.005,
            timeoutSeconds: 12.0
        )

        var bannerResult = detectErrorBanner
            ? findErrorBanner(in: cgImage, observations: observations)
            : nil

        // 2차 보강 (빨간 오류 배너): 전체 화면 축소(.fast) OCR에서 작은 빨간 배너를 놓친 경우
        // 붉은 직사각형 블록을 원본에서 잘라 최대 900px로 확대 후 .fast OCR로 정밀 확인
        if detectErrorBanner && bannerResult == nil {
            bannerResult = await findErrorBannerViaColorRegions(in: cgImage)
        }

        var popupResults = detectNotificationPopups
            ? findNotificationPopups(in: cgImage, observations: observations)
            : []

        // 2차 보강: 전체 화면 OCR에서 작은 파란/녹색 토스트 텍스트를 놓친 경우
        // 색상 블록 후보 영역만 원본에서 잘라 최대 폭 900px 이하로 정밀 OCR 보강
        if detectNotificationPopups {
            let colorDetected = await findNotificationPopupsViaColorRegions(
                in: cgImage,
                existingPopups: popupResults
            )
            if !colorDetected.isEmpty {
                popupResults.append(contentsOf: colorDetected)
                popupResults.sort { $0.normalizedBounds.midY > $1.normalizedBounds.midY }
            }
        }

        let sessionResult = detectSessionExpired
            ? findSessionExpired(in: observations)
            : nil

        return ScreenAnalysisResult(
            errorBanner: bannerResult,
            notificationPopups: popupResults,
            sessionExpired: sessionResult
        )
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

    // MARK: - 타임아웃 및 CPU 전용 실행이 보장된 Vision OCR 래퍼

    private func performTextRecognition(
        in cgImage: CGImage,
        minimumTextHeight: Float,
        timeoutSeconds: TimeInterval
    ) async -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        // .fast 모드는 디지털 화면 스크린샷 UI 인식에 최적화되어 있으며
        // .accurate(Revision3 ANE 모델)의 콜드 스타트 지연(52초)/데드락을 근본적으로 회피함
        request.recognitionLevel = .fast
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = true
        request.minimumTextHeight = minimumTextHeight

        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var isResumed = false

            func finish(_ results: [VNRecognizedTextObservation]) {
                lock.lock()
                defer { lock.unlock() }
                guard !isResumed else { return }
                isResumed = true
                continuation.resume(returning: results)
            }

            // 하드 타임아웃 타이머
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) { [self] in
                lock.lock()
                let alreadyDone = isResumed
                lock.unlock()
                if !alreadyDone {
                    self.logger.error("Vision OCR 타임아웃 (\(timeoutSeconds, format: .fixed(precision: 1))초) — 요청 취소 후 진행")
                    request.cancel()
                    finish([])
                }
            }

            // 백그라운드 큐에서 동기 OCR 실행
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                    finish(request.results ?? [])
                } catch {
                    self.logger.error("Vision OCR 실행 실패: \(error.localizedDescription)")
                    finish([])
                }
            }
        }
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

    // MARK: - 2차 보강: 색상 블록 스캔 + 크롭 안전 확대 정밀 OCR

    private func findNotificationPopupsViaColorRegions(
        in cgImage: CGImage,
        existingPopups: [NotificationPopupDetection]
    ) async -> [NotificationPopupDetection] {
        let gw = 160
        let gh = 90
        var pixels = [UInt8](repeating: 0, count: gw * gh * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: &pixels,
            width: gw,
            height: gh,
            bitsPerComponent: 8,
            bytesPerRow: gw * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return []
        }

        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: gw, height: gh))

        var results: [NotificationPopupDetection] = []
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)

        for targetKind in [NotificationPopupKind.blue, NotificationPopupKind.green] {
            let colorType: ToastBackgroundColor = (targetKind == .blue) ? .blue : .green
            var mask = Array(repeating: false, count: gw * gh)

            for i in 0..<(gw * gh) {
                let offset = i * 4
                let r = Int(pixels[offset])
                let g = Int(pixels[offset + 1])
                let b = Int(pixels[offset + 2])
                if matchesToastPixel(r: r, g: g, b: b, color: colorType) {
                    mask[i] = true
                }
            }

            // 색상당 최대 3개 후보만 검사해 과도한 OCR 호출 방지
            let blobs = Array(extractColorBlobs(mask: mask, width: gw, height: gh).prefix(3))
            for blob in blobs {
                let visionBounds = CGRect(
                    x: blob.minX,
                    y: 1.0 - blob.maxY,
                    width: blob.width,
                    height: blob.height
                )

                // 이미 1차 전체 OCR에서 같은 영역이 감지된 경우 중복 OCR 생략
                if existingPopups.contains(where: { $0.normalizedBounds.intersects(visionBounds) }) {
                    continue
                }

                // 크롭 영역 계산 (CGImage 좌상단 원점, 약간의 여백 포함)
                let padX = 0.008
                let padY = 0.008
                let normMinX = max(0.0, blob.minX - padX)
                let normMaxX = min(1.0, blob.maxX + padX)
                let normMinYTop = max(0.0, blob.minY - padY)
                let normMaxYTop = min(1.0, blob.maxY + padY)

                let cropRect = CGRect(
                    x: normMinX * imgW,
                    y: normMinYTop * imgH,
                    width: (normMaxX - normMinX) * imgW,
                    height: (normMaxYTop - normMinYTop) * imgH
                ).integral

                guard cropRect.width >= 20, cropRect.height >= 12,
                      let cropped = cgImage.cropping(to: cropRect),
                      let patchImage = preparePatchForOCR(cropped, maxWidth: 900) else {
                    continue
                }

                // 확대된 토스트 패치에서 .fast OCR 실행 (~0.02초), 미인식 시 색상 반전 패치로 1회 재시도
                var matchedTexts = await recognizePopupTexts(
                    in: patchImage,
                    targetKind: targetKind
                )
                if matchedTexts.isEmpty, let inverted = invertImage(patchImage) {
                    matchedTexts = await recognizePopupTexts(
                        in: inverted,
                        targetKind: targetKind
                    )
                }

                guard !matchedTexts.isEmpty else { continue }

                results.append(NotificationPopupDetection(
                    kind: targetKind,
                    normalizedBounds: visionBounds,
                    matchedTexts: matchedTexts
                ))
            }
        }

        results.sort { $0.normalizedBounds.midY > $1.normalizedBounds.midY }

        if !results.isEmpty {
            let summary = results.map { "\($0.kind.rawValue): \($0.matchedTexts.joined(separator: " / "))" }
            logger.info("2차 색상영역 확대 OCR로 알림 팝업 감지 (\(results.count)개): \(summary.joined(separator: " || "))")
        }

        return results
    }

    // MARK: - 2차 보강 (빨간 오류 배너): 색상 블록 스캔 + 크롭 확대 정밀 OCR

    private func findErrorBannerViaColorRegions(in cgImage: CGImage) async -> ErrorBannerDetection? {
        let gw = 160
        let gh = 90
        var pixels = [UInt8](repeating: 0, count: gw * gh * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: &pixels,
            width: gw,
            height: gh,
            bitsPerComponent: 8,
            bytesPerRow: gw * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: gw, height: gh))

        var mask = Array(repeating: false, count: gw * gh)
        for i in 0..<(gw * gh) {
            let offset = i * 4
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])
            if matchesToastPixel(r: r, g: g, b: b, color: .red) {
                mask[i] = true
            }
        }

        let blobs = Array(extractColorBlobs(mask: mask, width: gw, height: gh).prefix(3))
        guard !blobs.isEmpty else { return nil }

        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)

        var bestDetection: ErrorBannerDetection?
        var bestMatchCount = 0

        for blob in blobs {
            let padX = 0.008
            let padY = 0.008
            let normMinX = max(0.0, blob.minX - padX)
            let normMaxX = min(1.0, blob.maxX + padX)
            let normMinYTop = max(0.0, blob.minY - padY)
            let normMaxYTop = min(1.0, blob.maxY + padY)

            let cropRect = CGRect(
                x: normMinX * imgW,
                y: normMinYTop * imgH,
                width: (normMaxX - normMinX) * imgW,
                height: (normMaxYTop - normMinYTop) * imgH
            ).integral

            guard cropRect.width >= 20, cropRect.height >= 12,
                  let cropped = cgImage.cropping(to: cropRect),
                  let patchImage = preparePatchForOCR(cropped, maxWidth: 900) else {
                continue
            }

            var matchedTexts = await recognizeRedBannerTexts(in: patchImage)
            if matchedTexts.isEmpty, let inverted = invertImage(patchImage) {
                matchedTexts = await recognizeRedBannerTexts(in: inverted)
            }

            guard !matchedTexts.isEmpty else { continue }

            let visionBounds = CGRect(
                x: blob.minX,
                y: 1.0 - blob.maxY,
                width: blob.width,
                height: blob.height
            )

            if matchedTexts.count > bestMatchCount {
                bestMatchCount = matchedTexts.count
                bestDetection = ErrorBannerDetection(
                    normalizedCenter: CGPoint(x: visionBounds.midX, y: visionBounds.midY),
                    matchedTexts: matchedTexts
                )
            }
        }

        if let detected = bestDetection {
            logger.info("2차 색상영역 확대 OCR로 빨간 오류 배너 감지: \(detected.matchedTexts.joined(separator: " | "))")
        }

        return bestDetection
    }

    /// 이미 붉은 직사각형 오류 배너로 판별된 크롭 패치에서 미세 OCR 오타를 허용하는 보조 매칭
    private func matchesRedBannerPatchFallback(_ rawText: String) -> Bool {
        let normalized = rawText
            .lowercased()
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 단일 강한 구문 매칭
        if normalized.contains("retrying") ||
            normalized.contains("working properly") ||
            normalized.contains("might not be") ||
            normalized.contains("try reloading") ||
            normalized.contains("reloading if") ||
            normalized.contains("issue persists") {
            return true
        }

        // 저해상도 .fast OCR 오타 대비: 붉은 배너 안에서 핵심 토큰 2개 이상 동시 포함
        let tokens = ["retry", "connect", "might", "not be", "work", "prop", "reload", "issue", "persist"]
        let hitCount = tokens.filter { normalized.contains($0) }.count
        return hitCount >= 2
    }

    private func recognizePopupTexts(
        in patchImage: CGImage,
        targetKind: NotificationPopupKind
    ) async -> [String] {
        let observations = await performTextRecognition(
            in: patchImage,
            minimumTextHeight: 0.0,
            timeoutSeconds: 4.0
        )
        var matched: [String] = []
        for obs in observations {
            guard let text = obs.topCandidates(1).first?.string else { continue }
            if let sig = matchPopupSignature(for: text), sig.kind == targetKind {
                matched.append(text)
            } else if targetKind == .blue {
                let lower = text.lowercased()
                if lower.contains("established") || lower.contains("connection") ||
                    lower.contains("connect") || lower.contains("realtim") || lower.contains("estab") {
                    matched.append(text)
                }
            }
        }
        return matched
    }

    private func recognizeRedBannerTexts(
        in patchImage: CGImage
    ) async -> [String] {
        let observations = await performTextRecognition(
            in: patchImage,
            minimumTextHeight: 0.0,
            timeoutSeconds: 4.0
        )
        var matched: [String] = []
        for obs in observations {
            guard let text = obs.topCandidates(1).first?.string else { continue }
            if matchSignature(for: text) != nil || matchesRedBannerPatchFallback(text) {
                matched.append(text)
            }
        }
        return matched
    }

    private func extractColorBlobs(mask: [Bool], width gw: Int, height gh: Int) -> [CGRect] {
        var visited = Array(repeating: false, count: gw * gh)
        var blobs: [CGRect] = []

        for y in 0..<gh {
            for x in 0..<gw {
                let startIdx = y * gw + x
                guard mask[startIdx] && !visited[startIdx] else { continue }

                var queue = [(x, y)]
                visited[startIdx] = true
                var minX = x, maxX = x, minY = y, maxY = y
                var pixelCount = 0

                while !queue.isEmpty {
                    let (cx, cy) = queue.removeFirst()
                    pixelCount += 1
                    minX = min(minX, cx); maxX = max(maxX, cx)
                    minY = min(minY, cy); maxY = max(maxY, cy)

                    for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                        let nx = cx + dx
                        let ny = cy + dy
                        if nx >= 0 && nx < gw && ny >= 0 && ny < gh {
                            let ni = ny * gw + nx
                            if mask[ni] && !visited[ni] {
                                visited[ni] = true
                                queue.append((nx, ny))
                            }
                        }
                    }
                }

                let bw = maxX - minX + 1
                let bh = maxY - minY + 1
                let normW = Double(bw) / Double(gw)
                let normH = Double(bh) / Double(gh)
                let fillRatio = Double(pixelCount) / Double(bw * bh)
                let aspectRatio = normW / max(normH, 0.001)

                // 토스트 배너 크기·비율 조건 (작은 버튼이나 전체 배경 제외, 울트라와이드 지원)
                if normW >= 0.045 && normW <= 0.45 &&
                    normH >= 0.025 && normH <= 0.25 &&
                    fillRatio >= 0.45 &&
                    aspectRatio >= 1.0 && aspectRatio <= 7.0 {
                    blobs.append(CGRect(
                        x: Double(minX) / Double(gw),
                        y: Double(minY) / Double(gh),
                        width: normW,
                        height: normH
                    ))
                }
            }
        }

        return blobs
    }

    private func resizeImage(_ cgImage: CGImage, maxWidth: Int) -> CGImage? {
        guard cgImage.width > maxWidth else { return cgImage }
        let ratio = Double(maxWidth) / Double(cgImage.width)
        let newW = maxWidth
        let newH = max(1, Int(Double(cgImage.height) * ratio))
        return redrawImage(cgImage, width: newW, height: newH)
    }

    /// 작은 토스트 패치는 최대 maxWidth 상한 이내에서만 고품질 확대, 이미 크면 축소
    private func preparePatchForOCR(_ cgImage: CGImage, maxWidth: Int) -> CGImage? {
        if cgImage.width > maxWidth {
            return resizeImage(cgImage, maxWidth: maxWidth)
        }
        if cgImage.width >= 480 {
            return cgImage
        }
        let scale = min(3.0, Double(maxWidth) / Double(max(1, cgImage.width)))
        let newW = max(1, Int(Double(cgImage.width) * scale))
        let newH = max(1, Int(Double(cgImage.height) * scale))
        return redrawImage(cgImage, width: newW, height: newH)
    }

    /// 어두운 배경 위 밝은 글자를 흰 배경 위 어두운 글자로 반전 (.fast OCR 보조용)
    private func invertImage(_ cgImage: CGImage) -> CGImage? {
        let w = cgImage.width
        let h = cgImage.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        for i in 0..<(w * h) {
            let o = i * 4
            pixels[o] = 255 - pixels[o]
            pixels[o + 1] = 255 - pixels[o + 1]
            pixels[o + 2] = 255 - pixels[o + 2]
        }
        return ctx.makeImage()
    }

    private func redrawImage(_ cgImage: CGImage, width newW: Int, height newH: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: newW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage()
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

            if matchesToastPixel(r: r, g: g, b: b, color: color) {
                matchedPixels += 1
            }
        }

        let ratio = Double(matchedPixels) / Double(totalPixels)
        return ratio >= 0.15
    }

    private func matchesToastPixel(r: Int, g: Int, b: Int, color: ToastBackgroundColor) -> Bool {
        switch color {
        case .red:
            // 어두운 적갈색/빨강 오류 배너 배경 판별
            return r >= 45 && r > Int(Double(g) * 1.45) && r > Int(Double(b) * 1.45)
        case .blue:
            // 어두운 남색/파란색 Connected 알림 배너 배경 판별
            return b >= 50 && b > Int(Double(r) * 1.45) && b > Int(Double(g) * 1.15)
        case .green:
            // 어두운 녹색 Order Completed 알림 배너 배경 판별
            return g >= 35 && g > Int(Double(r) * 1.35) && g > Int(Double(b) * 1.35)
        }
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

    /// 감지된 팝업 바깥이면서 같은 브라우저 창 내부에 머무는 안전한 기준 화면 좌표 계산
    func safeOutsideAnchorPoint(
        avoiding popups: [NotificationPopupDetection],
        in displayBounds: CGRect
    ) -> CGPoint {
        guard let first = popups.first else {
            return CGPoint(x: displayBounds.midX, y: displayBounds.midY)
        }
        let unionBox = popups.dropFirst().reduce(first.normalizedBounds) { $0.union($1.normalizedBounds) }

        // 멀티 창 환경에서 반대쪽 창으로 넘어가지 않도록 같은 X축(팝업 중앙~약간 안쪽)을 유지하고
        // 팝업 바로 위쪽(Vision 좌표계 +Y)으로 화면 높이의 12% 떨어진 지점을 기준점으로 사용
        let anchorNormX = min(max(0.08, unionBox.midX), 0.92)
        let aboveY = unionBox.maxY + 0.12
        let anchorNormY: CGFloat
        if aboveY <= 0.88 {
            anchorNormY = aboveY
        } else {
            anchorNormY = max(0.12, unionBox.minY - 0.12)
        }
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
