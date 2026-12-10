import Foundation
import os.log

// MARK: - Telegram 인라인 버튼 & 업데이트 모델

struct TelegramInlineButton: Sendable {
    let text: String
    let callbackData: String
}

struct TelegramUpdate: Sendable {
    let updateId: Int
    let chatId: String?
    let messageText: String?
    let messageDate: Date?
    let callbackQueryId: String?
    let callbackData: String?
}

// MARK: - Telegram Bot API 서비스

actor TelegramService {

    static let shared = TelegramService()

    private let logger = Logger(subsystem: "com.screenwatcher.app", category: "Telegram")
    private let baseURL = "https://api.telegram.org"

    /// 사진·메시지 전송 전용 세션 (리소스 타임아웃 30초, 네트워크 단절 시 즉시 실패)
    private let sendSession: URLSession
    /// getUpdates 롱폴링 전용 세션 (전송 커넥션 풀과 완전 분리)
    private let pollingSession: URLSession

    private init() {
        let sendConfig = URLSessionConfiguration.ephemeral
        sendConfig.timeoutIntervalForRequest = 20
        sendConfig.timeoutIntervalForResource = 30
        sendConfig.waitsForConnectivity = false
        self.sendSession = URLSession(configuration: sendConfig)

        let pollConfig = URLSessionConfiguration.ephemeral
        pollConfig.timeoutIntervalForRequest = 35
        pollConfig.timeoutIntervalForResource = 45
        pollConfig.waitsForConnectivity = false
        self.pollingSession = URLSession(configuration: pollConfig)
    }

    // MARK: - 사진 전송

    func sendPhoto(_ imageData: Data, captionNote: String? = nil) async throws {
        let settings = AppSettings.shared
        guard let token = KeychainHelper.shared.readToken(), !token.isEmpty else {
            throw SendError.tokenNotConfigured
        }
        guard !settings.chatId.isEmpty else {
            throw SendError.chatIdNotConfigured
        }

        let urlString = "\(baseURL)/bot\(token)/sendPhoto"
        guard let url = URL(string: urlString) else {
            throw SendError.telegramApiError(description: "잘못된 URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30

        let boundary = "ScreenWatcher-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let baseCaption = formatCaption()
        let caption = if let note = captionNote, !note.isEmpty {
            "\(baseCaption)\n\(note)"
        } else {
            baseCaption
        }
        request.httpBody = buildMultipartBody(
            imageData: imageData,
            chatId: settings.chatId,
            caption: caption,
            boundary: boundary
        )

        let (data, response) = try await sendSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SendError.networkError(statusCode: 0)
        }

        guard httpResponse.statusCode == 200 else {
            let desc = parseErrorDescription(from: data) ?? "HTTP \(httpResponse.statusCode)"
            logger.error("Telegram sendPhoto failed: \(desc)")
            if httpResponse.statusCode == 429 {
                throw SendError.networkError(statusCode: 429)
            } else {
                throw SendError.telegramApiError(description: desc)
            }
        }

        logger.info("Telegram sendPhoto success")
    }

    // MARK: - 텍스트 메시지 전송

    func sendMessage(
        text: String,
        silent: Bool = false,
        inlineButtons: [[TelegramInlineButton]]? = nil
    ) async throws {
        let settings = AppSettings.shared
        guard let token = KeychainHelper.shared.readToken(), !token.isEmpty else {
            throw SendError.tokenNotConfigured
        }
        guard !settings.chatId.isEmpty else {
            throw SendError.chatIdNotConfigured
        }

        let urlString = "\(baseURL)/bot\(token)/sendMessage"
        guard let url = URL(string: urlString) else {
            throw SendError.telegramApiError(description: "잘못된 URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = [
            "chat_id": settings.chatId,
            "text": text,
            "disable_notification": silent
        ]
        if let inlineButtons, !inlineButtons.isEmpty {
            let keyboard = inlineButtons.map { row in
                row.map { ["text": $0.text, "callback_data": $0.callbackData] }
            }
            body["reply_markup"] = ["inline_keyboard": keyboard]
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await sendSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SendError.networkError(statusCode: 0)
        }

        guard httpResponse.statusCode == 200 else {
            let desc = parseErrorDescription(from: data) ?? "HTTP \(httpResponse.statusCode)"
            logger.error("Telegram sendMessage failed: \(desc)")
            throw SendError.telegramApiError(description: desc)
        }

        logger.info("Telegram sendMessage success")
    }

    // MARK: - 업데이트 롱폴링 (원격 명령어 / 인라인 버튼 수신)

    func getUpdates(offset: Int?, timeout: Int = 20) async throws -> [TelegramUpdate] {
        guard let token = KeychainHelper.shared.readToken(), !token.isEmpty else {
            throw SendError.tokenNotConfigured
        }

        var components = URLComponents(string: "\(baseURL)/bot\(token)/getUpdates")
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "timeout", value: "\(timeout)"),
            URLQueryItem(name: "allowed_updates", value: "[\"message\",\"callback_query\"]")
        ]
        if let offset {
            queryItems.append(URLQueryItem(name: "offset", value: "\(offset)"))
        }
        components?.queryItems = queryItems

        guard let url = components?.url else {
            throw SendError.telegramApiError(description: "잘못된 URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = TimeInterval(timeout + 15)

        let (data, response) = try await pollingSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SendError.networkError(statusCode: 0)
        }

        guard httpResponse.statusCode == 200 else {
            let desc = parseErrorDescription(from: data) ?? "HTTP \(httpResponse.statusCode)"
            if httpResponse.statusCode == 409 {
                throw SendError.networkError(statusCode: 409)
            }
            throw SendError.telegramApiError(description: desc)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["result"] as? [[String: Any]] else {
            return []
        }

        return results.compactMap { parseUpdate($0) }
    }

    // MARK: - 인라인 버튼 콜백 응답

    func answerCallbackQuery(callbackQueryId: String, text: String?) async throws {
        guard let token = KeychainHelper.shared.readToken(), !token.isEmpty else {
            throw SendError.tokenNotConfigured
        }

        let urlString = "\(baseURL)/bot\(token)/answerCallbackQuery"
        guard let url = URL(string: urlString) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = ["callback_query_id": callbackQueryId]
        if let text {
            body["text"] = text
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        _ = try? await sendSession.data(for: request)
    }

    // MARK: - 연결 테스트 (Bot 이름 반환)

    func testConnection(token: String) async throws -> String {
        let urlString = "\(baseURL)/bot\(token)/getMe"
        guard let url = URL(string: urlString) else {
            throw SendError.telegramApiError(description: "잘못된 URL")
        }

        let (data, response) = try await sendSession.data(from: url)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw SendError.telegramApiError(description: "Bot Token이 유효하지 않습니다")
        }

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let result = json["result"] as? [String: Any],
           let username = result["username"] as? String {
            return "@\(username)"
        }
        return "연결 성공"
    }

    // MARK: - Private Helpers

    private func buildMultipartBody(
        imageData: Data,
        chatId: String,
        caption: String,
        boundary: String
    ) -> Data {
        var body = Data()
        let crlf = "\r\n"

        func appendField(_ name: String, value: String) {
            body.append("--\(boundary)\(crlf)")
            body.append("Content-Disposition: form-data; name=\"\(name)\"\(crlf)\(crlf)")
            body.append("\(value)\(crlf)")
        }

        appendField("chat_id", value: chatId)
        appendField("caption", value: caption)
        appendField("disable_notification", value: "true")

        // 이미지 파트
        body.append("--\(boundary)\(crlf)")
        body.append("Content-Disposition: form-data; name=\"photo\"; filename=\"screenshot.jpg\"\(crlf)")
        body.append("Content-Type: image/jpeg\(crlf)\(crlf)")
        body.append(imageData)
        body.append("\(crlf)--\(boundary)--\(crlf)")

        return body
    }

    private func formatCaption() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "ko_KR")
        return formatter.string(from: Date())
    }

    private func parseErrorDescription(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let description = json["description"] as? String
        else { return nil }
        return description
    }

    private func parseUpdate(_ dict: [String: Any]) -> TelegramUpdate? {
        guard let updateId = dict["update_id"] as? Int else { return nil }

        if let callback = dict["callback_query"] as? [String: Any],
           let callbackId = callback["id"] as? String {
            let data = callback["data"] as? String
            let message = callback["message"] as? [String: Any]
            let chat = message?["chat"] as? [String: Any]
            let chatId = extractChatId(from: chat)
            return TelegramUpdate(
                updateId: updateId,
                chatId: chatId,
                messageText: nil,
                messageDate: nil,
                callbackQueryId: callbackId,
                callbackData: data
            )
        }

        if let message = dict["message"] as? [String: Any] {
            let chat = message["chat"] as? [String: Any]
            let chatId = extractChatId(from: chat)
            let text = message["text"] as? String
            let date: Date? = (message["date"] as? TimeInterval).map { Date(timeIntervalSince1970: $0) }
            return TelegramUpdate(
                updateId: updateId,
                chatId: chatId,
                messageText: text,
                messageDate: date,
                callbackQueryId: nil,
                callbackData: nil
            )
        }

        return TelegramUpdate(
            updateId: updateId,
            chatId: nil,
            messageText: nil,
            messageDate: nil,
            callbackQueryId: nil,
            callbackData: nil
        )
    }

    private func extractChatId(from chat: [String: Any]?) -> String? {
        guard let raw = chat?["id"] else { return nil }
        if let intId = raw as? Int64 { return String(intId) }
        if let intId = raw as? Int { return String(intId) }
        if let numId = raw as? NSNumber { return numId.stringValue }
        if let strId = raw as? String { return strId }
        return nil
    }
}

// MARK: - Data 편의 확장

private extension Data {
    mutating func append(_ string: String) {
        if let data = string.data(using: .utf8) {
            append(data)
        }
    }
}
