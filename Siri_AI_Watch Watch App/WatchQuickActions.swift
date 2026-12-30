import SwiftUI

// WATCH app target only.

/// All quick actions available for an assistant response on Apple Watch.
/// Add new cases here to expose them in the Quick Actions section.
enum WatchQuickAction: String, CaseIterable, Identifiable {
    case message
    case mail

    var id: String { rawValue }

    var title: String {
        switch self {
        case .message:
            return "Message this"
        case .mail:
            return "Mail this"
        }
    }

    var systemImage: String {
        switch self {
        case .message:
            return "message.fill"
        case .mail:
            return "envelope.fill"
        }
    }

    var unavailableMessage: String {
        switch self {
        case .message:
            return "Messages is not available on this Apple Watch."
        case .mail:
            return "Mail is not configured on this Apple Watch."
        }
    }

    func composeURL(body: String) -> URL? {
        var components = URLComponents()
        switch self {
        case .message:
            components.scheme = "sms"
            components.queryItems = [URLQueryItem(name: "body", value: body)]
        case .mail:
            components.scheme = "mailto"
            components.queryItems = [URLQueryItem(name: "body", value: body)]
        }
        return components.url
    }
}

/// Watch-appropriate collapsible Quick Actions section placed with Sources on assistant replies.
/// watchOS does not include MessageUI compose controllers, so actions launch Messages/Mail
/// with the response prefilled via `openURL` (`sms:` / `mailto:`).
struct WatchQuickActionsSection: View {
    let responseText: String

    @Environment(\.openURL) private var openURL
    @State private var expanded = false
    @State private var unavailableMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                Label("Quick Actions", systemImage: expanded ? "chevron.down" : "chevron.right")
            }

            if expanded {
                VStack(spacing: 6) {
                    ForEach(WatchQuickAction.allCases) { action in
                        Button {
                            perform(action)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: action.systemImage)
                                    .font(.caption)
                                Text(action.title)
                                    .font(.footnote.weight(.medium))
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .alert("Action Unavailable", isPresented: Binding(
            get: { unavailableMessage != nil },
            set: { if !$0 { unavailableMessage = nil } }
        )) {
            Button("OK", role: .cancel) { unavailableMessage = nil }
        } message: {
            Text(unavailableMessage ?? "")
        }
    }

    private func perform(_ action: WatchQuickAction) {
        guard let url = action.composeURL(body: responseText) else {
            unavailableMessage = action.unavailableMessage
            return
        }
        openURL(url)
    }
}
