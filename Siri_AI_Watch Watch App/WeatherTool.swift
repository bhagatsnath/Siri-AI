import CoreLocation
import Foundation
import MapKit

// BOTH the watch and iPhone app targets.

nonisolated struct WeatherReport: Codable, Hashable, Sendable {
    struct Hour: Codable, Hashable, Sendable { let date: Date; let temp: Double; let symbol: String; let rain: Double }
    struct Day: Codable, Hashable, Sendable { let date: Date; let low, high: Double; let symbol: String; let rain: Double }
    let place, timeZoneID, condition, symbol, windDirection: String
    let isDay: Bool
    let temp, feels, humidity, windKmh, pressureKPa, dewPoint: Double
    let uv: Int?
    let visibilityKm: Double?
    let sunrise, sunset: Date?
    let hours: [Hour]
    let days: [Day]
}

/// Carries a report from GeminiService to the reply's ChatTurn, so no caller has to change.
nonisolated enum WeatherHandoff {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: [String: WeatherReport] = [:]
    static func put(_ report: WeatherReport, for reply: String) { lock.withLock { pending[reply] = report } }
    static func take(for reply: String) -> WeatherReport? { lock.withLock { pending.removeValue(forKey: reply) } }
}

enum WeatherTool {
    struct Failure: LocalizedError { let errorDescription: String? }

    /// `place` nil or empty means the device's current location.
    static func report(place: String?) async throws -> WeatherReport {
        let location: CLLocation
        var name = "My Location"

        if let place, !place.isEmpty, place != "current_location" {
            let search = MKLocalSearch.Request()
            search.naturalLanguageQuery = place
            guard let item = try await MKLocalSearch(request: search).start().mapItems.first else {
                throw MapKitService.MapError.placeNotFound(place)
            }
            location = item.location
            name = item.name ?? place
        } else {
            location = try await CurrentLocationProvider.shared.currentLocation()
            if let request = MKReverseGeocodingRequest(location: location),
               let city = try? await request.mapItems.first?.addressRepresentations?.cityName {
                name = city
            }
        }

        var parts = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        parts.queryItems = [
            "latitude": String(format: "%.2f", location.coordinate.latitude),
            "longitude": String(format: "%.2f", location.coordinate.longitude),
            "current": "temperature_2m,apparent_temperature,relative_humidity_2m,dew_point_2m,is_day,weather_code,wind_speed_10m,wind_direction_10m,pressure_msl,visibility,uv_index",
            "hourly": "temperature_2m,weather_code,precipitation_probability,is_day",
            "daily": "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,sunrise,sunset",
            "timezone": "auto", "timeformat": "unixtime",
            "forecast_days": "10", "forecast_hours": "24"
        ].map { URLQueryItem(name: $0.key, value: $0.value) }

        var request = URLRequest(url: parts.url!)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            throw Failure(errorDescription: "Open-Meteo HTTP \(status): \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        let now = reply.current, h = reply.hourly, d = reply.daily
        let date = { (seconds: Double) in Date(timeIntervalSince1970: seconds) }
        let compass = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]

        return WeatherReport(
            place: name, timeZoneID: reply.timezone,
            condition: describe(now.weather_code).text,
            symbol: describe(now.weather_code, day: now.is_day == 1).symbol,
            windDirection: compass[Int((now.wind_direction_10m / 45).rounded()) % 8],
            isDay: now.is_day == 1,
            temp: now.temperature_2m, feels: now.apparent_temperature,
            humidity: now.relative_humidity_2m / 100,
            windKmh: now.wind_speed_10m,
            pressureKPa: now.pressure_msl / 10,
            dewPoint: now.dew_point_2m, uv: now.uv_index.map { Int($0.rounded()) },
            visibilityKm: now.visibility.map { $0 / 1000 },
            sunrise: d.sunrise.first.map(date), sunset: d.sunset.first.map(date),
            hours: h.time.indices.compactMap { i -> WeatherReport.Hour? in
                guard let temp = h.temperature_2m[i], let code = h.weather_code[i] else { return nil }
                return .init(date: date(h.time[i]), temp: temp,
                             symbol: describe(code, day: h.is_day[i] == 1).symbol,
                             rain: (h.precipitation_probability[i] ?? 0) / 100)
            },
            days: d.time.indices.compactMap { i -> WeatherReport.Day? in
                guard let low = d.temperature_2m_min[i], let high = d.temperature_2m_max[i],
                      let code = d.weather_code[i] else { return nil }
                // Noon keeps the weekday right across daylight saving changes.
                return .init(date: date(d.time[i] + 43_200), low: low, high: high,
                             symbol: describe(code).symbol,
                             rain: (d.precipitation_probability_max[i] ?? 0) / 100)
            })
    }

    /// WMO weather codes, as used by Open-Meteo.
    private static func describe(_ code: Int, day: Bool = true) -> (text: String, symbol: String) {
        switch code {
        case 0: return ("Clear", day ? "sun.max" : "moon.stars")
        case 1, 2: return (code == 1 ? "Mostly clear" : "Partly cloudy", day ? "cloud.sun" : "cloud.moon")
        case 3: return ("Cloudy", "cloud")
        case 45, 48: return ("Fog", "cloud.fog")
        case 51...55: return ("Drizzle", "cloud.drizzle")
        case 56, 57, 66, 67: return ("Freezing rain", "cloud.sleet")
        case 61...65, 80...82: return ("Rain", "cloud.rain")
        case 71...77, 85, 86: return ("Snow", "cloud.snow")
        case 95...99: return ("Thunderstorm", "cloud.bolt.rain")
        default: return ("Unknown", "cloud")
        }
    }

    /// Compact facts for Gemini (Celsius).
    static func summary(_ r: WeatherReport) -> [String: Any] {
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened,
                                     timeZone: TimeZone(identifier: r.timeZoneID) ?? .current)
        return [
            "place": r.place, "units": "Celsius, km/h",
            "now": "\(r.condition), \(Int(r.temp.rounded())), feels \(Int(r.feels.rounded())), wind \(Int(r.windKmh)) \(r.windDirection), UV \(r.uv.map(String.init) ?? "unknown")",
            "hourly": r.hours.prefix(12).map { "\($0.date.formatted(style)): \(Int($0.temp.rounded())), \($0.symbol), rain \(Int($0.rain * 100))%" },
            "daily": r.days.map { "\($0.date.formatted(style)): \(Int($0.low.rounded())) to \(Int($0.high.rounded())), \($0.symbol), rain \(Int($0.rain * 100))%" }
        ]
    }
}

// MARK: - Open-Meteo response (metric units by default)
private nonisolated struct Reply: Decodable {
    struct Current: Decodable {
        let temperature_2m, apparent_temperature, relative_humidity_2m, dew_point_2m: Double
        let wind_speed_10m, wind_direction_10m, pressure_msl: Double
        let visibility, uv_index: Double?
        let is_day, weather_code: Int
    }
    struct Hourly: Decodable {
        let time: [Double]
        let temperature_2m, precipitation_probability: [Double?]
        let weather_code, is_day: [Int?]
    }
    struct Daily: Decodable {
        let time, sunrise, sunset: [Double]
        let temperature_2m_max, temperature_2m_min, precipitation_probability_max: [Double?]
        let weather_code: [Int?]
    }
    let timezone: String
    let current: Current
    let hourly: Hourly
    let daily: Daily
}
