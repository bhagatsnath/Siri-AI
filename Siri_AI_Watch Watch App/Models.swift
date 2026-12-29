import Foundation

// MARK: - App State
enum AssistantState: Equatable {
    case idle
    case thinking
    case response(String)
    case error(AssistantError)
}

// MARK: - Errors
enum AssistantError: LocalizedError, Equatable {
    case emptyInput
    case missingAPIKey
    case invalidURL
    case networkFailure(String)
    case timeout
    case apiError(statusCode: Int, message: String)
    case blocked(String)
    case generationStopped(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "I didn't catch that. Tap the orb and try again."
        case .missingAPIKey:
            return "Add your Gemini API key in AppConfiguration.swift."
        case .invalidURL:
            return "Invalid Gemini API endpoint."
        case .networkFailure(let detail):
            return "Connection issue: \(detail)"
        case .timeout:
            return "The request timed out. Check your connection and retry."
        case .apiError(let code, let message):
            return "API error (\(code)): \(message)"
        case .blocked(let reason):
            return "Gemini declined to answer (\(reason))."
        case .generationStopped(let reason):
            switch reason {
            case "MAX_TOKENS":
                return "Gemini reached its output token limit before returning an answer. Try again."
            case "TOOL_LIMIT":
                return "Gemini finished the tool-call rounds without returning a written answer. Try again."
            case "SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "RECITATION":
                return "Gemini stopped the response due to a content filter (\(reason))."
            default:
                return "Gemini returned no answer (\(reason)). Try again."
            }
        case .invalidResponse:
            return "Received an empty or unreadable response from Gemini."
        }
    }
}

// NOTE: ChatTurn and ChatSession now live in SharedChat.swift (shared with the iPhone app).

// MARK: - Gemini Request
struct GeminiRequest: Encodable {
    let systemInstruction: GeminiContent
    let contents: [GeminiContent]
    let generationConfig: GeminiGenerationConfig
}

struct GeminiContent: Encodable {
    let role: String?
    let parts: [GeminiPart]
}

struct GeminiPart: Encodable {
    let text: String
}

struct GeminiGenerationConfig: Encodable {
    let temperature: Double
    let maxOutputTokens: Int
}

// MARK: - Gemini Response (all optional so partial replies still decode)
struct GeminiResponse: Decodable {
    let candidates: [GeminiCandidate]?
    let promptFeedback: GeminiPromptFeedback?
    let error: GeminiAPIErrorDetail?
}

struct GeminiCandidate: Decodable {
    let content: GeminiResponseContent?
    let finishReason: String?
}

struct GeminiResponseContent: Decodable {
    let parts: [GeminiResponsePart]?
}

struct GeminiResponsePart: Decodable {
    let text: String?
}

struct GeminiPromptFeedback: Decodable {
    let blockReason: String?
}

struct GeminiAPIErrorDetail: Decodable {
    let code: Int?
    let message: String?
    let status: String?
}
