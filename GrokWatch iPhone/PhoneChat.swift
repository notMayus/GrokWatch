import SwiftUI
import UIKit
import Combine

/// Conecta las pantallas del iPhone con tu historial de Grok (grok.com).
@MainActor
final class ConversationStore: ObservableObject {
    @Published private(set) var models: [GrokModel] = []
    @Published var modelsError: String?

    /// Modo del chat de grok.com (Auto, Rápido o Experto).
    @Published var chatMode = GrokChatMode.saved {
        didSet { GrokChatMode.saved = chatMode }
    }

    /// Modelo que respondió el último mensaje (si grok.com lo informa).
    @Published var lastAnsweredModel: String?

    @Published var selectedModelID: String {
        didSet { UserDefaults.standard.set(selectedModelID, forKey: "selectedModelID") }
    }

    private let api: GrokAPI

    init(api: GrokAPI) {
        self.api = api
        selectedModelID = UserDefaults.standard.string(forKey: "selectedModelID") ?? GrokModel.fallback[0].id
    }

    // MARK: Modelos

    var availableModels: [GrokModel] {
        models.isEmpty ? GrokModel.fallback : models
    }

    var selectedModel: GrokModel {
        availableModels.first { $0.id == selectedModelID } ?? availableModels[0]
    }

    func loadModels(force: Bool = false) async {
        guard force || models.isEmpty else { return }
        do {
            let loaded = try await api.listModels()
            modelsError = nil
            if !loaded.isEmpty {
                models = loaded
                if !loaded.contains(where: { $0.id == selectedModelID }) {
                    selectedModelID = loaded[0].id
                }
            }
        } catch {
            modelsError = error.localizedDescription
        }
    }

    @Published private(set) var grokConversations: [GrokRemoteConversation] = []
    @Published private(set) var grokError: String?
    @Published private(set) var loadingGrok = false
    @Published private(set) var grokPreviews: [String: String] = [:]

    func loadGrokConversations() async {
        loadingGrok = true
        defer { loadingGrok = false }
        do {
            grokConversations = try await api.grokConversations()
            grokError = nil
            let firstOnes = Array(grokConversations.prefix(15))
            Task {
                for conversation in firstOnes {
                    if let messages = try? await api.grokMessages(conversationID: conversation.id),
                       let reply = messages.last(where: { !$0.isUser }) {
                        let preview = GrokFormat.plain(reply.text)
                        grokPreviews[conversation.id] = String((preview.isEmpty && !reply.imageURLs.isEmpty ? "🖼 Imagen" : preview).prefix(160))
                    }
                }
            }
        } catch {
            grokError = error.localizedDescription
        }
    }

    func grokMessages(_ id: String) async throws -> [GrokRemoteMessage] {
        try await api.grokMessages(conversationID: id)
    }

    func imageData(_ url: URL) async throws -> Data {
        try await api.authorizedData(from: url)
    }

    func grokSend(
        _ text: String,
        conversationID: String?,
        parentResponseID: String?,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> String? {
        try await api.grokSend(message: text, conversationID: conversationID,
                               parentResponseID: parentResponseID,
                               mode: chatMode,
                               onModel: { [weak self] in self?.lastAnsweredModel = $0 },
                               onDelta: onDelta)
    }

    func probeGrokHistory() async -> String {
        "🧠 MODELOS DE GROK.COM\n\n" + (await api.probeGrokModels())
            + "\n\n— — —\n\n" + (await api.probeConversations())
    }
}

// MARK: - Pantallas

struct PhoneLoginView: View {
    @EnvironmentObject private var auth: AuthManager
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "sparkles")
                .font(.system(size: 56))
            Text("GrokWatch")
                .font(.largeTitle.bold())

            switch auth.state {
            case .loggedOut, .loggedIn:
                Text("Inicia sesión con tu cuenta de X / xAI para chatear con Grok desde el iPhone.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button("Iniciar sesión") { auth.startLogin() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

            case .requestingCode:
                ProgressView("Pidiendo código…")

            case .waitingForApproval(let userCode, let verificationURL, let qrURL):
                Text("Tu código: \(userCode)")
                    .font(.title2.monospaced().bold())
                Button("Abrir página para aprobar") {
                    let link = qrURL.hasPrefix("http") ? qrURL : "https://\(verificationURL)"
                    if let url = URL(string: link) { openURL(url) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Text("Aprueba con tu cuenta de X y vuelve a esta app. Se conecta sola.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                ProgressView()
                Button("Cancelar", role: .cancel) { auth.cancelLogin() }

            case .error(let message):
                Text(message)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                Button("Reintentar") { auth.startLogin() }
                    .buttonStyle(.borderedProminent)
            }
            Spacer()
        }
        .padding(32)
    }
}

/// Lista de chats = tu historial de Grok (el mismo que ves en el reloj y en la app de Grok).
struct ConversationsView: View {
    @EnvironmentObject private var store: ConversationStore
    @EnvironmentObject private var auth: AuthManager
    @State private var path = NavigationPath()
    @State private var probeResult: String?
    @State private var probing = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(spacing: 10) {
                    if store.loadingGrok && store.grokConversations.isEmpty {
                        HStack {
                            ProgressView()
                            Text("Cargando tu historial de Grok…")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 40)
                    }
                    if let error = store.grokError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .padding()
                    }
                    if !store.loadingGrok && store.grokError == nil && store.grokConversations.isEmpty {
                        Text("Todavía no hay conversaciones. Desliza hacia el centro para empezar un chat.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.top, 40)
                    }
                    ForEach(store.grokConversations) { conversation in
                        NavigationLink(value: conversation) {
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(conversation.title)
                                        .font(.headline)
                                        .lineLimit(1)
                                    if let preview = store.grokPreviews[conversation.id] {
                                        Text(preview)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                    if let date = conversation.modifyTime {
                                        Text(date.formatted(.relative(presentation: .named)))
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .refreshable { await store.loadGrokConversations() }
            .navigationTitle("Conversaciones")
            .navigationDestination(for: GrokRemoteConversation.self) { conversation in
                GrokConversationView(conversation: conversation)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Actualizar modelos") {
                            Task { await store.loadModels(force: true) }
                        }
                        Button("Probar modelos e historial") {
                            probing = true
                            Task {
                                probeResult = await store.probeGrokHistory()
                                probing = false
                            }
                        }
                        Button("Cerrar sesión", role: .destructive) { auth.logout() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .task {
                await store.loadModels()
                if store.grokConversations.isEmpty { await store.loadGrokConversations() }
            }
            .overlay {
                if probing {
                    ProgressView("Probando…")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .sheet(isPresented: Binding(get: { probeResult != nil }, set: { if !$0 { probeResult = nil } })) {
                NavigationStack {
                    ScrollView {
                        Text(probeResult ?? "")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle("Prueba de Grok")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            ShareLink(item: probeResult ?? "")
                        }
                    }
                }
            }
        }
    }
}

/// Una conversación de tu historial de grok.com: puedes leerla y seguir escribiendo.
/// Lo que escribas aquí también aparece en la app oficial de Grok.
struct GrokConversationView: View {
    @EnvironmentObject private var store: ConversationStore
    let conversation: GrokRemoteConversation

    @State private var conversationID = ""
    @State private var messages: [GrokRemoteMessage] = []
    @State private var loading = false
    @State private var error: String?
    @State private var draft = ""
    @State private var sending = false
    @State private var streaming = ""
    @State private var sendTask: Task<Void, Never>?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    if loading {
                        ProgressView("Cargando mensajes…")
                            .padding(.top, 40)
                    }
                    if !loading && messages.isEmpty && !sending {
                        ContentUnavailableView(
                            "Conversación en Grok",
                            systemImage: "sparkles",
                            description: Text("Lo que escribas aquí también aparecerá en la app de Grok.")
                        )
                        .padding(.top, 60)
                    }
                    ForEach(messages) { message in
                        GrokBubble(isUser: message.isUser, text: message.text, images: message.imageURLs)
                    }
                    if sending {
                        if streaming.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Grok está pensando…")
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                        } else {
                            GrokBubble(isUser: false, text: streaming)
                        }
                    }
                    if let error {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: streaming) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
        .safeAreaInset(edge: .bottom) { inputBar }
        .navigationTitle(conversation.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Modo", selection: $store.chatMode) {
                        ForEach(GrokChatMode.allCases) { mode in
                            Label(mode.label, systemImage: mode == .expert ? "brain" : mode == .fast ? "bolt" : "sparkles")
                                .tag(mode)
                        }
                    }
                    if let model = store.lastAnsweredModel {
                        Section("Último mensaje respondido por") {
                            Text(model)
                        }
                    }
                } label: {
                    VStack(spacing: 0) {
                        Text(store.chatMode.label)
                            .font(.subheadline)
                        if let model = store.lastAnsweredModel {
                            Text(model)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .task {
            conversationID = conversation.id
            await reload()
        }
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Escribe a Grok…", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .padding(.leading, 16)
                .padding(.vertical, 12)
            Button {
                if sending {
                    sendTask?.cancel()
                } else {
                    send()
                }
            } label: {
                Image(systemName: sending ? "stop.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 32))
            }
            .disabled(!sending && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .padding(.trailing, 6)
            .padding(.bottom, 5)
        }
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 26))
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func reload() async {
        guard !conversationID.isEmpty else { return }
        loading = messages.isEmpty
        do {
            messages = try await store.grokMessages(conversationID)
            error = nil
        } catch {
            self.error = "No se pudieron cargar los mensajes: \(error.localizedDescription)"
        }
        loading = false
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        error = nil
        let parent = messages.last { !$0.id.hasPrefix("local-") }?.id
        messages.append(GrokRemoteMessage(id: "local-\(UUID().uuidString)", isUser: true, text: text, createTime: Date()))
        streaming = ""
        sending = true

        sendTask = Task {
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
                // Si grok.com todavía no devolvió la respuesta guardada, se muestra la recibida.
                if !reply.isEmpty && !(messages.last.map { !$0.isUser } ?? false) {
                    messages.append(GrokRemoteMessage(id: "local-\(UUID().uuidString)", isUser: false, text: reply, createTime: Date()))
                }
            } catch is CancellationError {
            } catch let urlError as URLError where urlError.code == .cancelled {
            } catch {
                self.error = "No se pudo enviar: \(error.localizedDescription)"
                if !streaming.isEmpty {
                    messages.append(GrokRemoteMessage(id: "local-\(UUID().uuidString)", isUser: false, text: streaming, createTime: Date()))
                }
            }
            streaming = ""
            sending = false
            await store.loadGrokConversations()
        }
    }
}

/// Pantalla central del iPhone: un chat nuevo que se guarda en tu historial de Grok.
struct PhoneNewChatView: View {
    @EnvironmentObject private var store: ConversationStore
    @State private var session = UUID()

    var body: some View {
        NavigationStack {
            GrokConversationView(conversation: GrokRemoteConversation(id: "", title: "Nuevo chat", modifyTime: nil))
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
        }
        .task { await store.loadModels() }
    }
}


// MARK: - Burbujas con formato e imágenes (historial de Grok)

struct GrokBubble: View {
    let isUser: Bool
    let text: String
    var images: [URL] = []

    var body: some View {
        HStack {
            if isUser { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 8) {
                if isUser {
                    Text(text)
                } else if !GrokFormat.clean(text).isEmpty {
                    GrokRichText(text: text)
                }
                ForEach(images, id: \.self) { url in
                    GrokImageView(url: url)
                }
            }
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .foregroundStyle(isUser ? Color.white : Color.primary)
            .background(
                isUser ? Color.blue : Color(uiColor: .secondarySystemBackground),
                in: RoundedRectangle(cornerRadius: 18)
            )
            if !isUser { Spacer(minLength: 40) }
        }
    }
}

/// Muestra títulos, párrafos, viñetas, tablas y código de una respuesta de Grok.
struct GrokRichText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(GrokFormat.blocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let title, let level):
                    Text(Self.inline(title))
                        .font(level <= 2 ? .headline : .subheadline.bold())
                        .padding(.top, 2)
                case .paragraph(let body):
                    Text(Self.inline(body))
                case .bullet(let item):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                        Text(Self.inline(item))
                    }
                case .table(let rows):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                                GridRow {
                                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                        Text(Self.inline(cell))
                                            .font(index == 0 ? .caption.bold() : .caption)
                                            .frame(maxWidth: 180, alignment: .leading)
                                    }
                                }
                                if index == 0 { Divider() }
                            }
                        }
                        .padding(8)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                    }
                case .code(let body):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(body)
                            .font(.caption.monospaced())
                            .padding(8)
                    }
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

/// Imagen de Grok: se descarga con tu sesión porque grok.com las protege.
struct GrokImageView: View {
    @EnvironmentObject private var store: ConversationStore
    let url: URL
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else if failed {
                Label("No se pudo cargar la imagen", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 180)
                    .overlay(ProgressView())
            }
        }
        .frame(maxWidth: 280)
        .task(id: url) {
            if let data = try? await store.imageData(url), let loaded = UIImage(data: data) {
                image = loaded
            } else {
                failed = true
            }
        }
    }
}
