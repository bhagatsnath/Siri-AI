import Foundation

// Add this file to BOTH the watch app target and the iPhone app target.

/// Minimal client for Tavily's web search endpoint.
final class TavilyService {
    private enum SearchError: Error {
        case disabled
    }
    private static let includedDomains: [String] = [
        "reuters.com",
        "apnews.com",
        "bbc.com",
        "bbc.co.uk",
        "theguardian.com",
        "aljazeera.com",
        "dw.com",
        "france24.com",
        "news.sky.com",
        "cnn.com",
        "nbcnews.com",
        "cbsnews.com",
        "abcnews.com",
        "foxnews.com",
        "npr.org",
        "pbs.org",
        "nytimes.com",
        "washingtonpost.com",
        "wsj.com",
        "axios.com",
        "cbc.ca",
        "ctvnews.ca",
        "globalnews.ca",
        "theglobeandmail.com",
        "thestar.com",
        "nationalpost.com",
        "bloomberg.com",
        "cnbc.com",
        "ft.com",
        "forbes.com",
        "businessinsider.com",
        "economist.com",
        "x.com",
        "twitter.com",
        "espn.com",
        "nasa.gov",
        "nature.com",
        "wikipedia.org",
        "support.apple.com",
        "hollywoodreporter.com",
        "deadline.com",
        "ign.com",
        "imdb.com",
        "rottentomatoes.com",
        "developer.apple.com",
        "swift.org",
        "ai.google.dev",
        "developer.mozilla.org",
        "stackoverflow.com",
        "ouinfo.ca",
        "linkedin.com",
        "ca.indeed.com"
    ]

    private struct Response: Decodable {
        struct Result: Decodable {
            let title: String?
            let url: String?
            let content: String?
        }
        let results: [Result]
    }

    /// Returns the top results in a shape that can be handed straight back to Gemini.
    func search(_ query: String) async throws -> [[String: String]] {
        // Enforce the setting at the network boundary as well as in Gemini's
        // tool registry. A stale or unexpected function call cannot bypass it.
        guard AppConfiguration.isSearchEnabled else { throw SearchError.disabled }
        var request = URLRequest(url: URL(string: "https://api.tavily.com/search")!)
        request.httpMethod = "POST"
        request.timeoutInterval = AppConfiguration.searchTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(AppConfiguration.tavilyAPIKey)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "query": query,
            "search_depth": "basic",
            "max_results": 5,
            "include_domains": Self.includedDomains
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(status) else {
            print("TAVILY HTTP", status, String(decoding: data.prefix(300), as: UTF8.self))
            throw AssistantError.apiError(statusCode: status, message: "Web search failed.")
        }

        return try JSONDecoder().decode(Response.self, from: data).results.map {
            ["title": $0.title ?? "", "url": $0.url ?? "", "content": $0.content ?? ""]
        }
    }
}
