import CoreLocation
import EventKit
import LinkPresentation
import MapKit
import SafariServices
import SwiftUI
import UIKit

// iPHONE app target only.

/// Sources consulted while preparing the answer. This is independent of the
/// response-text link previews in ResponseAttachmentsView.
struct SourcesSection<Trailing: View>: View {
    let sources: [AnswerSource]
    var toolInvocations: [ToolInvocation] = []
    @ViewBuilder var trailing: () -> Trailing
    @State private var selectedSource: AnswerSource?
    @State private var expanded = false

    private var hasSources: Bool {
        !sources.isEmpty || !toolInvocations.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                if hasSources {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 10))
                            Text("Sources")
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }

                trailing()
            }

            if hasSources && expanded {
                ForEach(toolInvocations) { invocation in
                    VStack(alignment: .leading, spacing: 2) {
                        Label(invocation.name, systemImage: "wrench.and.screwdriver")
                            .font(.caption.weight(.medium))
                        if let query = invocation.tavilyQuery {
                            Text("Tavily query: " + query)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
                ForEach(sources) { source in
                    Button { selectedSource = source } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "link")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("\(source.url.host ?? source.url.absoluteString) · \(source.provider.rawValue)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .sheet(item: $selectedSource) { source in
            SafariWebPage(url: source.url).ignoresSafeArea()
        }
    }
}

extension SourcesSection where Trailing == EmptyView {
    init(sources: [AnswerSource], toolInvocations: [ToolInvocation] = []) {
        self.init(sources: sources, toolInvocations: toolInvocations) {
            EmptyView()
        }
    }
}

// MARK: - Main attachments container rendered below an assistant reply
struct ResponseAttachmentsView: View {
    let chatID: UUID
    let turnIndex: Int
    let responseText: String

    @ObservedObject private var entityStore = EntityExtractionStore.shared

    private var entities: ExtractedEntities? {
        entityStore.entities(forChatID: chatID, turnIndex: turnIndex)
    }

    private var isExtracting: Bool {
        entityStore.isExtracting(chatID: chatID, turnIndex: turnIndex)
    }

    var body: some View {
        Group {
            if isExtracting && entities == nil {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Finding places, dates & links…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.top, 4)
            } else if let entities, !entities.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if !entities.locations.isEmpty {
                        LocationsMapCard(locations: entities.locations)
                    }
                    if !entities.dates.isEmpty {
                        CalendarDatesCard(
                            chatID: chatID,
                            turnIndex: turnIndex,
                            dates: entities.dates
                        )
                    }
                    ForEach(entities.links) { link in
                        WebLinkCard(link: link)
                    }
                }
                .padding(.top, 4)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.25), value: isExtracting)
        .animation(.easeOut(duration: 0.25), value: entities)
        .task(id: responseText) {
            await entityStore.extractAndStore(for: responseText, chatID: chatID, turnIndex: turnIndex)
        }
    }
}

// MARK: - Full-width web preview
private struct WebLinkCard: View {
    let link: ExtractedWebLink
    @State private var metadata: LPLinkMetadata?
    @State private var showingBrowser = false

    var body: some View {
        Button {
            showingBrowser = true
        } label: {
            LinkPreviewView(metadata: metadata ?? fallbackMetadata)
                .frame(maxWidth: .infinity)
                .frame(height: 180)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .allowsHitTesting(false)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(metadata?.title ?? link.url.host ?? link.url.absoluteString)
        .accessibilityHint("Opens the webpage in Safari")
        .task(id: link.url) {
            let provider = LPMetadataProvider()
            provider.timeout = 15
            if let fetched = try? await provider.startFetchingMetadata(for: link.url) {
                // Keep navigation bound to the URL found in the response.
                fetched.originalURL = link.url
                fetched.url = link.url
                metadata = fetched
            }
        }
        .sheet(isPresented: $showingBrowser) {
            SafariWebPage(url: link.url)
                .ignoresSafeArea()
        }
    }

    private var fallbackMetadata: LPLinkMetadata {
        let metadata = LPLinkMetadata()
        metadata.originalURL = link.url
        metadata.url = link.url
        metadata.title = link.url.host
        return metadata
    }
}

private struct LinkPreviewView: UIViewRepresentable {
    let metadata: LPLinkMetadata

    func makeUIView(context: Context) -> LPLinkView {
        let view = LPLinkView(metadata: metadata)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: LPLinkView, context: Context) {
        view.metadata = metadata
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: LPLinkView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: 180)
    }
}

struct SafariWebPage: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

// MARK: - MapKit Card showing all extracted locations
private struct LocationsMapCard: View {
    let locations: [ExtractedLocation]

    @Environment(\.openURL) private var openURL
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var selectedLocationID: String?

    private var resolvedLocations: [ExtractedLocation] {
        locations.filter { $0.coordinate != nil }
    }

    private var selectedLocation: ExtractedLocation? {
        guard let selectedLocationID else { return nil }
        return locations.first { $0.id == selectedLocationID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "map.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.blue)
                Text(locations.count == 1 ? "Location" : "\(locations.count) Locations")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if resolvedLocations.count > 1 {
                    Button(action: openAllInMaps) {
                        Label("Open All", systemImage: "arrow.up.right.square")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.blue)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            // Interactive MapKit Map
            if !resolvedLocations.isEmpty {
                Map(position: $cameraPosition, selection: $selectedLocationID) {
                    ForEach(resolvedLocations) { place in
                        if let coordinate = place.coordinate {
                            Marker(place.resolvedName ?? place.name, coordinate: coordinate)
                                .tint(.red)
                                .tag(place.id)
                        }
                    }
                }
                .mapStyle(.standard(elevation: .realistic))
                .mapControls {
                    MapCompass()
                    MapScaleView()
                }
                .frame(height: 190)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .onAppear { fitAllLocations(animated: false) }
                .onChange(of: resolvedLocations) { _, _ in fitAllLocations(animated: true) }
            }

            // Location list (includes any place still resolving or falling back to Maps search)
            Divider()
                .padding(.horizontal, 12)

            VStack(spacing: 0) {
                ForEach(Array(locations.enumerated()), id: \.element.id) { index, place in
                    let isSelected = selectedLocationID == place.id
                    HStack(spacing: 10) {
                        Image(systemName: place.coordinate != nil ? "mappin.circle.fill" : "magnifyingglass.circle.fill")
                            .font(.title3)
                            .foregroundStyle(isSelected ? .blue : .red)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(place.resolvedName ?? place.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if let subtitle = place.displayAddress ?? place.context {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)

                        Button {
                            openInMaps(place)
                        } label: {
                            Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.blue)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open \(place.name) in Apple Maps")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(isSelected ? Color.blue.opacity(0.1) : Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        focus(on: place)
                    }

                    if index < locations.count - 1 {
                        Divider()
                            .padding(.leading, 44)
                    }
                }
            }
        }
        .background(
            Color(.secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.35), lineWidth: 0.5)
        )
    }

    private func fitAllLocations(animated: Bool) {
        let coords = resolvedLocations.compactMap(\.coordinate)
        guard let region = MapRegionHelper.region(fitting: coords) else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.35)) {
                cameraPosition = .region(region)
            }
        } else {
            cameraPosition = .region(region)
        }
    }

    private func focus(on place: ExtractedLocation) {
        selectedLocationID = place.id
        guard let coordinate = place.coordinate else {
            openInMaps(place)
            return
        }
        let region = MKCoordinateRegion(
            center: coordinate,
            latitudinalMeters: 1800,
            longitudinalMeters: 1800
        )
        withAnimation(.easeInOut(duration: 0.35)) {
            cameraPosition = .region(region)
        }
    }

    private func openInMaps(_ place: ExtractedLocation) {
        if let coordinate = place.coordinate {
            let item = MKMapItem(
                location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude),
                address: nil
            )
            item.name = place.resolvedName ?? place.name
            item.openInMaps()
        } else if let url = place.mapSearchURL {
            openURL(url)
        }
    }

    private func openAllInMaps() {
        let items = resolvedLocations.compactMap { place -> MKMapItem? in
            guard let coordinate = place.coordinate else { return nil }
            let item = MKMapItem(
                location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude),
                address: nil
            )
            item.name = place.resolvedName ?? place.name
            return item
        }
        guard !items.isEmpty else { return }
        MKMapItem.openMaps(with: items)
    }
}

// MARK: - Apple Calendar Dates Card
private struct CalendarDatesCard: View {
    let chatID: UUID
    let turnIndex: Int
    let dates: [ExtractedDateEvent]

    @ObservedObject private var entityStore = EntityExtractionStore.shared
    @Environment(\.openURL) private var openURL

    @State private var editingEvent: ExtractedDateEvent?
    @State private var savingEventIDs: Set<String> = []
    @State private var isAddingAll = false
    @State private var errorMessage: String?
    @State private var showSettingsLink = false

    private var unaddedDates: [ExtractedDateEvent] {
        dates.filter { !entityStore.isEventAdded(chatID: chatID, turnIndex: turnIndex, eventID: $0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "calendar")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                Text(dates.count == 1 ? "Date Found" : "\(dates.count) Dates Found")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if dates.count > 1 && !unaddedDates.isEmpty {
                    Button(action: addAllEvents) {
                        if isAddingAll {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Add All")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .foregroundStyle(.white)
                                .background(Color.red, in: Capsule())
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isAddingAll)
                } else if dates.count > 1 && unaddedDates.isEmpty {
                    Label("All Added", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()
                .padding(.horizontal, 12)

            // Individual date rows
            VStack(spacing: 0) {
                ForEach(Array(dates.enumerated()), id: \.element.id) { index, event in
                    let isAdded = entityStore.isEventAdded(chatID: chatID, turnIndex: turnIndex, eventID: event.id)
                    let isSaving = savingEventIDs.contains(event.id)

                    HStack(spacing: 12) {
                        // Mini calendar date badge
                        VStack(spacing: 0) {
                            Text(event.monthBadge)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 2)
                                .background(Color.red)
                            Text(event.dayBadge)
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 3)
                                .background(Color(.tertiarySystemBackground))
                        }
                        .frame(width: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color(.separator).opacity(0.4), lineWidth: 0.5)
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Text(event.formattedRange)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let location = event.location, !location.isEmpty {
                                HStack(spacing: 3) {
                                    Image(systemName: "mappin")
                                        .font(.system(size: 9))
                                    Text(location)
                                        .lineLimit(1)
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                        }

                        Spacer(minLength: 4)

                        Button {
                            if !isAdded { addSingleEvent(event) }
                        } label: {
                            Group {
                                if isSaving {
                                    ProgressView()
                                        .controlSize(.small)
                                        .frame(width: 52)
                                } else if isAdded {
                                    Label("Added", systemImage: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(Color.green.opacity(0.14), in: Capsule())
                                } else {
                                    Text("Add")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 5)
                                        .background(Color.red.opacity(0.14), in: Capsule())
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(isSaving || isAddingAll || isAdded)
                        .accessibilityLabel(isAdded ? "\(event.title) added to calendar" : "Add \(event.title) to Apple Calendar")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        editingEvent = event
                    }

                    if index < dates.count - 1 {
                        Divider()
                            .padding(.leading, 64)
                    }
                }
            }

            if let errorMessage {
                Divider()
                    .padding(.horizontal, 12)
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if showSettingsLink, let url = URL(string: UIApplication.openSettingsURLString) {
                        Button("Settings") { openURL(url) }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.blue)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .background(
            Color(.secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.35), lineWidth: 0.5)
        )
        .sheet(item: $editingEvent) { event in
            EventEditorSheet(extracted: event) { didSave in
                if didSave {
                    entityStore.markEventAdded(chatID: chatID, turnIndex: turnIndex, eventID: event.id)
                    errorMessage = nil
                    showSettingsLink = false
                }
            }
        }
    }

    private func addSingleEvent(_ event: ExtractedDateEvent) {
        errorMessage = nil
        showSettingsLink = false
        savingEventIDs.insert(event.id)

        Task {
            defer { savingEventIDs.remove(event.id) }
            do {
                try await CalendarService.shared.addEvent(event)
                entityStore.markEventAdded(chatID: chatID, turnIndex: turnIndex, eventID: event.id)
            } catch CalendarService.CalendarError.accessDenied {
                errorMessage = CalendarService.CalendarError.accessDenied.localizedDescription
                showSettingsLink = true
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func addAllEvents() {
        let targets = unaddedDates
        guard !targets.isEmpty else { return }
        errorMessage = nil
        showSettingsLink = false
        isAddingAll = true

        Task {
            defer { isAddingAll = false }
            do {
                _ = try await CalendarService.shared.addEvents(targets)
                for event in targets {
                    entityStore.markEventAdded(chatID: chatID, turnIndex: turnIndex, eventID: event.id)
                }
            } catch CalendarService.CalendarError.accessDenied {
                errorMessage = CalendarService.CalendarError.accessDenied.localizedDescription
                showSettingsLink = true
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

// MARK: - Map region fitting & static snapshot helper (shared with Shortcuts snippet)
nonisolated enum MapRegionHelper {
    static func region(fitting coordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion? {
        guard let first = coordinates.first else { return nil }
        guard coordinates.count > 1 else {
            return MKCoordinateRegion(
                center: first,
                latitudinalMeters: 1800,
                longitudinalMeters: 1800
            )
        }

        var minLat = first.latitude
        var maxLat = first.latitude
        var minLon = first.longitude
        var maxLon = first.longitude

        for coord in coordinates.dropFirst() {
            minLat = min(minLat, coord.latitude)
            maxLat = max(maxLat, coord.latitude)
            minLon = min(minLon, coord.longitude)
            maxLon = max(maxLon, coord.longitude)
        }

        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) / 2.0,
            longitude: (minLon + maxLon) / 2.0
        )
        let latDelta = min(max((maxLat - minLat) * 1.45, 0.015), 140.0)
        let lonDelta = min(max((maxLon - minLon) * 1.45, 0.015), 320.0)

        return MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
        )
    }
}

@MainActor
enum MapSnapshotHelper {
    /// Generates a static MapKit snapshot image with red pin markers for Shortcuts snippet previews.
    static func snapshot(
        for locations: [ExtractedLocation],
        size: CGSize = CGSize(width: 340, height: 150)
    ) async -> UIImage? {
        let resolved = locations.filter { $0.coordinate != nil }
        let coords = resolved.compactMap(\.coordinate)
        guard let region = MapRegionHelper.region(fitting: coords) else { return nil }

        let options = MKMapSnapshotter.Options()
        options.region = region
        options.size = size
        options.scale = 2.0
        options.mapType = .standard

        let snapshotter = MKMapSnapshotter(options: options)
        guard let snapshot = try? await snapshotter.start() else { return nil }

        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            snapshot.image.draw(at: .zero)
            let pinConfig = UIImage.SymbolConfiguration(pointSize: 24, weight: .bold)
            let pinImage = UIImage(systemName: "mappin.circle.fill", withConfiguration: pinConfig)?
                .withTintColor(.systemRed, renderingMode: .alwaysOriginal)

            for place in resolved {
                guard let coord = place.coordinate else { continue }
                let point = snapshot.point(for: coord)
                if let pinImage {
                    let drawPoint = CGPoint(
                        x: point.x - pinImage.size.width / 2,
                        y: point.y - pinImage.size.height / 2
                    )
                    pinImage.draw(at: drawPoint)
                }
            }
        }
    }
}
