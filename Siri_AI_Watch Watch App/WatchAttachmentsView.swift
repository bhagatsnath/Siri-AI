import MapKit
import LinkPresentation
import SwiftUI
import UIKit

// WATCH app target only.

/// watchOS supports fetching LinkPresentation metadata but has no LPLinkView.
struct WatchWebLinkCard: View {
    let url: URL
    let onOpen: () -> Void
    @State private var title: String?
    @State private var icon: UIImage?

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if let icon {
                        Image(uiImage: icon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 22, height: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    } else {
                        Image(systemName: "globe")
                            .font(.title3)
                            .foregroundStyle(.blue)
                    }
                    Text(url.host ?? url.absoluteString)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(title ?? url.host ?? "Webpage")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(3)
                Label("Open on iPhone", systemImage: "iphone")
                    .font(.caption2)
                    .foregroundStyle(.blue)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .task(id: url) {
            let provider = LPMetadataProvider()
            provider.timeout = 15
            guard let metadata = try? await provider.startFetchingMetadata(for: url) else { return }
            title = metadata.title
            if let iconProvider = metadata.iconProvider, iconProvider.canLoadObject(ofClass: UIImage.self) {
                iconProvider.loadObject(ofClass: UIImage.self) { object, _ in
                    if let image = object as? UIImage {
                        Task { @MainActor in icon = image }
                    }
                }
            }
        }
    }
}

struct WatchAttachmentsView: View {
    let chatID: UUID
    let turnIndex: Int
    let responseText: String

    @ObservedObject private var store = EntityExtractionStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let found = store.entities(forChatID: chatID, turnIndex: turnIndex) {
                if !found.locations.isEmpty { map(found.locations) }
            } else if store.isExtracting(chatID: chatID, turnIndex: turnIndex) {
                ProgressView("Finding places").font(.caption2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            await store.extractAndStore(for: responseText, chatID: chatID, turnIndex: turnIndex)
        }
    }

    @ViewBuilder
    private func map(_ places: [ExtractedLocation]) -> some View {
        let pinned = places.filter { $0.coordinate != nil }
        if !pinned.isEmpty {
            // Not interactive, so it never steals the scroll from the Digital Crown or a swipe.
            Map(interactionModes: []) {
                ForEach(pinned) { place in
                    Marker(place.name, coordinate: place.coordinate!)
                }
            }
            .frame(height: 100)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            // A new identity reframes the map as more pins resolve.
            .id(pinned.count)
        }
        ForEach(pinned) { place in
            Button { openInMaps(place) } label: {
                Label(place.resolvedName ?? place.name, systemImage: "mappin.circle.fill")
                    .font(.caption)
                    .lineLimit(2)
            }
        }
    }

    private func openInMaps(_ place: ExtractedLocation) {
        guard let c = place.coordinate else { return }
        let item = MKMapItem(location: CLLocation(latitude: c.latitude, longitude: c.longitude), address: nil)
        item.name = place.resolvedName ?? place.name
        item.openInMaps()
    }
}
