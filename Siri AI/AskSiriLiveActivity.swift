import ActivityKit
import WidgetKit
import SwiftUI
import AppIntents

// LIVE ACTIVITY WIDGET EXTENSION target only.
// Delete the files Xcode generated in the extension (they contain their own @main);
// this file replaces them.

@main
struct AskSiriWidgetBundle: WidgetBundle {
    var body: some Widget {
        AskSiriLiveActivity()
    }
}

typealias AskState = AskSiriAttributes.ContentState

struct AskSiriLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AskSiriAttributes.self) { context in
            // Lock Screen / banner (also used on iPhones without a Dynamic Island).
            LockScreenView(state: context.state)
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(.white)
                .widgetURL(chatURL(context.state))
        } dynamicIsland: { context in
            DynamicIsland {
                // ----- Expanded -----
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 5) {
                        Image(systemName: context.state.isTyping ? "sparkles" : "mic.fill")
                        Text(context.state.isTyping ? "Siri AI" : "Siri Conversation")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(statusText(context.state.phase))
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ExpandedBottom(state: context.state)
                }
            } compactLeading: {
                CompactLeading(state: context.state)
            } compactTrailing: {
                CompactTrailing(state: context.state)
            } minimal: {
                CompactLeading(state: context.state)
            }
            .widgetURL(chatURL(context.state))
            .keylineTint(.white)
            // Equal side and bottom margins, so the button below can sit concentric with the
            // island's rounded corners. Smaller than the default, so content sits lower.
            .contentMargins([.leading, .trailing, .bottom], 16, for: .expanded)
        }
    }
}

// MARK: - Helpers
private func chatURL(_ state: AskState) -> URL? {
    if let id = state.chatID { return URL(string: "siriai://chat/\(id)") }
    return URL(string: "siriai://open")
}

private func statusText(_ phase: AskState.Phase) -> String {
    switch phase {
    case .listening: return "Listening"
    case .thinking: return "Thinking"
    case .speaking: return "Speaking"
    case .ready: return "Ready"
    case .error: return "Problem"
    }
}

// MARK: - Expanded island content
private struct ExpandedBottom: View {
    let state: AskState

    var body: some View {
        switch state.phase {
        case .listening:
            VStack(spacing: 6) {
                HStack(spacing: 2) {
                    BlobsView(split: false,
                              spin: state.spin,
                              showsMic: true)
                        .frame(width: 44, height: 44)

                    Text(caption)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .frame(maxWidth: .infinity)

                IslandDismissButton()
            }
            .frame(maxWidth: .infinity)

        case .thinking:
            VStack(spacing: 4) {
                BlobsView(split: true,
                          spin: state.spin,
                          showsMic: !state.isTyping)
                    .frame(width: 60, height: 60)

                Text(caption)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .frame(maxWidth: .infinity)

        case .speaking, .ready:
            VStack(spacing: 8) {
                Image(systemName: state.phase == .speaking ? "speaker.wave.3.fill" : "mic.circle.fill")
                    .font(.title)
                    .foregroundStyle(.white)
                IslandAskButton(title: "Follow up")
            }
            .frame(maxWidth: .infinity)

        case .error:
            VStack(spacing: 8) {
                Text(state.message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                IslandAskButton(title: "Try again")
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var caption: String {
        if !state.transcript.isEmpty { return state.transcript }
        return state.phase == .listening ? "Listening…" : "Thinking…"
    }
}

/// The island's button. Its corners follow the island's own corner radius
/// (ContainerRelativeShape) and the island's side and bottom margins are equal,
/// so it sits concentric with the island's rounded bottom corners.
private struct IslandAskButton: View {
    let title: String

    var body: some View {
        Button(intent: AskAgainIntent()) {
            Label(title, systemImage: "mic.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(Color.white.opacity(0.16), in: ContainerRelativeShape())
                .contentShape(ContainerRelativeShape())
        }
        .buttonStyle(.plain)
    }
}

private struct IslandDismissButton: View {
    var body: some View {
        Button(intent: DismissLiveActivityIntent()) {
            Label("Dismiss", systemImage: "xmark")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(Color.white.opacity(0.16), in: ContainerRelativeShape())
                .contentShape(ContainerRelativeShape())
        }
        .buttonStyle(.plain)
    }
}

private struct DismissButton: View {
    var body: some View {
        Button(intent: DismissLiveActivityIntent()) {
            Label("Dismiss", systemImage: "xmark")
                .font(.footnote.weight(.semibold))
                .frame(maxWidth: .infinity)
        }
        .tint(.white.opacity(0.25))
        .foregroundStyle(.white)
    }
}

private struct AskButton: View {
    let title: String

    var body: some View {
        Button(intent: AskAgainIntent()) {
            Label(title, systemImage: "mic.fill")
                .font(.footnote.weight(.semibold))
                .frame(maxWidth: .infinity)
        }
        .tint(.white.opacity(0.25))
        .foregroundStyle(.white)
    }
}

// MARK: - Compact and minimal (kept to a single small symbol per side, per Apple's guidance)
private struct CompactLeading: View {
    let state: AskState

    var body: some View {
        switch state.phase {
        case .listening:
            Image(systemName: "mic.fill").foregroundStyle(.white)
        case .thinking:
            Image(systemName: "circle.grid.2x2.fill")
                .foregroundStyle(.white)
                .rotationEffect(.degrees(Double(state.spin) * 90))
                .animation(.easeInOut(duration: 1.8), value: state.spin)
        case .speaking:
            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.white)
        case .ready:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.white)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}

private struct CompactTrailing: View {
    let state: AskState

    var body: some View {
        switch state.phase {
        case .listening:
            Image(systemName: "waveform")
                .foregroundStyle(.white)
                .symbolEffect(.variableColor.iterative, isActive: true)
        case .thinking:
            Image(systemName: "ellipsis").foregroundStyle(.white)
        case .speaking:
            Image(systemName: "waveform").foregroundStyle(.white)
        case .ready:
            Image(systemName: "mic.fill").foregroundStyle(.white)
        case .error:
            Image(systemName: "xmark").foregroundStyle(.orange)
        }
    }
}

// MARK: - Lock Screen
private struct LockScreenView: View {
    let state: AskState

    var body: some View {
        HStack(spacing: 14) {
            switch state.phase {
            case .listening, .thinking:
                BlobsView(split: state.phase == .thinking, spin: state.spin, showsMic: !state.isTyping)
                    .frame(width: 60, height: 60)
            case .speaking:
                Image(systemName: "speaker.wave.3.fill").font(.title).foregroundStyle(.white)
            case .ready:
                Image(systemName: "mic.circle.fill").font(.title).foregroundStyle(.white)
            case .error:
                Image(systemName: "exclamationmark.triangle.fill").font(.title).foregroundStyle(.orange)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(state.isTyping ? "Siri AI" : "Siri Conversation")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(3)
                if state.phase == .listening { DismissButton() }
                if state.phase == .error { AskButton(title: "Try again") }
                if state.phase == .speaking || state.phase == .ready { AskButton(title: "Follow up") }
            }
            Spacer(minLength: 0)
        }
        .padding()
    }

    private var detail: String {
        switch state.phase {
        case .listening: return state.transcript.isEmpty ? "Listening…" : state.transcript
        case .thinking: return state.transcript.isEmpty ? "Thinking…" : state.transcript
        case .speaking: return "Speaking…"
        case .ready: return "Tap Follow up to continue"
        case .error: return state.message
        }
    }
}

// MARK: - The metaballs
/// A white circle with a black mic that splits into four elliptical blobs and orbits.
///
/// Live Activities cannot run continuous animations. They only animate when the app sends
/// an update, for up to about two seconds. So the circle splits when `split` flips to true,
/// and every time `spin` goes up by one the blobs turn a quarter turn (the app sends a
/// new `spin` about every 2 seconds, which reads as a slow revolution).
struct BlobsView: View {
    let split: Bool
    let spin: Int
    var showsMic = true

    /// Gooey look = blur, then a harsh contrast. If the island shows a blank or grey box,
    /// set this to 1 to switch the goo effect off.
    private static let gooContrast: Double = 18
    private let animation = Animation.easeInOut(duration: 1.8)

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let circle = side * 0.62
            let orbit = split ? side * 0.28 : 0
            let radial = split ? side * 0.17 : circle        // thickness across the orbit
            let tangential = split ? side * 0.36 : circle    // length along the orbit

            ZStack {
                ZStack {
                    Color.black
                    ZStack {
                        ForEach(0..<4, id: \.self) { index in
                            Ellipse()
                                .fill(Color.white)
                                .frame(width: radial, height: tangential)
                                .offset(x: orbit)
                                .rotationEffect(.degrees(Double(index) * 90))
                        }
                    }
                    .rotationEffect(.degrees(Double(spin) * 90))
                }
                .frame(width: side, height: side)
                .blur(radius: side * 0.05)
                .contrast(Self.gooContrast)

                if showsMic {
                    Image(systemName: "mic.fill")
                        .font(.system(size: circle * 0.42, weight: .semibold))
                        .foregroundStyle(Color.black)
                        .opacity(split ? 0 : 1)
                }
            }
            .frame(width: side, height: side)
            .animation(animation, value: split)
            .animation(animation, value: spin)
        }
    }
}
