import MessageUI
import SwiftUI
import UIKit

// iPHONE app target only.

/// All quick actions available for an assistant response.
/// Add new cases here to expose them in the Quick Actions menu.
enum QuickAction: String, CaseIterable, Identifiable {
    case message
    case mail
    case share

    var id: String { rawValue }

    var title: String {
        switch self {
        case .message:
            return "Message this"
        case .mail:
            return "Mail this"
        case .share:
            return "Share"
        }
    }

    var systemImage: String {
        switch self {
        case .message:
            return "message.fill"
        case .mail:
            return "envelope.fill"
        case .share:
            return "square.and.arrow.up"
        }
    }
}

/// Compact dropdown menu placed beside the Sources toggle on assistant replies.
struct QuickActionsMenu: View {
    let responseText: String

    @Environment(\.openURL) private var openURL
    @State private var activeSheet: QuickActionSheet?
    @State private var unavailableMessage: String?

    var body: some View {
        Menu {
            ForEach(QuickAction.allCases) { action in
                Button {
                    perform(action)
                } label: {
                    Label(action.title, systemImage: action.systemImage)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 10))
                Text("Quick Actions")
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .message:
                MessageComposeView(body: responseText)
                    .ignoresSafeArea()
            case .mail:
                MailComposeView(body: responseText)
                    .ignoresSafeArea()
            case .share:
                ShareSheetView(activityItems: [responseText])
                    .presentationDetents([.medium, .large])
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

    private func perform(_ action: QuickAction) {
        switch action {
        case .message:
            if MFMessageComposeViewController.canSendText() {
                activeSheet = .message
            } else {
                unavailableMessage = "Messages is not available on this device."
            }
        case .mail:
            if MFMailComposeViewController.canSendMail() {
                activeSheet = .mail
            } else if let mailtoURL = mailtoFallbackURL(body: responseText) {
                openURL(mailtoURL) { accepted in
                    if !accepted {
                        unavailableMessage = "Mail is not configured on this device."
                    }
                }
            } else {
                unavailableMessage = "Mail is not configured on this device."
            }
        case .share:
            activeSheet = .share
        }
    }

    private func mailtoFallbackURL(body: String) -> URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.queryItems = [URLQueryItem(name: "body", value: body)]
        return components.url
    }
}

// MARK: - Sheet presentation

private enum QuickActionSheet: String, Identifiable {
    case message
    case mail
    case share

    var id: String { rawValue }
}

// MARK: - Messages composer

struct MessageComposeView: UIViewControllerRepresentable {
    let body: String

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let controller = MFMessageComposeViewController()
        controller.messageComposeDelegate = context.coordinator
        controller.body = body
        return controller
    }

    func updateUIViewController(_ uiViewController: MFMessageComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        func messageComposeViewController(
            _ controller: MFMessageComposeViewController,
            didFinishWith result: MessageComposeResult
        ) {
            controller.dismiss(animated: true)
        }
    }
}

// MARK: - Mail composer

struct MailComposeView: UIViewControllerRepresentable {
    let body: String
    var subject: String = ""

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let controller = MFMailComposeViewController()
        controller.mailComposeDelegate = context.coordinator
        if !subject.isEmpty {
            controller.setSubject(subject)
        }
        controller.setMessageBody(body, isHTML: false)
        return controller
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        func mailComposeController(
            _ controller: MFMailComposeViewController,
            didFinishWith result: MFMailComposeResult,
            error: Error?
        ) {
            controller.dismiss(animated: true)
        }
    }
}

// MARK: - Share sheet

struct ShareSheetView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
