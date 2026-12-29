import Foundation

#if os(iOS)
/// Multimodal attachment payload sent to Gemini's generateContent endpoint (iPhone only).
nonisolated struct GeminiInlineMedia: Sendable {
    let mimeType: String
    let data: Data
    let displayName: String?
    let extractedText: String?

    var asGeminiPart: [String: Any] {
        if let extractedText, !extractedText.isEmpty {
            let label = displayName.map { "Attached file: \($0)" } ?? "Attached file"
            return ["text": "[\(label)]\n\n\(extractedText)"]
        }
        return [
            "inlineData": [
                "mimeType": mimeType,
                "data": data.base64EncodedString()
            ]
        ]
    }
}
#endif

final class GeminiService {
    private static let webSearchToolName = "web_search"
    private static let appleMapsToolName = "apple_maps"
    private static let calendarToolName = "apple_calendar"

    private let session: URLSession
    private var weather: WeatherReport?
    private(set) var sources: [AnswerSource] = []
    private(set) var toolInvocations: [ToolInvocation] = []

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = AppConfiguration.requestTimeoutSeconds
        config.timeoutIntervalForResource = AppConfiguration.requestTimeoutSeconds + 5
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    /// Sends the earlier conversation plus the new question and returns the plain-text answer.
    /// The Gemini API is stateless, so the full history is sent with every request.
    func generateResponse(history: [ChatTurn], prompt: String) async throws -> String {
        let question = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw AssistantError.emptyInput }

        let key = AppConfiguration.geminiAPIKey
        guard !key.isEmpty, key != "YOUR_GEMINI_API_KEY" else { throw AssistantError.missingAPIKey }
        guard let url = AppConfiguration.generateContentURL else { throw AssistantError.invalidURL }

        weather = nil
        var contents: [[String: Any]] = (history + [ChatTurn(role: "user", text: question)])
            .map { ["role": $0.role, "parts": [["text": $0.text]]] }

        return try await performConversation(contents: &contents, key: key, url: url)
    }

    #if os(iOS)
    /// Multimodal variant (iPhone only): sends images/PDFs via `inlineData` and text-extracted
    /// documents as labeled text parts alongside the conversation history and prompt.
    func generateResponse(
        history: [ChatTurn],
        prompt: String,
        attachments: [GeminiInlineMedia],
        historyAttachments: [Int: [GeminiInlineMedia]] = [:]
    ) async throws -> String {
        let question = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty || !attachments.isEmpty else { throw AssistantError.emptyInput }

        let key = AppConfiguration.geminiAPIKey
        guard !key.isEmpty, key != "YOUR_GEMINI_API_KEY" else { throw AssistantError.missingAPIKey }
        guard let url = AppConfiguration.generateContentURL else { throw AssistantError.invalidURL }

        weather = nil
        var contents: [[String: Any]] = []
        contents.reserveCapacity(history.count + 1)

        for (index, turn) in history.enumerated() {
            var parts: [[String: Any]] = []
            if turn.role == "user", let media = historyAttachments[index], !media.isEmpty {
                parts.append(contentsOf: media.map(\.asGeminiPart))
            }
            if !turn.text.isEmpty {
                parts.append(["text": turn.text])
            }
            if !parts.isEmpty {
                contents.append(["role": turn.role, "parts": parts])
            }
        }

        var currentParts: [[String: Any]] = attachments.map(\.asGeminiPart)
        if !question.isEmpty {
            currentParts.append(["text": question])
        }
        contents.append(["role": "user", "parts": currentParts])

        return try await performConversation(contents: &contents, key: key, url: url)
    }
    #endif

    private func performConversation(
        contents: inout [[String: Any]],
        key: String,
        url: URL
    ) async throws -> String {
        sources = []
        toolInvocations = []
        let declarations = Self.toolDeclarations()

        // Each round is one Gemini call. Gemini may emit one or more tool calls per round
        // (e.g. web_search + apple_maps together, or search_places followed by get_route).
        for round in 0...AppConfiguration.maxToolRounds {
            let allowTools = round < AppConfiguration.maxToolRounds
            let content = try await send(
                contents,
                key: key,
                url: url,
                declarations: declarations,
                allowTools: allowTools
            )
            let parts = content["parts"] as? [[String: Any]] ?? []
            let calls = parts.compactMap { $0["functionCall"] as? [String: Any] }

            if calls.isEmpty {
                let text = parts
                    .filter { $0["thought"] as? Bool != true }
                    .compactMap { $0["text"] as? String }
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw AssistantError.invalidResponse }
                let answer = sanitizePlainText(text)
                if let weather { WeatherHandoff.put(weather, for: answer) }
                return answer
            }

            // Send Gemini's turn back unchanged: it carries the thought signature.
            contents.append(content)
            var replies: [[String: Any]] = []
            for call in calls {
                let name = call["name"] as? String ?? ""
                let args = call["args"] as? [String: Any]
                toolInvocations.append(ToolInvocation(name: name,
                    tavilyQuery: name == Self.webSearchToolName ? args?["query"] as? String : nil))
                var reply: [String: Any] = [
                    "name": name,
                    "response": try await runTool(name: name, call: call)
                ]
                if let id = call["id"] { reply["id"] = id }
                replies.append(["functionResponse": reply])
            }
            contents.append(["role": "user", "parts": replies])
        }
        throw AssistantError.invalidResponse
    }

    // MARK: - Tool registry & dispatch
    private static func toolDeclarations() -> [[String: Any]] {
        var declarations: [[String: Any]] = []

        if AppConfiguration.isSearchEnabled {
            declarations.append([
                "name": webSearchToolName,
                "description": "Search the web for current, recent, news, or uncertain information. Can be combined with apple_maps when both live info and location/route data are needed.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "query": [
                            "type": "STRING",
                            "description": "A short, self-contained keyword search query."
                        ]
                    ],
                    "required": ["query"]
                ]
            ])
        }

        if AppConfiguration.isMapsEnabled {
            declarations.append([
                "name": appleMapsToolName,
                "description": "Look up places, addresses, coordinates, nearby points of interest, or calculate routes and travel time using Apple MapKit. Can be called alongside web_search or chained (search_places then get_route).",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "action": [
                            "type": "STRING",
                            "enum": ["search_places", "get_route"],
                            "description": "Use 'search_places' to find place details and addresses, or 'get_route' to compute directions, distance, and travel time between two places."
                        ],
                        "query": [
                            "type": "STRING",
                            "description": "For 'search_places': place name, address, or category (e.g. 'coffee shops', 'CN Tower')."
                        ],
                        "near": [
                            "type": "STRING",
                            "description": "Optional for 'search_places': city, neighborhood, address, or 'current_location' to bias results near a spot."
                        ],
                        "max_results": [
                            "type": "INTEGER",
                            "description": "Optional for 'search_places': number of places to return (1-8, default 5)."
                        ],
                        "origin": [
                            "type": "STRING",
                            "description": "For 'get_route': starting place/address, or 'current_location' to use the device's current GPS location."
                        ],
                        "destination": [
                            "type": "STRING",
                            "description": "For 'get_route': destination place name or address."
                        ],
                        "transport_type": [
                            "type": "STRING",
                            "enum": ["driving", "walking", "transit", "cycling"],
                            "description": "Optional for 'get_route': travel mode (default 'driving'). Note: 'transit' returns ETA and distance estimates only."
                        ]
                    ],
                    "required": ["action"]
                ]
            ])
        }

        declarations.append([
            "name": "apple_weather",
            "description": "Current conditions, hourly and 10-day forecast from Open-Meteo. Always use this instead of web_search for weather.",
            "parameters": [
                "type": "OBJECT",
                "properties": ["place": ["type": "STRING", "description": "City or place. Omit for the user's current location."]]
            ]
        ])

        declarations.append([
            "name": calendarToolName,
            "description": "Read Apple Calendar events overlapping a time range across all calendars. Use for questions about the user's schedule, availability or events. Requires calendar read permission.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "from_date": ["type": "STRING", "description": "Inclusive start as an ISO 8601 timestamp with timezone offset."],
                    "to_date": ["type": "STRING", "description": "Exclusive end as an ISO 8601 timestamp with timezone offset."]
                ],
                "required": ["from_date", "to_date"]
            ]
        ])

        return declarations
    }

    /// Runs one tool call strictly matched by declared name. Failures are returned to Gemini.
    private func runTool(name: String, call: [String: Any]) async throws -> [String: Any] {
        switch name {
        case Self.webSearchToolName:
            guard AppConfiguration.isSearchEnabled else {
                return ["error": "Web search is currently disabled."]
            }
            return try await runSearch(call)

        case Self.appleMapsToolName:
            guard AppConfiguration.isMapsEnabled else {
                return ["error": "Apple Maps lookup is currently disabled."]
            }
            return try await runMapsLookup(call)

        case "apple_weather":
            do {
                let report = try await WeatherTool.report(place: (call["args"] as? [String: Any])?["place"] as? String)
                weather = report
                return WeatherTool.summary(report)
            } catch {
                try Task.checkCancellation()
                print("WEATHER error:", error)
                return ["error": "Weather is unavailable: \(error.localizedDescription)"]
            }

        case Self.calendarToolName:
            guard let args = call["args"] as? [String: Any],
                  let from = Self.parseCalendarDate(args["from_date"] as? String),
                  let to = Self.parseCalendarDate(args["to_date"] as? String),
                  from < to else {
                return ["error": "Provide valid ISO 8601 timestamps with timezone offsets and from_date before to_date."]
            }
            do {
                let events = try await CalendarReadService.shared.readEvents(from: from, to: to)
                return ["events": events, "count": events.count]
            } catch {
                try Task.checkCancellation()
                return ["error": error.localizedDescription]
            }

        default:
            print("UNKNOWN tool call:", name)
            return ["error": "Unknown tool '\(name)'."]
        }
    }

    private static func parseCalendarDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    /// Runs one Tavily search. A failed search is reported to Gemini instead of ending the request.
    private func runSearch(_ call: [String: Any]) async throws -> [String: Any] {
        guard let args = call["args"] as? [String: Any],
              let query = args["query"] as? String, !query.isEmpty else {
            return ["error": "Missing search query."]
        }
        print("TAVILY query:", query)
        do {
            let results = try await TavilyService().search(query)
            for result in results {
                addSource(urlString: result["url"], title: result["title"], provider: .tavily)
            }
            return ["results": results]
        } catch {
            try Task.checkCancellation()
            return ["error": "Search failed. Say you could not check the latest information."]
        }
    }

    /// Runs one Apple MapKit lookup (place search or route calculation).
    private func runMapsLookup(_ call: [String: Any]) async throws -> [String: Any] {
        guard let args = call["args"] as? [String: Any] else {
            return ["error": "Missing apple_maps arguments."]
        }
        print("MAPKIT args:", args)
        do {
            return try await MapKitService().execute(args: args)
        } catch {
            try Task.checkCancellation()
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return ["error": detail]
        }
    }

    /// One generateContent request. Returns the model's content exactly as received.
    private func send(
        _ contents: [[String: Any]],
        key: String,
        url: URL,
        declarations: [[String: Any]],
        allowTools: Bool
    ) async throws -> [String: Any] {
        let now = ISO8601DateFormatter().string(from: Date())
        let timeZone = TimeZone.current.identifier
        let today = Date().formatted(date: .complete, time: .omitted)
        var payload: [String: Any] = [
            "systemInstruction": ["parts": [["text": AppConfiguration.systemInstruction + " Today is \(today). Current UTC time is \(now). User time zone is \(timeZone)."]]],
            "contents": contents,
            "generationConfig": [
                "temperature": AppConfiguration.temperature,
                "maxOutputTokens": AppConfiguration.maxOutputTokens
            ]
        ]
        if !declarations.isEmpty {
            payload["tools"] = [["functionDeclarations": declarations]]
            // On the last round, force a written answer.
            payload["toolConfig"] = ["functionCallingConfig": ["mode": allowTools ? "AUTO" : "NONE"]]
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError {
            switch urlError.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw AssistantError.timeout
            default: throw AssistantError.networkFailure(urlError.localizedDescription)
            }
        }

        guard let http = response as? HTTPURLResponse else { throw AssistantError.invalidResponse }
        let decoded = try? JSONDecoder().decode(GeminiResponse.self, from: data)

        guard (200...299).contains(http.statusCode) else {
            let message = decoded?.error?.message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw AssistantError.apiError(statusCode: http.statusCode, message: message)
        }

        if let reason = decoded?.promptFeedback?.blockReason {
            throw AssistantError.blocked(reason)
        }

        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let candidate = (json?["candidates"] as? [[String: Any]])?.first,
              let content = candidate["content"] as? [String: Any] else {
            throw AssistantError.invalidResponse
        }
        // Gemini only supplies web sources when its response includes grounding
        // or citation metadata. Do not infer citations from the answer text.
        let grounding = candidate["groundingMetadata"] as? [String: Any]
        for chunk in grounding?["groundingChunks"] as? [[String: Any]] ?? [] {
            for key in ["web", "retrievedContext"] {
                if let source = chunk[key] as? [String: Any] {
                    addSource(urlString: source["uri"] as? String,
                              title: source["title"] as? String, provider: .gemini)
                }
            }
        }
        let citations = candidate["citationMetadata"] as? [String: Any]
        for citation in citations?["citationSources"] as? [[String: Any]] ?? [] {
            addSource(urlString: citation["uri"] as? String, title: nil, provider: .gemini)
        }
        return content
    }

    private func addSource(urlString: String?, title: String?, provider: AnswerSource.Provider) {
        guard let urlString, let url = URL(string: urlString),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty,
              !sources.contains(where: { $0.url == url }) else { return }
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        sources.append(AnswerSource(url: url, title: cleanTitle.flatMap { $0.isEmpty ? nil : $0 } ?? host,
                                    provider: provider))
    }

    /// Safety net in case the model slips Markdown through despite the system prompt.
    private func sanitizePlainText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "(?m)^\\s*(#{1,6}\\s+|[*-]\\s+)", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
