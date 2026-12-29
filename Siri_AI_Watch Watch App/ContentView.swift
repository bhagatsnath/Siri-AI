import SwiftUI
import WatchKit

struct ContentView: View {
    private let gemini = GeminiService()

    @State private var appState: AssistantState = .idle
    @State private var input = ""
    @State private var requestTask: Task<Void, Never>?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let orbDiameter = min(geometry.size.width, geometry.size.height) * 0.56

            ZStack {
                Color.black.ignoresSafeArea()

                switch appState {
                case .idle:
                    orbStage(orbDiameter: orbDiameter)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                case .thinking:
                    thinkingStage(orbDiameter: orbDiameter)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                case .response(let text):
                    ResponseView(responseText: text, onDismiss: resetToIdle)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                case .error(let error):
                    errorStage(error: error)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.32), value: appState)
        }
    }

    // MARK: - Stages
    @ViewBuilder
    private func orbStage(orbDiameter: CGFloat) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 4)

            ZStack {
                // Text field sits UNDER the orb: tapping it opens the system input
                // sheet (dictation / scribble / keyboard). Its default background is
                // clipped to a circle slightly smaller than the orb, so the orb hides it.
                TextField("", text: $input)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .submitLabel(.send)
                    .focused($fieldFocused)
                    .frame(width: orbDiameter * 0.9, height: orbDiameter * 0.9)
                    .clipShape(Circle())
                    .contentShape(Circle())
                    .onSubmit(submit)

                // Orb on top; taps pass through to the field underneath.
                ListeningAnimationView(isListening: false, audioLevel: 0, baseDiameter: orbDiameter)
                    .allowsHitTesting(false)

                // Double tap (Series 9+ / Ultra 2, watchOS 11+) focuses the field,
                // which should open the same input sheet as tapping the orb.
                Button { fieldFocused = true } label: { Color.clear }
                    .buttonStyle(.plain)
                    .frame(width: orbDiameter * 0.9, height: orbDiameter * 0.9)
                    .allowsHitTesting(false)
                    .handGestureShortcut(.primaryAction)
            }
            .frame(width: orbDiameter * 1.35, height: orbDiameter * 1.35)

            Text("Tap to Speak")
                .font(.system(size: 12, weight: .regular, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.38))
                .frame(height: 34)
                .padding(.bottom, 4)
        }
    }

    @ViewBuilder
    private func thinkingStage(orbDiameter: CGFloat) -> some View {
        VStack(spacing: 10) {
            Spacer()
            ThinkingAnimationView(baseDiameter: orbDiameter * 0.95)
                .frame(width: orbDiameter * 1.3, height: orbDiameter * 1.3)
            Text("Thinking")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.45))
                .tracking(0.6)
            Spacer()
        }
    }

    @ViewBuilder
    private func errorStage(error: AssistantError) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(Color.orange.opacity(0.9))

                Text(error.localizedDescription)
                    .font(.system(size: 13, weight: .regular, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)

                Button(action: resetToIdle) {
                    Text("Try Again")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.16)))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 8)
        }
    }

    // MARK: - Actions
    /// Called when the user confirms the dictated text in the system sheet.
    private func submit() {
        let question = input.trimmingCharacters(in: .whitespacesAndNewlines)
        input = ""
        fieldFocused = false
        guard !question.isEmpty else { return }

        WKInterfaceDevice.current().play(.start)
        appState = .thinking

        requestTask?.cancel()
        requestTask = Task {
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                let reply = try await gemini.generateResponse(for: question)
                guard !Task.isCancelled else { return }
                WKInterfaceDevice.current().play(.success)
                appState = .response(reply)
            } catch is CancellationError {
                // User dismissed; state already reset.
            } catch let error as AssistantError {
                guard !Task.isCancelled else { return }
                fail(with: error)
            } catch {
                guard !Task.isCancelled else { return }
                fail(with: .networkFailure(error.localizedDescription))
            }
        }
    }

    private func fail(with error: AssistantError) {
        WKInterfaceDevice.current().play(.failure)
        appState = .error(error)
    }

    private func resetToIdle() {
        requestTask?.cancel()
        input = ""
        fieldFocused = false
        appState = .idle
    }
}
