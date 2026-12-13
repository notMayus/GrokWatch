import SwiftUI

@main
struct GrokWatchApp: App {
    @StateObject private var auth = AuthManager()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(auth)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var auth: AuthManager

    var body: some View {
        if auth.isLoggedIn {
            ChatContainer(auth: auth)
        } else {
            LoginView()
        }
    }
}

struct ChatContainer: View {
    @StateObject private var store: ChatStore
    @StateObject private var live: LiveSession
    @State private var page = 1

    init(auth: AuthManager) {
        _store = StateObject(wrappedValue: ChatStore(api: GrokAPI(auth: auth)))
        _live = StateObject(wrappedValue: LiveSession(auth: auth))
    }

    var body: some View {
        NavigationStack {
            // Desliza a los lados: Historial ← Chat → Live. Abre en el Chat.
            TabView(selection: $page) {
                WatchHistoryView().tag(0)
                WatchMainChatView().tag(1)
                LiveView(live: live).tag(2)
            }
            .tabViewStyle(.page)
        }
        .environmentObject(store)
    }
}
