import SwiftUI
import UIKit
import Combine

/// App de iPhone de GrokWatch: hace de puente para el modo Live del reloj.
/// El Apple Watch no permite conexiones de voz en tiempo real, así que el reloj
/// le pasa tu voz al iPhone, el iPhone habla con Grok y le devuelve la voz al reloj.
@main
struct GrokPhoneApp: App {
    @StateObject private var auth = AuthManager()

    init() {
        PhoneRelay.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            PhoneRootView()
                .environmentObject(auth)
        }
    }
}

struct PhoneRootView: View {
    @EnvironmentObject private var auth: AuthManager

    var body: some View {
        if auth.isLoggedIn {
            PhoneMainView(auth: auth)
        } else {
            PhoneLoginView()
        }
    }
}

struct PhoneMainView: View {
    @StateObject private var store: ConversationStore
    @State private var page = 1
    @Namespace private var barNamespace

    init(auth: AuthManager) {
        _store = StateObject(wrappedValue: ConversationStore(api: GrokAPI(auth: auth)))
        PhoneRelay.shared.tokenProvider = { try await auth.validAccessToken() }
    }

    var body: some View {
        // Desliza: Conversaciones ← Nuevo chat → Live. Abre en el centro.
        TabView(selection: $page) {
            ConversationsView().tag(0)
            PhoneNewChatView().tag(1)
            BridgeView().tag(2)
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        // Accesos rápidos abajo, con Liquid Glass: tocar un ícono lleva directo a esa pantalla.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 4) {
                quickButton(0, title: "Historial", icon: "clock.arrow.circlepath")
                quickButton(1, title: "Nuevo chat", icon: "square.and.pencil")
                quickButton(2, title: "Live", icon: "phone.fill")
            }
            .padding(6)
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: page)
            .glassEffect(.regular.interactive(), in: .capsule)
            .padding(.horizontal, 28)
            .padding(.bottom, 2)
        }
        .environmentObject(store)
    }

    private func quickButton(_ tag: Int, title: String, icon: String) -> some View {
        let selected = page == tag
        return Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { page = tag }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 21, weight: .semibold))
                    .symbolVariant(.fill)
                Text(title)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background {
                if selected {
                    Capsule()
                        .fill(Color.primary.opacity(0.07))
                        .matchedGeometryEffect(id: "pill", in: barNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

@MainActor
final class BridgeStatus: ObservableObject {
    static let shared = BridgeStatus()

    @Published var watchConnected = false
    @Published var grokConnected = false
    @Published var log: [String] = []

    func add(_ line: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        log.append("\(time)  \(line)")
        if log.count > 80 { log.removeFirst(log.count - 80) }
    }
}

struct BridgeView: View {
    @ObservedObject private var status = BridgeStatus.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(status.watchConnected ? "Reloj conectado" : "Esperando al reloj…",
                          systemImage: status.watchConnected ? "applewatch.radiowaves.left.and.right" : "applewatch.slash")
                        .foregroundStyle(status.watchConnected ? .green : .secondary)
                    Label(status.grokConnected ? "Conversación Live activa" : "Live inactivo",
                          systemImage: status.grokConnected ? "waveform" : "waveform.slash")
                        .foregroundStyle(status.grokConnected ? .purple : .secondary)
                } footer: {
                    Text("Puedes salir de esta app: el reloj la despierta sola cuando inicias el modo Live. Solo no la cierres deslizándola hacia arriba en el selector de apps.")
                }

                Section("Actividad") {
                    if status.log.isEmpty {
                        Text("Todavía no hay actividad.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(status.log.reversed().enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption.monospaced())
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationTitle("Modo Live")
        }
    }
}
