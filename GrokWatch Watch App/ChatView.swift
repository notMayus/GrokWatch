import SwiftUI

struct MessageBubble: View {
    let message: ChatMessage

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 16) }
            Text(Self.render(message.text))
                .font(.footnote)
                .padding(8)
                .background(
                    message.role == .user ? Color.blue.opacity(0.8) : Color.gray.opacity(0.3),
                    in: RoundedRectangle(cornerRadius: 12)
                )
            if message.role == .assistant { Spacer(minLength: 16) }
        }
    }

    /// Muestra negritas, cursivas y código simples de la respuesta.
    private static func render(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

// MARK: - Modo Live

struct LiveView: View {
    @ObservedObject var live: LiveSession

    private var color: Color {
        switch live.phase {
        case .speaking: return .purple
        case .listening: return .green
        case .thinking: return .indigo
        case .failed: return .orange
        default: return .blue
        }
    }

    private var icon: String {
        switch live.phase {
        case .speaking: return "waveform"
        case .listening: return "mic.fill"
        case .thinking: return "brain"
        case .failed: return "exclamationmark.triangle.fill"
        default: return "phone.fill"
        }
    }

    private var status: String {
        switch live.phase {
        case .idle: return "Toca para hablar con Grok"
        case .connecting: return "Conectando…"
        case .listening:
            return live.thinkMode ? "Te escucho… (toca para enviar ya)" : "Te escucho… habla"
        case .thinking: return "\(live.thinkModel) pensando… toca para cancelar"
        case .speaking: return "Grok habla · toca para interrumpir"
        case .failed(let message): return message
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Button {
                    switch live.phase {
                    case .idle, .failed:
                        Task { await live.start() }
                    case .speaking, .thinking:
                        live.interrupt()
                    case .listening:
                        if live.thinkMode { live.sendNow() }
                    default:
                        break
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(color.gradient)
                            .frame(width: 88, height: 88)
                        if live.phase == .connecting {
                            ProgressView()
                        } else {
                            Image(systemName: icon)
                                .font(.system(size: 34, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .buttonStyle(.plain)

                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if !live.isActive {
                    Picker("Modo", selection: $live.thinkMode) {
                        Text("Rápido (voz)").tag(false)
                        Text("Pensado (\(live.thinkModel))").tag(true)
                    }
                    .pickerStyle(.navigationLink)
                }

                if live.isActive {
                    Button("Terminar", role: .destructive) { live.stop() }
                }

                if !live.diagnostics.isEmpty {
                    Text(live.diagnostics)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let notice = live.notice {
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                if !live.userText.isEmpty {
                    Text("Tú: \(live.userText)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !live.grokText.isEmpty {
                    Text(live.grokText)
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 4)
        }
        .navigationTitle("Live")
        .onDisappear { live.stop() }
    }
}


// MARK: - Historial de Grok en el reloj

/// Historial: tus últimos 5 chats de grok.com con el comienzo de la última respuesta de Grok.
/// Se llega deslizando de izquierda a derecha desde el chat.
struct WatchHistoryView: View {
    @EnvironmentObject private var store: ChatStore
    @State private var conversations: [GrokRemoteConversation] = []
    @State private var previews: [String: String] = [:]
    @State private var loading = false
    @State private var error: String?
    @State private var lastLoad: Date?

    private let limit = 5

    var body: some View {
        List {
            if loading && conversations.isEmpty {
                ProgressView()
            }
            if let error {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            ForEach(conversations) { conversation in
                NavigationLink {
                    WatchGrokChatView(conversation: conversation)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(conversation.title)
                            .font(.footnote.bold())
                            .lineLimit(2)
                        if let preview = previews[conversation.id] {
                            Text(preview)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        } else {
                            Text("…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .navigationTitle("Historial")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SettingsView()
                } label: {
                    Image(systemName: "gearshape")
                }
            }
        }
        .onAppear {
            // Recarga al volver a esta pantalla, como máximo cada 30 segundos.
            if lastLoad.map({ Date().timeIntervalSince($0) > 30 }) ?? true {
                Task { await load() }
            }
        }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        lastLoad = Date()
        do {
            conversations = Array(try await store.grokConversations().prefix(limit))
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        loading = false

        for conversation in conversations {
            if let messages = try? await store.grokMessages(conversation.id),
               let reply = messages.last(where: { !$0.isUser }) {
                let preview = GrokFormat.plain(reply.text)
                previews[conversation.id] = String((preview.isEmpty && !reply.imageURLs.isEmpty ? "🖼 Imagen" : preview).prefix(140))
            }
        }
    }
}

/// Una conversación de grok.com en el reloj: ves los últimos mensajes y puedes seguirla.
struct WatchGrokChatView: View {
    @EnvironmentObject private var store: ChatStore
    let conversation: GrokRemoteConversation

    @State private var conversationID = ""
    @State private var messages: [GrokRemoteMessage] = []
    @State private var loading = false
    @State private var error: String?
    @State private var draft = ""
    @State private var sending = false
    @State private var streaming = ""

    private let visibleLimit = 30

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if loading {
                        ProgressView()
                    }
                    if !loading && messages.isEmpty && !sending {
                        Text("Pregúntale algo a Grok.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    if messages.count > visibleLimit {
                        Text("Últimos \(visibleLimit) mensajes")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(messages.suffix(visibleLimit)) { message in
                        MessageBubble(message: ChatMessage(
                            role: message.isUser ? .user : .assistant,
                            text: Self.watchText(message)
                        ))
                    }
                    if sending {
                        if streaming.isEmpty {
                            HStack(spacing: 6) {
                                ProgressView().frame(width: 20, height: 20)
                                Text("Pensando…")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            MessageBubble(message: ChatMessage(role: .assistant, text: GrokFormat.plain(streaming)))
                        }
                    }
                    if let error {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                    if let model = store.lastAnsweredModel {
                        Text("Respondió: \(model)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    TextField("Escribe o dicta…", text: $draft)
                        .onSubmit(send)
                        .disabled(sending)
                        .id("input")
                }
                .padding(.horizontal, 2)
            }
            .onChange(of: messages.count) { _, _ in
                proxy.scrollTo("input", anchor: .bottom)
            }
            .onChange(of: streaming) { _, _ in
                proxy.scrollTo("input", anchor: .bottom)
            }
        }
        .navigationTitle(conversation.title)
        .task {
            conversationID = conversation.id
            await reload()
        }
    }

    /// Texto adaptado al reloj: sin etiquetas internas y con aviso si hay imágenes.
    static func watchText(_ message: GrokRemoteMessage) -> String {
        let body = message.isUser ? message.text : GrokFormat.plain(message.text)
        guard !message.imageURLs.isEmpty else { return body }
        let notice = message.imageURLs.count == 1 ? "🖼 Imagen (mírala en el iPhone)" : "🖼 \(message.imageURLs.count) imágenes (míralas en el iPhone)"
        return body.isEmpty ? notice : body + "\n" + notice
    }

    private func reload() async {
        guard !conversationID.isEmpty else { return }
        loading = messages.isEmpty
        do {
            messages = try await store.grokMessages(conversationID)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        draft = ""
        error = nil
        let parent = messages.last { !$0.id.hasPrefix("local-") }?.id
        messages.append(GrokRemoteMessage(id: "local-\(UUID().uuidString)", isUser: true, text: text, createTime: Date()))
        streaming = ""
        sending = true

        Task {
            do {
                let newID = try await store.grokSend(
                    text,
                    conversationID: conversationID.isEmpty ? nil : conversationID,
                    parentResponseID: parent
                ) { piece in
                    streaming += piece
                }
                if let newID { conversationID = newID }
                let reply = streaming
                await reload()
                if !reply.isEmpty && !(messages.last.map { !$0.isUser } ?? false) {
                    messages.append(GrokRemoteMessage(id: "local-\(UUID().uuidString)", isUser: false, text: reply, createTime: Date()))
                }
            } catch {
                self.error = "No se pudo enviar: \(error.localizedDescription)"
                if !streaming.isEmpty {
                    messages.append(GrokRemoteMessage(id: "local-\(UUID().uuidString)", isUser: false, text: streaming, createTime: Date()))
                }
            }
            streaming = ""
            sending = false
        }
    }
}


/// Pantalla principal del reloj: un chat nuevo que se guarda en tu historial de Grok.
struct WatchMainChatView: View {
    @EnvironmentObject private var store: ChatStore
    @State private var session = UUID()

    var body: some View {
        WatchGrokChatView(conversation: GrokRemoteConversation(id: "", title: "Chat", modifyTime: nil))
            .id(session)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        session = UUID()
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                }
            }
            .task { await store.loadModels() }
    }
}
