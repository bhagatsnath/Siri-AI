import SwiftUI

/// Reusable UI Cards (weather, map locations, web links), Sources, and Quick Actions
/// rendered underneath every model response on Apple Watch.
struct WatchResponseExtrasView: View {
    let responseText: String
    let chatID: UUID
    let turnIndex: Int
    let weather: WeatherReport?
    let sources: [AnswerSource]
    var toolInvocations: [ToolInvocation] = []
    let onOpenWebLink: (URL) -> Void

    @State private var showSources = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let weather { WeatherCard(report: weather) }

            WatchAttachmentsView(chatID: chatID,
                                 turnIndex: turnIndex,
                                 responseText: responseText)

            ForEach(ExtractedWebLink.scan(responseText)) { link in
                WatchWebLinkCard(url: link.url) {
                    onOpenWebLink(link.url)
                }
            }

            if !sources.isEmpty || !toolInvocations.isEmpty {
                Button {
                    showSources.toggle()
                } label: {
                    Label("Sources", systemImage: showSources ? "chevron.down" : "chevron.right")
                }
                if showSources {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(toolInvocations) { invocation in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(invocation.name).font(.caption.weight(.medium))
                                if let query = invocation.tavilyQuery {
                                    Text("Tavily query: " + query).font(.caption2)
                                }
                            }
                        }
                        ForEach(sources) { source in
                            Link(destination: source.url) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(source.title).font(.caption.weight(.medium))
                                    Text("\(source.url.host ?? "") · \(source.provider.rawValue)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            WatchQuickActionsSection(responseText: responseText)
        }
    }
}

struct ResponseView: View {
    let responseText: String
    let chatID: UUID
    let turnIndex: Int
    let weather: WeatherReport?
    let sources: [AnswerSource]
    var toolInvocations: [ToolInvocation] = []
    let onDismiss: () -> Void
    var onBack: (() -> Void)? = nil
    @State private var handoffURL: URL?
    @State private var showHandoffHelp = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(LinearGradient(colors: [.cyan, .blue],
                                                 startPoint: .topLeading,
                                                 endPoint: .bottomTrailing))
                            .frame(width: 8, height: 8)
                        Text("Answer")
                            .font(.caption2)
                            .foregroundStyle(Color.white.opacity(0.55))
                    }
                    .padding(.top, 4)

                    Text(verbatim: responseText)
                        .font(.system(size: 16, weight: .regular, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.95))
                        .lineSpacing(3.5)
                        .fixedSize(horizontal: false, vertical: true)

                    WatchResponseExtrasView(
                        responseText: responseText,
                        chatID: chatID,
                        turnIndex: turnIndex,
                        weather: weather,
                        sources: sources,
                        toolInvocations: toolInvocations
                    ) { url in
                        handoffURL = url
                        showHandoffHelp = true
                    }

                    Button(action: onDismiss) {
                        HStack(spacing: 6) {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Ask Again")
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.14))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8))
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                }
                .padding(.horizontal, 10)
            }
        }
        .toolbar {
            if let onBack {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .accessibilityLabel("Back to microphone")
                }
            }
        }
        .userActivity(WebLinkHandoff.activityType, isActive: handoffURL != nil) { activity in
            guard let handoffURL else { return }
            activity.title = "Open web link"
            activity.userInfo = ["url": handoffURL.absoluteString]
            activity.webpageURL = handoffURL
            activity.isEligibleForHandoff = true
        }
        .alert("Continue on iPhone", isPresented: $showHandoffHelp) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Tap the Siri AI Handoff icon on your iPhone to open this webpage.")
        }
    }
}
