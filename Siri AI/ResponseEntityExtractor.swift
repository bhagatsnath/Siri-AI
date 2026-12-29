import Combine
import CoreLocation
import Foundation
import MapKit

// iPHONE app target only.
// Completely separate Gemini API process that runs AFTER a final response is generated
// to extract structured dates/events and locations from that response text.

// MARK: - Extracted Data Models
nonisolated struct ExtractedEntities: Codable, Equatable, Hashable, Sendable {
    var locations: [ExtractedLocation]
    var dates: [ExtractedDateEvent]
    var links: [ExtractedWebLink]

    init(locations: [ExtractedLocation], dates: [ExtractedDateEvent], links: [ExtractedWebLink] = []) {
        self.locations = locations
        self.dates = dates
        self.links = links
    }

    private enum CodingKeys: String, CodingKey { case locations, dates, links }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        locations = try container.decode([ExtractedLocation].self, forKey: .locations)
        dates = try container.decode([ExtractedDateEvent].self, forKey: .dates)
        links = try container.decodeIfPresent([ExtractedWebLink].self, forKey: .links) ?? []
    }

    static let empty = ExtractedEntities(locations: [], dates: [])

    var isEmpty: Bool {
        locations.isEmpty && dates.isEmpty && links.isEmpty
    }
}

nonisolated struct ExtractedWebLink: Codable, Identifiable, Equatable, Hashable, Sendable {
    let url: URL
    var id: URL { url }

    /// Scan the displayed response locally so links do not depend on a second model
    /// reproducing them or on the extraction API succeeding.
    static func scan(_ response: String) -> [Self] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        let range = NSRange(response.startIndex..<response.endIndex, in: response)
        var seen = Set<URL>()
        return detector.matches(in: response, range: range).compactMap { match in
            guard let url = match.url,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let host = url.host, !host.isEmpty,
                  seen.insert(url).inserted else { return nil }
            return Self(url: url)
        }
    }
}

nonisolated struct ExtractedLocation: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(normalizedName)|\(normalizedQuery)"
    }

    let name: String
    let address: String?
    let searchQuery: String
    let context: String?
    var latitude: Double?
    var longitude: Double?
    var resolvedName: String?
    var resolvedAddress: String?

    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var displayAddress: String? {
        if let resolvedAddress, !resolvedAddress.isEmpty { return resolvedAddress }
        if let address, !address.isEmpty { return address }
        return nil
    }

    var mapSearchURL: URL? {
        var components = URLComponents(string: "http://maps.apple.com/")
        let query = displayAddress.map { "\(name), \($0)" } ?? searchQuery
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        return components?.url
    }
}

nonisolated struct ExtractedDateEvent: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String {
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(normalizedTitle)|\(startISO8601)"
    }

    let title: String
    let startISO8601: String
    let endISO8601: String?
    let isAllDay: Bool
    let location: String?
    let notes: String?

    var startDate: Date? {
        ExtractedDateParser.parse(startISO8601, preferAllDay: isAllDay)
    }

    var endDate: Date? {
        guard let start = startDate else { return nil }
        if isAllDay {
            if let endISO8601, let parsedEnd = ExtractedDateParser.parse(endISO8601, preferAllDay: true),
               parsedEnd >= start {
                return parsedEnd
            }
            return start
        }
        if let endISO8601, let parsedEnd = ExtractedDateParser.parse(endISO8601, preferAllDay: false),
           parsedEnd > start {
            return parsedEnd
        }
        return start.addingTimeInterval(3600)
    }

    var formattedRange: String {
        guard let start = startDate else { return startISO8601 }
        if isAllDay {
            if let end = endDate, !Calendar.current.isDate(start, inSameDayAs: end) {
                return "\(start.formatted(date: .abbreviated, time: .omitted)) – \(end.formatted(date: .abbreviated, time: .omitted)) · All day"
            }
            return "\(start.formatted(date: .abbreviated, time: .omitted)) · All day"
        }
        if let end = endDate {
            if Calendar.current.isDate(start, inSameDayAs: end) {
                return "\(start.formatted(date: .abbreviated, time: .shortened)) – \(end.formatted(date: .omitted, time: .shortened))"
            }
            return "\(start.formatted(date: .abbreviated, time: .shortened)) – \(end.formatted(date: .abbreviated, time: .shortened))"
        }
        return start.formatted(date: .abbreviated, time: .shortened)
    }

    var monthBadge: String {
        guard let start = startDate else { return "DATE" }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM"
        return formatter.string(from: start).uppercased()
    }

    var dayBadge: String {
        guard let start = startDate else { return "--" }
        let day = Calendar.current.component(.day, from: start)
        return String(day)
    }
}

// MARK: - Resilient ISO-8601 Date Parser
nonisolated enum ExtractedDateParser {
    static func parse(_ raw: String, preferAllDay: Bool) -> Date? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        // Date-only format (YYYY-MM-DD)
        if value.count == 10 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd"
            if let date = formatter.date(from: value) {
                return Calendar.current.startOfDay(for: date)
            }
        }

        // Standard ISO 8601 with fractional seconds
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return preferAllDay ? Calendar.current.startOfDay(for: date) : date
        }

        // Standard ISO 8601 with timezone offset or Z
        let internet = ISO8601DateFormatter()
        internet.formatOptions = [.withInternetDateTime]
        if let date = internet.date(from: value) {
            return preferAllDay ? Calendar.current.startOfDay(for: date) : date
        }

        // Local date-time fallbacks (without timezone offset)
        let localFormats = [
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm"
        ]
        for format in localFormats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return preferAllDay ? Calendar.current.startOfDay(for: date) : date
            }
        }

        return nil
    }
}

// MARK: - Separate Gemini Extraction API Client
/// Makes its own independent Gemini API call (no conversation history, no tools,
/// structured JSON schema output) solely to extract dates and locations from a final response.
final class ResponseEntityExtractor {
    private static let extractionTimeoutSeconds: TimeInterval = 15
    private static let maxOutputTokens = 1024

    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = Self.extractionTimeoutSeconds
        config.timeoutIntervalForResource = Self.extractionTimeoutSeconds + 5
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    /// Calls Gemini in a completely separate request to extract locations and dates from `responseText`.
    func extract(from responseText: String) async throws -> ExtractedEntities {
        let trimmed = responseText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        let key = AppConfiguration.geminiAPIKey
        guard !key.isEmpty, key != "YOUR_GEMINI_API_KEY" else { throw AssistantError.missingAPIKey }
        guard let url = AppConfiguration.generateContentURL else { throw AssistantError.invalidURL }

        let now = Date()
        let timeZone = TimeZone.current
        let formattedNow = now.formatted(date: .complete, time: .shortened)
        let offsetFormatter = ISO8601DateFormatter()
        offsetFormatter.timeZone = timeZone
        offsetFormatter.formatOptions = [.withInternetDateTime]
        let nowISO = offsetFormatter.string(from: now)

        let systemPrompt = """
        You are an entity extraction engine. Read the provided assistant response text and extract \
        ONLY concrete real-world locations and actionable/specific calendar dates or events mentioned in it. \
        Reference local time: \(formattedNow) (\(nowISO)), time zone \(timeZone.identifier). \
        Rules for locations: \
        - Include specific places, venues, restaurants, landmarks, parks, museums, stores, airports, \
          street addresses, neighborhoods, or cities explicitly mentioned in the text. \
        - Exclude vague/generic words like "home", "nearby", "online", or "here" unless tied to a named place. \
        - Set searchQuery to a concise Apple Maps search query including city/region if known for disambiguation. \
        - Deduplicate locations referring to the same place. \
        Rules for dates: \
        - Include specific dates, appointments, events, deadlines, flights, reservations, trips, holidays, \
          or scheduled occurrences mentioned in the text. \
        - Resolve relative dates (like "tomorrow", "next Friday", "this Saturday at 7 PM") using the reference local time. \
        - For dates without a specific time, set isAllDay to true and use YYYY-MM-DD format for startISO8601. \
        - For timed events, set isAllDay to false and use ISO 8601 format with the local timezone offset (e.g. 2026-12-26T15:00:00-05:00). \
        - Include endISO8601 only if an end time/date or duration is stated or clearly implied. \
        - Do not invent dates or locations that are not mentioned in the response. \
        - If none are found, return empty arrays.
        """

        let responseSchema: [String: Any] = [
            "type": "OBJECT",
            "properties": [
                "locations": [
                    "type": "ARRAY",
                    "description": "Specific real-world locations mentioned in the response.",
                    "items": [
                        "type": "OBJECT",
                        "properties": [
                            "name": [
                                "type": "STRING",
                                "description": "Short display name of the place."
                            ],
                            "address": [
                                "type": "STRING",
                                "description": "Street address or city/region if stated in the response."
                            ],
                            "searchQuery": [
                                "type": "STRING",
                                "description": "Query optimized for Apple MapKit search, including city/region when known."
                            ],
                            "context": [
                                "type": "STRING",
                                "description": "Short context from the response describing this location."
                            ]
                        ],
                        "required": ["name", "searchQuery"]
                    ]
                ],
                "dates": [
                    "type": "ARRAY",
                    "description": "Specific calendar dates, events, appointments, or deadlines mentioned in the response.",
                    "items": [
                        "type": "OBJECT",
                        "properties": [
                            "title": [
                                "type": "STRING",
                                "description": "Concise event title suitable for Apple Calendar."
                            ],
                            "startISO8601": [
                                "type": "STRING",
                                "description": "Start date/time in ISO 8601 format (YYYY-MM-DD for all-day, or YYYY-MM-DDTHH:mm:ss±HH:MM for timed)."
                            ],
                            "endISO8601": [
                                "type": "STRING",
                                "description": "Optional end date/time in ISO 8601 format."
                            ],
                            "isAllDay": [
                                "type": "BOOLEAN",
                                "description": "True if no specific time is specified."
                            ],
                            "location": [
                                "type": "STRING",
                                "description": "Optional location/venue name associated with the event."
                            ],
                            "notes": [
                                "type": "STRING",
                                "description": "Brief relevant detail from the response."
                            ]
                        ],
                        "required": ["title", "startISO8601", "isAllDay"]
                    ]
                ]
            ],
            "required": ["locations", "dates"]
        ]

        let payload: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": systemPrompt]]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": "Extract all dates/events and locations from this final assistant response:\n\n\(trimmed)"]]
                ]
            ],
            "generationConfig": [
                "temperature": 0.0,
                "maxOutputTokens": Self.maxOutputTokens,
                "responseMimeType": "application/json",
                "responseSchema": responseSchema
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AssistantError.apiError(statusCode: status, message: "Entity extraction request failed.")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidate = (json["candidates"] as? [[String: Any]])?.first,
              let content = candidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw AssistantError.invalidResponse
        }

        let rawText = parts
            .filter { $0["thought"] as? Bool != true }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let cleanedJSON = Self.stripCodeFences(rawText)
        guard let jsonData = cleanedJSON.data(using: .utf8) else {
            return .empty
        }

        let rawEntities = try JSONDecoder().decode(RawExtractionPayload.self, from: jsonData)
        return Self.normalize(rawEntities)
    }

    /// Resolves extracted locations to coordinates and canonical addresses using Apple MapKit.
    func resolveLocations(_ locations: [ExtractedLocation]) async -> [ExtractedLocation] {
        guard !locations.isEmpty else { return [] }

        return await withTaskGroup(of: (Int, ExtractedLocation).self) { group in
            for (index, location) in locations.enumerated() {
                group.addTask {
                    if location.coordinate != nil {
                        return (index, location)
                    }
                    let resolved = await Self.resolveSingleLocation(location)
                    return (index, resolved)
                }
            }

            var results = locations
            for await (index, resolved) in group {
                results[index] = resolved
            }
            return results
        }
    }

    private static func resolveSingleLocation(_ location: ExtractedLocation) async -> ExtractedLocation {
        let candidates = [location.searchQuery, location.address, location.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for query in candidates {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            if let response = try? await MKLocalSearch(request: request).start(),
               let item = response.mapItems.first {
                var updated = location
                updated.latitude = item.location.coordinate.latitude
                updated.longitude = item.location.coordinate.longitude
                updated.resolvedName = item.name
                updated.resolvedAddress = formattedAddress(for: item)
                return updated
            }
        }
        return location
    }

    private static func formattedAddress(for item: MKMapItem) -> String? {
        if let full = item.addressRepresentations?.fullAddress(includingRegion: true, singleLine: true),
           !full.isEmpty {
            return full
        }
        if let full = item.address?.fullAddress, !full.isEmpty {
            return full.replacingOccurrences(of: "\n", with: ", ")
        }
        if let short = item.address?.shortAddress, !short.isEmpty {
            return short
        }
        return nil
    }

    private static func stripCodeFences(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasPrefix("```") {
            if let firstNewline = result.firstIndex(of: "\n") {
                result = String(result[result.index(after: firstNewline)...])
            }
            if result.hasSuffix("```") {
                result = String(result.dropLast(3))
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalize(_ raw: RawExtractionPayload) -> ExtractedEntities {
        var seenLocations = Set<String>()
        var locations: [ExtractedLocation] = []
        for item in raw.locations {
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let searchQuery = item.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let location = ExtractedLocation(
                name: name,
                address: nonEmpty(item.address),
                searchQuery: searchQuery.isEmpty ? name : searchQuery,
                context: nonEmpty(item.context)
            )
            if seenLocations.insert(location.id).inserted {
                locations.append(location)
            }
        }

        var seenDates = Set<String>()
        var dates: [ExtractedDateEvent] = []
        for item in raw.dates {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let start = item.startISO8601.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !start.isEmpty else { continue }
            let event = ExtractedDateEvent(
                title: title,
                startISO8601: start,
                endISO8601: nonEmpty(item.endISO8601),
                isAllDay: item.isAllDay,
                location: nonEmpty(item.location),
                notes: nonEmpty(item.notes)
            )
            // Keep only entries whose date string can be parsed into a real Date for Apple Calendar.
            guard event.startDate != nil else { continue }
            if seenDates.insert(event.id).inserted {
                dates.append(event)
            }
        }

        return ExtractedEntities(locations: locations, dates: dates)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private nonisolated struct RawExtractionPayload: Decodable, Sendable {
        struct RawLocation: Decodable, Sendable {
            let name: String
            let address: String?
            let searchQuery: String
            let context: String?
        }

        struct RawDateEvent: Decodable, Sendable {
            let title: String
            let startISO8601: String
            let endISO8601: String?
            let isAllDay: Bool
            let location: String?
            let notes: String?
        }

        let locations: [RawLocation]
        let dates: [RawDateEvent]
    }
}

// MARK: - Persistence & Reactive State Store
/// Keeps extracted dates/locations completely separate from ChatTurn so WatchConnectivity
/// payloads and existing watch_chats.json remain unaffected.
@MainActor
final class EntityExtractionStore: ObservableObject {
    static let shared = EntityExtractionStore()

    @Published private(set) var entries: [String: ExtractedEntities] = [:]
    @Published private(set) var extractingKeys: Set<String> = []
    @Published private(set) var addedEventKeys: Set<String> = []

    private let extractor = ResponseEntityExtractor()
    private let fileURL = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("response_entities.json")
    private let addedEventsKey = "addedExtractedCalendarEventKeys"

    private init() {
        load()
    }

    nonisolated static func storageKey(chatID: UUID, turnIndex: Int) -> String {
        "\(chatID.uuidString):\(turnIndex)"
    }

    nonisolated static func eventAddedKey(chatID: UUID, turnIndex: Int, eventID: String) -> String {
        "\(storageKey(chatID: chatID, turnIndex: turnIndex))|\(eventID)"
    }

    func entities(forChatID chatID: UUID, turnIndex: Int) -> ExtractedEntities? {
        entries[Self.storageKey(chatID: chatID, turnIndex: turnIndex)]
    }

    func isExtracting(chatID: UUID, turnIndex: Int) -> Bool {
        extractingKeys.contains(Self.storageKey(chatID: chatID, turnIndex: turnIndex))
    }

    func isEventAdded(chatID: UUID, turnIndex: Int, eventID: String) -> Bool {
        addedEventKeys.contains(Self.eventAddedKey(chatID: chatID, turnIndex: turnIndex, eventID: eventID))
    }

    func markEventAdded(chatID: UUID, turnIndex: Int, eventID: String) {
        addedEventKeys.insert(Self.eventAddedKey(chatID: chatID, turnIndex: turnIndex, eventID: eventID))
        UserDefaults.standard.set(Array(addedEventKeys), forKey: addedEventsKey)
    }

    /// Runs the separate Gemini entity extraction API call, resolves MapKit coordinates,
    /// and caches the result. Failures are logged and ignored so chat replies are never blocked.
    @discardableResult
    func extractAndStore(for responseText: String, chatID: UUID, turnIndex: Int) async -> ExtractedEntities? {
        let key = Self.storageKey(chatID: chatID, turnIndex: turnIndex)
        guard !extractingKeys.contains(key) else { return nil }
        let trimmed = responseText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let links = ExtractedWebLink.scan(trimmed)
        if var existing = entries[key] {
            // Also upgrade cached replies from before link previews were supported.
            if existing.links != links {
                existing.links = links
                entries[key] = existing
                save()
            }
            return existing
        }

        extractingKeys.insert(key)
        defer { extractingKeys.remove(key) }

        // Show links immediately, even if the separate Gemini request fails.
        if !links.isEmpty {
            entries[key] = ExtractedEntities(locations: [], dates: [], links: links)
        }

        do {
            var extracted = try await extractor.extract(from: trimmed)
            extracted.links = links
            guard !extracted.isEmpty else {
                entries[key] = .empty
                save()
                return .empty
            }

            // Persist immediately so dates and location chips appear right away,
            // then populate resolved MapKit coordinates right after.
            entries[key] = extracted
            save()

            if !extracted.locations.isEmpty {
                let resolved = await extractor.resolveLocations(extracted.locations)
                extracted.locations = resolved
                entries[key] = extracted
                save()
            }

            return extracted
        } catch {
            print("ENTITY_EXTRACTION error:", error.localizedDescription)
            if entries[key] != nil { save() }
            return entries[key]
        }
    }

    func removeExtractions(forChatID chatID: UUID) {
        let prefix = "\(chatID.uuidString):"
        let originalCount = entries.count
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
        if entries.count != originalCount { save() }

        let beforeEvents = addedEventKeys.count
        addedEventKeys = addedEventKeys.filter { !$0.hasPrefix(prefix) }
        if addedEventKeys.count != beforeEvents {
            UserDefaults.standard.set(Array(addedEventKeys), forKey: addedEventsKey)
        }
    }

    private func load() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: ExtractedEntities].self, from: data) {
            entries = decoded
        }
        if let savedKeys = UserDefaults.standard.stringArray(forKey: addedEventsKey) {
            addedEventKeys = Set(savedKeys)
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
