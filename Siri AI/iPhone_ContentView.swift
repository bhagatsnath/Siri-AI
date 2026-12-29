import SwiftUI

// iPHONE app target only. Replace the contents of the iPhone's ContentView.swift with this.

struct ContentView: View {
    @StateObject private var store = ChatStore.shared

    var body: some View {
        NavigationStack {
            Group {
                if store.chats.isEmpty {
                    ContentUnavailableView(
                        "No chats yet",
                        systemImage: "applewatch",
                        description: Text("Conversations from your watch will appear here.")
                    )
                } else {
                    List {
                        ForEach(store.chats) { chat in
                            NavigationLink(value: chat.id) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(chat.title)
                                        .font(.headline)
                                        .lineLimit(2)
                                    Text(chat.startedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .onDelete(perform: store.delete)
                    }
                }
            }
            .navigationTitle("Watch Chats")
            .navigationDestination(for: UUID.self) { id in
                ChatDetailView(chatID: id)
            }
        }
    }
}

struct ChatDetailView: View {
    let chatID: UUID
    @StateObject private var store = ChatStore.shared

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(Array((store.chat(withID: chatID)?.turns ?? []).enumerated()), id: \.offset) { _, turn in
                    let isUser = turn.role == "user"
                    HStack {
                        if isUser { Spacer(minLength: 48) }
                        Text(turn.text)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .foregroundStyle(isUser ? Color.white : Color.primary)
                            .background(isUser ? Color.blue : Color(.secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        if !isUser { Spacer(minLength: 48) }
                    }
                }
            }
            .padding()
        }
        .navigationTitle("Chat")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    ContentView()
}
