import CoreLocation
import Foundation
import MapKit

// Add this file to BOTH the watch app target and the iPhone app target.

/// On-device Apple MapKit client for place lookup and routing.
/// Used by Gemini's `apple_maps` tool without leaving Apple's system frameworks.
final class MapKitService {
    enum MapError: LocalizedError {
        case missingParameter(String)
        case unsupportedAction(String)
        case placeNotFound(String)
        case routeNotFound
        case locationUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .missingParameter(let name):
                return "Missing required parameter '\(name)'."
            case .unsupportedAction(let action):
                return "Unsupported action '\(action)'. Use 'search_places' or 'get_route'."
            case .placeNotFound(let query):
                return "Could not find a location matching '\(query)'."
            case .routeNotFound:
                return "No route was found between those locations."
            case .locationUnavailable(let detail):
                return detail
            }
        }
    }

    private static let defaultMaxResults = 5
    private static let maxAllowedResults = 8
    private static let maxRouteSteps = 12
    private static let searchRadiusMeters: CLLocationDistance = 15_000

    /// Dispatches one `apple_maps` tool call and returns JSON-serializable data for Gemini.
    func execute(args: [String: Any]) async throws -> [String: Any] {
        let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch action {
        case "search_places":
            let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !query.isEmpty else { throw MapError.missingParameter("query") }
            let near = (args["near"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let requestedLimit = args["max_results"] as? Int ?? Self.defaultMaxResults
            let limit = min(max(requestedLimit, 1), Self.maxAllowedResults)
            return try await searchPlaces(query: query, near: near, maxResults: limit)

        case "get_route":
            let origin = (args["origin"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let destination = (args["destination"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !origin.isEmpty else { throw MapError.missingParameter("origin") }
            guard !destination.isEmpty else { throw MapError.missingParameter("destination") }
            let transportRaw = (args["transport_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "driving"
            return try await getRoute(originQuery: origin, destinationQuery: destination, transportName: transportRaw)

        default:
            throw MapError.unsupportedAction(action)
        }
    }

    // MARK: - Place search
    private func searchPlaces(query: String, near: String?, maxResults: Int) async throws -> [String: Any] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query

        var referenceLocation: CLLocation?
        var searchCenterName: String?

        if let near, !near.isEmpty {
            if Self.isCurrentLocationToken(near) {
                let location = try await CurrentLocationProvider.shared.currentLocation()
                referenceLocation = location
                searchCenterName = "current_location"
            } else if let anchor = try? await resolvePlace(near) {
                referenceLocation = anchor.location
                searchCenterName = anchor.name ?? near
            }
        } else if let location = await CurrentLocationProvider.shared.currentLocationIfAuthorized() {
            referenceLocation = location
            searchCenterName = "current_location"
        }

        if let referenceLocation {
            request.region = MKCoordinateRegion(
                center: referenceLocation.coordinate,
                latitudinalMeters: Self.searchRadiusMeters,
                longitudinalMeters: Self.searchRadiusMeters
            )
        }

        let response = try await MKLocalSearch(request: request).start()
        let items = Array(response.mapItems.prefix(maxResults))
        guard !items.isEmpty else { throw MapError.placeNotFound(query) }

        let places: [[String: Any]] = items.map { item in
            Self.serializePlace(item, referenceLocation: referenceLocation)
        }

        var result: [String: Any] = [
            "action": "search_places",
            "query": query,
            "count": places.count,
            "places": places
        ]
        if let searchCenterName {
            result["search_center"] = searchCenterName
        }
        return result
    }

    // MARK: - Routing & ETA
    private func getRoute(originQuery: String, destinationQuery: String, transportName: String) async throws -> [String: Any] {
        let transportType = Self.parseTransportType(transportName)
        let originItem = try await resolveEndpoint(originQuery)
        let destinationItem = try await resolveEndpoint(destinationQuery)

        let request = MKDirections.Request()
        request.source = originItem
        request.destination = destinationItem
        request.transportType = transportType
        if transportType != .transit {
            request.requestsAlternateRoutes = true
        }

        let directions = MKDirections(request: request)

        // Apple MapKit only supports ETA (not turn-by-step routes) for transit.
        if transportType == .transit {
            let eta = try await directions.calculateETA()
            return [
                "action": "get_route",
                "origin": Self.serializeEndpoint(originItem, fallbackLabel: originQuery),
                "destination": Self.serializeEndpoint(destinationItem, fallbackLabel: destinationQuery),
                "transport_type": "transit",
                "eta_only": true,
                "distance_km": Self.roundToOneDecimal(eta.distance / 1000.0),
                "expected_travel_time": Self.formatDuration(eta.expectedTravelTime),
                "expected_travel_time_minutes": Int((eta.expectedTravelTime / 60.0).rounded()),
                "note": "Apple MapKit provides transit travel time and distance estimates only (no step-by-step transit directions)."
            ]
        }

        let response = try await directions.calculate()
        guard let primary = response.routes.first else { throw MapError.routeNotFound }

        let allSteps = primary.steps.filter {
            !$0.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let stepsPayload: [[String: Any]] = allSteps.prefix(Self.maxRouteSteps).map { step in
            [
                "instruction": step.instructions,
                "distance_meters": Int(step.distance.rounded())
            ]
        }

        var result: [String: Any] = [
            "action": "get_route",
            "origin": Self.serializeEndpoint(originItem, fallbackLabel: originQuery),
            "destination": Self.serializeEndpoint(destinationItem, fallbackLabel: destinationQuery),
            "transport_type": Self.transportLabel(transportType),
            "route_name": primary.name,
            "distance_km": Self.roundToOneDecimal(primary.distance / 1000.0),
            "expected_travel_time": Self.formatDuration(primary.expectedTravelTime),
            "expected_travel_time_minutes": Int((primary.expectedTravelTime / 60.0).rounded()),
            "total_steps": allSteps.count,
            "steps": stepsPayload
        ]

        if !primary.advisoryNotices.isEmpty {
            result["advisory_notices"] = primary.advisoryNotices
        }

        let alternates = response.routes.dropFirst().prefix(2).map { route -> [String: Any] in
            [
                "route_name": route.name,
                "distance_km": Self.roundToOneDecimal(route.distance / 1000.0),
                "expected_travel_time": Self.formatDuration(route.expectedTravelTime)
            ]
        }
        if !alternates.isEmpty {
            result["alternative_routes"] = Array(alternates)
        }

        return result
    }

    // MARK: - Helpers
    private func resolveEndpoint(_ query: String) async throws -> MKMapItem {
        if Self.isCurrentLocationToken(query) {
            let location = try await CurrentLocationProvider.shared.currentLocation()
            let item = MKMapItem(location: location, address: nil)
            item.name = "Current Location"
            return item
        }
        return try await resolvePlace(query)
    }

    private func resolvePlace(_ query: String) async throws -> MKMapItem {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let location = await CurrentLocationProvider.shared.currentLocationIfAuthorized() {
            request.region = MKCoordinateRegion(
                center: location.coordinate,
                latitudinalMeters: Self.searchRadiusMeters * 4,
                longitudinalMeters: Self.searchRadiusMeters * 4
            )
        }
        let response = try await MKLocalSearch(request: request).start()
        guard let item = response.mapItems.first else { throw MapError.placeNotFound(query) }
        return item
    }

    private static func serializePlace(_ item: MKMapItem, referenceLocation: CLLocation?) -> [String: Any] {
        var entry: [String: Any] = [
            "name": item.name ?? "Unknown place",
            "latitude": roundToFiveDecimals(item.location.coordinate.latitude),
            "longitude": roundToFiveDecimals(item.location.coordinate.longitude)
        ]

        if let address = formattedAddress(for: item) {
            entry["address"] = address
        }
        if let city = item.addressRepresentations?.cityWithContext {
            entry["city"] = city
        }
        if let rawCategory = item.pointOfInterestCategory?.rawValue {
            entry["category"] = rawCategory.replacingOccurrences(of: "MKPOICategory", with: "")
        }
        if let phone = item.phoneNumber, !phone.isEmpty {
            entry["phone"] = phone
        }
        if let referenceLocation {
            let meters = item.location.distance(from: referenceLocation)
            entry["distance_km"] = roundToOneDecimal(meters / 1000.0)
        }
        return entry
    }

    private static func serializeEndpoint(_ item: MKMapItem, fallbackLabel: String) -> [String: Any] {
        var entry: [String: Any] = [
            "name": item.name ?? fallbackLabel
        ]
        if let address = formattedAddress(for: item) {
            entry["address"] = address
        }
        return entry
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

    private static func isCurrentLocationToken(_ text: String) -> Bool {
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
        return normalized == "current_location"
            || normalized == "my_location"
            || normalized == "here"
    }

    private static func parseTransportType(_ raw: String) -> MKDirectionsTransportType {
        switch raw {
        case "walking", "walk": return .walking
        case "transit", "public_transit", "bus", "train": return .transit
        case "cycling", "bike", "bicycle": return .cycling
        default: return .automobile
        }
    }

    private static func transportLabel(_ type: MKDirectionsTransportType) -> String {
        switch type {
        case .walking: return "walking"
        case .transit: return "transit"
        case .cycling: return "cycling"
        default: return "driving"
        }
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(1, Int((seconds / 60.0).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 { return "\(minutes) min" }
        if minutes == 0 { return "\(hours) hr" }
        return "\(hours) hr \(minutes) min"
    }

    private static func roundToOneDecimal(_ value: Double) -> Double {
        (value * 10.0).rounded() / 10.0
    }

    private static func roundToFiveDecimals(_ value: Double) -> Double {
        (value * 100_000.0).rounded() / 100_000.0
    }
}

// MARK: - Current location helper
@MainActor
final class CurrentLocationProvider: NSObject, CLLocationManagerDelegate {
    static let shared = CurrentLocationProvider()

    private let manager = CLLocationManager()
    private var locationContinuation: CheckedContinuation<CLLocation, Error>?
    private var authContinuation: CheckedContinuation<CLAuthorizationStatus, Never>?
    private var timeoutTask: Task<Void, Never>?

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    /// Returns the device location if already authorized, or nil without prompting.
    func currentLocationIfAuthorized() async -> CLLocation? {
        let status = manager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways else { return nil }
        return try? await fetchLocation()
    }

    /// Returns the device location, requesting When-In-Use permission once if needed.
    func currentLocation() async throws -> CLLocation {
        var status = manager.authorizationStatus
        if status == .notDetermined {
            status = await requestAuthorization()
        }

        guard status == .authorizedWhenInUse || status == .authorizedAlways else {
            throw MapKitService.MapError.locationUnavailable(
                "Location access is unavailable. Open the app to allow Location Services, or specify a starting place or city."
            )
        }
        return try await fetchLocation()
    }

    private func requestAuthorization() async -> CLAuthorizationStatus {
        await withCheckedContinuation { continuation in
            authContinuation?.resume(returning: manager.authorizationStatus)
            authContinuation = continuation
            manager.requestWhenInUseAuthorization()

            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, let pending = self.authContinuation else { return }
                self.authContinuation = nil
                pending.resume(returning: self.manager.authorizationStatus)
            }
        }
    }

    private func fetchLocation() async throws -> CLLocation {
        if let cached = manager.location, abs(cached.timestamp.timeIntervalSinceNow) < 120 {
            return cached
        }

        return try await withCheckedThrowingContinuation { continuation in
            finishLocation(with: .failure(CancellationError()))
            locationContinuation = continuation
            manager.requestLocation()

            let seconds = min(AppConfiguration.mapsTimeoutSeconds, 8)
            timeoutTask?.cancel()
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard let self else { return }
                self.finishLocation(with: .failure(
                    MapKitService.MapError.locationUnavailable("Timed out trying to get the current location. Specify a place or city instead.")
                ))
            }
        }
    }

    private func finishLocation(with result: Result<CLLocation, Error>) {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let continuation = locationContinuation else { return }
        locationContinuation = nil
        continuation.resume(with: result)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        guard status != .notDetermined else { return }
        Task { @MainActor [weak self] in
            guard let self, let pending = self.authContinuation else { return }
            self.authContinuation = nil
            pending.resume(returning: status)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        Task { @MainActor [weak self] in
            self?.finishLocation(with: .success(location))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.finishLocation(with: .failure(
                MapKitService.MapError.locationUnavailable("Could not determine current location: \(error.localizedDescription)")
            ))
        }
    }
}
