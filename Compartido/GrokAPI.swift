import Foundation

struct GrokModel: Identifiable, Hashable {
    let id: String
    let name: String?
    let supportsReasoningEffort: Bool

    var displayName: String {
        if let name, !name.isEmpty { return name }
        return id
    }

    /// Se usa si todavía no se pudo cargar la lista real de tu cuenta.
    static let fallback: [GrokModel] = [
        GrokModel(id: "grok-4.7", name: "Grok 4.7", supportsReasoningEffort: true),
        GrokModel(id: "grok-4.6", name: "Grok 4.6", supportsReasoningEffort: true),
    ]

    static func guessSupportsEffort(_ id: String) -> Bool {
        let lower = id.lowercased()
        if lower.contains("non-reasoning") { return false }
        return ["grok-4.5", "grok-4.6", "grok-4.7"].contains { lower.hasPrefix($0) }
    }
}

/// Habla con el servidor de chat de Grok usando tu sesión.
@MainActor
final class GrokAPI {
    private let auth: AuthManager

    init(auth: AuthManager) {
        self.auth = auth
    }

    // MARK: - Lista de modelos

    func listModels() async throws -> [GrokModel] {
        var token = try await auth.validAccessToken()
        var result = try await URLSession.shared.data(for: makeRequest(path: "models", model: nil, token: token))
        if Self.status(result.1) == 401 {
            token = try await auth.refresh()
            result = try await URLSession.shared.data(for: makeRequest(path: "models", model: nil, token: token))
        }
        if Self.adoptRequiredVersion(status: Self.status(result.1), data: result.0) {
            result = try await URLSession.shared.data(for: makeRequest(path: "models", model: nil, token: token))
        }
        let (data, response) = result
        let status = Self.status(response)
        guard (200..<300).contains(status) else { throw AppError.http(status, data) }

        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["data"] as? [[String: Any]] else {
            throw AppError("La lista de modelos llegó en un formato inesperado.")
        }

        let excluded = ["imagine", "embedding", "tts"]
        let models: [GrokModel] = list.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            let lower = id.lowercased()
            guard lower.hasPrefix("grok"), !excluded.contains(where: { lower.contains($0) }) else { return nil }
            let flag = item["supports_reasoning_effort"] as? Bool
            return GrokModel(
                id: id,
                name: item["name"] as? String,
                supportsReasoningEffort: flag ?? GrokModel.guessSupportsEffort(id)
            )
        }
        return models.sorted { $0.id > $1.id }
    }

    // MARK: - Utilidades

    private func makeRequest(path: String, model: String?, token: String) -> URLRequest {
        var request = URLRequest(url: Config.proxyBaseURL.appendingPathComponent(path))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in GrokHeaders.proxy(model: model) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return request
    }

    /// Si el servidor pide una versión más nueva (error 426), la guarda y devuelve true para reintentar.
    private static func adoptRequiredVersion(status: Int, data: Data) -> Bool {
        guard status == 426,
              let text = String(data: data, encoding: .utf8),
              let range = text.range(of: #"version ([0-9]+(\.[0-9]+)+) or later"#, options: .regularExpression)
        else { return false }
        let version = text[range]
            .replacingOccurrences(of: "version ", with: "")
            .replacingOccurrences(of: " or later", with: "")
        guard version != GrokHeaders.clientVersion else { return false }
        UserDefaults.standard.set(version, forKey: "clientVersion")
        return true
    }

    private static func status(_ response: URLResponse) -> Int {
        (response as? HTTPURLResponse)?.statusCode ?? 0
    }
}

// MARK: - Prueba del modo Live (voz en tiempo real)

extension GrokAPI {
    /// Intenta abrir el servicio de voz en tiempo real de Grok con tu sesión
    /// y pedirle una respuesta corta. Devuelve un resumen para mostrar en pantalla.
    func probeRealtime() async -> String {
        let token: String
        do {
            token = try await auth.validAccessToken()
        } catch {
            return "Sin sesión: \(error.localizedDescription)"
        }
        let candidates = [
            "wss://api.x.ai/v1/realtime?model=grok-voice-latest",
            "wss://cli-chat-proxy.grok.com/v1/realtime?model=grok-voice-latest",
        ]
        var lines: [String] = []
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            lines.append(await probe(url: url, token: token))
        }
        return lines.joined(separator: "\n\n")
    }

    private func probe(url: URL, token: String) async -> String {
        let host = url.host ?? "?"
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if host.hasSuffix("grok.com") {
            for (key, value) in GrokHeaders.proxy(model: nil) {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        let socket = URLSession.shared.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }

        let messages = [
            #"{"type":"session.update","session":{"instructions":"Responde en español, muy breve.","turn_detection":null}}"#,
            #"{"type":"conversation.item.create","item":{"type":"message","role":"user","content":[{"type":"input_text","text":"Di hola en una palabra."}]}}"#,
            #"{"type":"response.create"}"#,
        ]
        do {
            for message in messages {
                try await socket.send(.string(message))
            }
        } catch {
            let status = (socket.response as? HTTPURLResponse)?.statusCode
            return "❌ \(host): no conectó" + (status.map { " (HTTP \($0))" } ?? "") + " — \(error.localizedDescription)"
        }

        let timer = Task {
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            socket.cancel(with: .goingAway, reason: nil)
        }
        var events: [String] = []
        var gotAudio = false
        while events.count < 60 {
            guard let message = try? await socket.receive() else { break }
            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = object["type"] as? String else { continue }
            if type == "error" {
                events.append("error: \(text.prefix(250))")
            } else if !events.contains(type) {
                events.append(type)
            }
            if type.contains("audio.delta") { gotAudio = true }
            if type == "response.done" { break }
        }
        timer.cancel()

        if events.isEmpty {
            let status = (socket.response as? HTTPURLResponse)?.statusCode
            return "❌ \(host): sin respuesta" + (status.map { " (HTTP \($0))" } ?? "")
        }
        let verdict = gotAudio ? "✅" : "⚠️"
        return "\(verdict) \(host):\n" + events.joined(separator: "\n")
    }
}


// MARK: - Prueba: ¿se puede leer el historial de Grok?

extension GrokAPI {
    /// Consulta varias direcciones posibles del historial de Grok con tu sesión
    /// y devuelve qué respondió cada una (código y el comienzo de la respuesta).
    func probeConversations() async -> String {
        let token: String
        do {
            token = try await auth.validAccessToken()
        } catch {
            return "Sin sesión: \(error.localizedDescription)"
        }
        var lines: [String] = ["🔑 Permisos de tu sesión: \(Self.scopes(inToken: token))"]
        let candidates = [
            "https://cli-chat-proxy.grok.com/v1/user",
            "https://cli-chat-proxy.grok.com/v1/conversations",
            "https://api.x.ai/v1/conversations",
            "https://grok.com/rest/app-chat/conversations?pageSize=10",
        ]
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if url.host?.hasSuffix("grok-cli") == true || url.host?.hasPrefix("cli-chat-proxy") == true {
                for (key, value) in GrokHeaders.proxy(model: nil) {
                    request.setValue(value, forHTTPHeaderField: key)
                }
            }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let body = String(data: data.prefix(300), encoding: .utf8) ?? "(sin texto)"
                let icon = (200..<300).contains(status) ? "✅" : "❌"
                lines.append("\(icon) \(url.host ?? "")\(url.path) → \(status)\n\(body)")
            } catch {
                lines.append("❌ \(url.host ?? "")\(url.path) → \(error.localizedDescription)")
            }
        }
        return lines.joined(separator: "\n\n")
    }

    /// Lee los permisos que vienen dentro de la sesión (token JWT), si los trae.
    private static func scopes(inToken token: String) -> String {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return "(no se pueden leer)" }
        var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "(no se pueden leer)"
        }
        if let scope = claims["scope"] as? String { return scope }
        if let scope = claims["scp"] as? [String] { return scope.joined(separator: " ") }
        if let scope = claims["scp"] as? String { return scope }
        return "(el token no los incluye)"
    }
}

// MARK: - Historial de Grok (grok.com)
//
// Usa las mismas direcciones internas que la web de grok.com. No están documentadas
// para otras apps, así que xAI podría cambiarlas en el futuro.

struct GrokRemoteConversation: Identifiable, Hashable {
    let id: String
    let title: String
    let modifyTime: Date?
}

struct GrokRemoteMessage: Identifiable, Hashable {
    let id: String
    let isUser: Bool
    let text: String
    let createTime: Date?
    var imageURLs: [URL] = []
}

extension GrokAPI {
    private static let grokWebBase = "https://grok.com/rest/app-chat"

    private static func parseDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }

    /// Petición a grok.com con tu sesión. Renueva la sesión una vez si hace falta.
    private func grokWebRequest(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        guard let url = URL(string: Self.grokWebBase + path) else { throw AppError("Dirección inválida.") }
        let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) }

        func build(_ token: String) -> URLRequest {
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = 30
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let bodyData {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = bodyData
            }
            return request
        }

        var token = try await auth.validAccessToken()
        var (data, response) = try await URLSession.shared.data(for: build(token))
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            token = try await auth.refresh()
            (data, response) = try await URLSession.shared.data(for: build(token))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if status == 403, String(data: data, encoding: .utf8)?.contains("conversations:read") == true {
                throw AppError("Tu sesión no tiene permiso para leer el historial. Cierra sesión y vuelve a entrar.", status: 403)
            }
            throw AppError.http(status, data)
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError("Respuesta inesperada de grok.com.")
        }
        return object
    }

    /// Tus conversaciones de grok.com, de la más reciente a la más antigua.
    func grokConversations(pageSize: Int = 60) async throws -> [GrokRemoteConversation] {
        let object = try await grokWebRequest("/conversations?pageSize=\(pageSize)")
        let list = object["conversations"] as? [[String: Any]] ?? []
        return list.compactMap { item in
            guard let id = item["conversationId"] as? String else { return nil }
            let title = (item["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Sin título"
            return GrokRemoteConversation(id: id, title: title, modifyTime: Self.parseDate(item["modifyTime"]))
        }
    }

    /// Todos los mensajes de una conversación de grok.com, en orden.
    func grokMessages(conversationID: String) async throws -> [GrokRemoteMessage] {
        let nodesObject = try await grokWebRequest("/conversations/\(conversationID)/response-node?includeThreads=true")
        let nodes = nodesObject["responseNodes"] as? [[String: Any]] ?? []
        let ids = nodes.compactMap { $0["responseId"] as? String }
        guard !ids.isEmpty else { return [] }

        var messages: [GrokRemoteMessage] = []
        // Se piden de a 50 para no hacer peticiones demasiado grandes.
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(start + 50, ids.count)])
            let object = try await grokWebRequest(
                "/conversations/\(conversationID)/load-responses",
                method: "POST",
                body: ["responseIds": chunk]
            )
            for item in object["responses"] as? [[String: Any]] ?? [] {
                guard let id = item["responseId"] as? String else { continue }
                let sender = (item["sender"] as? String ?? "").lowercased()
                let text = (item["message"] as? String) ?? (item["query"] as? String) ?? ""
                let images = Self.imageURLs(in: item)
                guard !text.isEmpty || !images.isEmpty else { continue }
                messages.append(GrokRemoteMessage(
                    id: id,
                    isUser: sender == "human" || sender == "user",
                    text: text,
                    createTime: Self.parseDate(item["createTime"]),
                    imageURLs: images
                ))
            }
            start += 50
        }
        // Orden: el de los nodos, o por fecha si la trae.
        let order = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        return messages.sorted {
            if let a = $0.createTime, let b = $1.createTime { return a < b }
            return (order[$0.id] ?? 0) < (order[$1.id] ?? 0)
        }
    }
}

// MARK: - Escribir en el historial de Grok (grok.com)

extension GrokAPI {
    /// Envía un mensaje a una conversación de grok.com (o crea una nueva si `conversationID` es nil)
    /// y va entregando la respuesta de Grok a medida que llega.
    /// Si se indica `modelName` y grok.com no lo acepta, se reintenta con el modelo por defecto.
    /// Devuelve el identificador de la conversación (útil cuando se crea una nueva).
    func grokSend(
        message: String,
        conversationID: String?,
        parentResponseID: String?,
        mode: GrokChatMode? = nil,
        onModel: (@MainActor (String) -> Void)? = nil,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> String? {
        let path: String
        var body: [String: Any] = ["message": message]
        if let conversationID {
            path = "/conversations/\(conversationID)/responses"
            if let parentResponseID { body["parentResponseId"] = parentResponseID }
        } else {
            path = "/conversations/new"
            body["temporary"] = false
        }
        guard let url = URL(string: "https://grok.com/rest/app-chat" + path) else {
            throw AppError("Dirección inválida.")
        }

        var attempts: [[String: Any]] = []
        if let mode {
            var withMode = body
            withMode["modelMode"] = mode.rawValue
            attempts.append(withMode)
        }
        attempts.append(body)

        for (index, payload) in attempts.enumerated() {
            do {
                return try await grokSendOnce(url: url, body: payload, conversationID: conversationID,
                                              onModel: onModel, onDelta: onDelta)
            } catch let error as AppError where index < attempts.count - 1
                        && error.status.map({ (400..<500).contains($0) && $0 != 401 && $0 != 429 }) == true {
                // grok.com no reconoce ese modelo (p. ej. 403 "Model is not found"): se reintenta con su modelo por defecto.
                continue
            }
        }
        throw AppError("No se pudo enviar el mensaje.")
    }

    private func grokSendOnce(
        url: URL,
        body: [String: Any],
        conversationID: String?,
        onModel: (@MainActor (String) -> Void)?,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> String? {
        let bodyData = try JSONSerialization.data(withJSONObject: body)

        func build(_ token: String) -> URLRequest {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 300
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.httpBody = bodyData
            return request
        }

        var token = try await auth.validAccessToken()
        for attempt in 0..<2 {
            let (bytes, response) = try await URLSession.shared.bytes(for: build(token))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 && attempt == 0 {
                token = try await auth.refresh()
                continue
            }
            guard (200..<300).contains(status) else {
                var data = Data()
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > 4000 { break }
                }
                throw AppError.http(status, data)
            }

            var newConversationID = conversationID
            var gotTokens = false
            var finalMessage: String?
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard let data = line.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let error = object["error"] as? [String: Any] {
                    throw AppError((error["message"] as? String) ?? "Error de grok.com", status: 400)
                }
                guard let result = object["result"] as? [String: Any] else { continue }
                if let onModel, let model = Self.findModel(in: result) {
                    onModel(model)
                }

                if let conversation = result["conversation"] as? [String: Any],
                   let id = conversation["conversationId"] as? String {
                    newConversationID = id
                }
                // El texto llega en "result.response.token" o en "result.token".
                let response = result["response"] as? [String: Any] ?? result
                let isThinking = response["isThinking"] as? Bool ?? false
                if let piece = response["token"] as? String, !piece.isEmpty, !isThinking {
                    gotTokens = true
                    onDelta(piece)
                }
                if let model = response["modelResponse"] as? [String: Any],
                   let full = model["message"] as? String {
                    finalMessage = full
                }
            }
            if !gotTokens, let finalMessage, !finalMessage.isEmpty {
                onDelta(finalMessage)
            }
            return newConversationID
        }
        throw AppError("No se pudo autenticar. Vuelve a iniciar sesión.")
    }
}


// MARK: - Imágenes del historial de Grok

extension GrokAPI {
    private static let imageCache = NSCache<NSURL, NSData>()

    /// Convierte una ruta de imagen de Grok en una dirección completa.
    static func assetURL(_ path: String) -> URL? {
        if path.hasPrefix("http") { return URL(string: path) }
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return URL(string: "https://assets.grok.com/" + trimmed)
    }

    /// Busca las imágenes de una respuesta: las generadas por Grok y las de búsquedas.
    static func imageURLs(in item: [String: Any]) -> [URL] {
        var found: [URL] = []
        for path in item["generatedImageUrls"] as? [String] ?? [] {
            if let url = assetURL(path) { found.append(url) }
        }
        for key in ["cardAttachmentsJson", "cardAttachments"] {
            for card in item[key] as? [Any] ?? [] {
                if let text = card as? String,
                   let data = text.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: data) {
                    collectImageURLs(object, into: &found)
                } else {
                    collectImageURLs(card, into: &found)
                }
            }
        }
        var seen = Set<URL>()
        return found.filter { seen.insert($0).inserted }
    }

    private static func looksLikeImage(_ text: String) -> Bool {
        let lower = text.lowercased()
        guard lower.hasPrefix("http") else { return false }
        return [".jpg", ".jpeg", ".png", ".webp", ".gif"].contains { lower.contains($0) }
            || lower.contains("image") || lower.contains("assets.grok.com")
    }

    private static func collectImageURLs(_ value: Any, into found: inout [URL]) {
        if let text = value as? String {
            if looksLikeImage(text), let url = URL(string: text) { found.append(url) }
        } else if let dict = value as? [String: Any] {
            // Si hay versión "original", se prefiere a la miniatura.
            if let original = dict["original"] as? String, let url = URL(string: original) {
                found.append(url)
                for (key, inner) in dict where key != "original" && key != "thumbnail" {
                    collectImageURLs(inner, into: &found)
                }
            } else {
                for inner in dict.values { collectImageURLs(inner, into: &found) }
            }
        } else if let list = value as? [Any] {
            for inner in list { collectImageURLs(inner, into: &found) }
        }
    }

    /// Descarga una imagen (con tu sesión si es de Grok). Se guarda en memoria para no repetir.
    func authorizedData(from url: URL) async throws -> Data {
        if let cached = Self.imageCache.object(forKey: url as NSURL) { return cached as Data }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        if let host = url.host, host.hasSuffix("grok.com") || host.hasSuffix("x.ai") {
            request.setValue("Bearer \(try await auth.validAccessToken())", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw AppError.http(status, data) }
        Self.imageCache.setObject(data as NSData, forKey: url as NSURL)
        return data
    }
}

// MARK: - Formato de las respuestas de Grok

enum GrokFormat {
    enum Block {
        case heading(String, Int)
        case paragraph(String)
        case bullet(String)
        case table([[String]])
        case code(String)
    }

    /// Quita las etiquetas internas de Grok (por ejemplo <grok:render …>).
    static func clean(_ text: String) -> String {
        var result = text.replacingOccurrences(of: #"<grok:render[\s\S]*?</grok:render>"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: #"<grok:render[^>]*/>"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Divide la respuesta en bloques: títulos, párrafos, viñetas, tablas y código.
    static func blocks(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var table: [[String]] = []
        var code: [String] = []
        var inCode = false

        func flushParagraph() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph = []
            }
        }
        func flushTable() {
            if !table.isEmpty {
                blocks.append(.table(table))
                table = []
            }
        }

        for raw in clean(text).components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if inCode {
                    blocks.append(.code(code.joined(separator: "\n")))
                    code = []
                    inCode = false
                } else {
                    flushParagraph()
                    flushTable()
                    inCode = true
                }
                continue
            }
            if inCode {
                code.append(raw)
                continue
            }
            if line.hasPrefix("|") {
                flushParagraph()
                let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                    .components(separatedBy: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                let isSeparator = !cells.joined().isEmpty && cells.allSatisfy { cell in
                    cell.allSatisfy { "-: ".contains($0) }
                }
                if !isSeparator { table.append(cells) }
                continue
            } else {
                flushTable()
            }
            if line.isEmpty {
                flushParagraph()
                continue
            }
            if line.hasPrefix("#") {
                flushParagraph()
                let level = line.prefix { $0 == "#" }.count
                blocks.append(.heading(String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces), level))
                continue
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                flushParagraph()
                blocks.append(.bullet(String(line.dropFirst(2))))
                continue
            }
            if line == "---" || line == "***" || line == "___" {
                flushParagraph()
                continue
            }
            paragraph.append(line)
        }
        if inCode, !code.isEmpty { blocks.append(.code(code.joined(separator: "\n"))) }
        flushParagraph()
        flushTable()
        return blocks
    }

    /// Versión simple para pantallas pequeñas (reloj, vistas previas).
    static func plain(_ text: String) -> String {
        blocks(text).map { block in
            switch block {
            case .heading(let title, _): return title
            case .paragraph(let body): return body
            case .bullet(let item): return "• " + item
            case .table(let rows): return rows.map { $0.joined(separator: " · ") }.joined(separator: "\n")
            case .code(let body): return body
            }
        }
        .joined(separator: "\n")
        .replacingOccurrences(of: "**", with: "")
    }
}


// MARK: - Modo del chat de grok.com

/// grok.com no elige el modelo por su nombre técnico (p. ej. "grok-4.7") sino por modo,
/// igual que el menú de su web: Auto, Rápido o Experto.
enum GrokChatMode: String, CaseIterable, Identifiable {
    case auto = "MODEL_MODE_AUTO"
    case fast = "MODEL_MODE_FAST"
    case expert = "MODEL_MODE_EXPERT"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .fast: return "Rápido"
        case .expert: return "Experto"
        }
    }

    var detail: String {
        switch self {
        case .auto: return "Grok elige según la pregunta"
        case .fast: return "Respuestas rápidas"
        case .expert: return "Razona más (mejor modelo)"
        }
    }

    static var saved: GrokChatMode {
        get { GrokChatMode(rawValue: UserDefaults.standard.string(forKey: "chatMode") ?? "") ?? .expert }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "chatMode") }
    }
}

extension GrokAPI {
    /// Busca en la respuesta de grok.com el nombre del modelo que respondió.
    nonisolated static func findModel(in value: Any, depth: Int = 0) -> String? {
        guard depth < 6 else { return nil }
        if let dict = value as? [String: Any] {
            for key in ["modelId", "model", "modelName", "modelSlug"] {
                if let text = dict[key] as? String, text.lowercased().contains("grok") { return text }
            }
            for (_, child) in dict {
                if let found = findModel(in: child, depth: depth + 1) { return found }
            }
        } else if let list = value as? [Any] {
            for child in list.prefix(10) {
                if let found = findModel(in: child, depth: depth + 1) { return found }
            }
        }
        return nil
    }
}


// MARK: - Prueba: modelos disponibles en grok.com

extension GrokAPI {
    /// Pregunta a grok.com qué modelos ofrece (como su web) y los límites de uso.
    func probeGrokModels() async -> String {
        let token: String
        do {
            token = try await auth.validAccessToken()
        } catch {
            return "Sin sesión: \(error.localizedDescription)"
        }
        let probes: [(String, String, [String: Any]?)] = [
            ("POST", "https://grok.com/rest/models", [:]),
            ("GET", "https://grok.com/rest/models", nil),
            ("GET", "https://grok.com/rest/app-chat/models", nil),
            ("POST", "https://grok.com/rest/rate-limits", ["requestKind": "DEFAULT", "modelName": "grok-4"]),
        ]
        var lines: [String] = []
        for (method, address, body) in probes {
            guard let url = URL(string: address) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = 15
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let icon = (200..<300).contains(status) ? "✅" : "❌"
                // Si es la lista de modelos, se resume completa: nombre → modo.
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let models = object["models"] as? [[String: Any]] {
                    let summary = models.map { model -> String in
                        let id = model["modelId"] as? String ?? "?"
                        let mode = (model["modelMode"] as? String ?? "").replacingOccurrences(of: "MODEL_MODE_", with: "")
                        let name = model["name"] as? String ?? ""
                        let hidden = (model["tags"] as? [String] ?? []).contains("SKIP_LIST_MODES") ? " (oculto)" : ""
                        return "• \(id) → \(mode)\(name.isEmpty ? "" : " · \(name)")\(hidden)"
                    }
                    lines.append("\(icon) \(method) \(url.path) → \(status) · \(models.count) modelos\n" + summary.joined(separator: "\n"))
                } else {
                    let text = String(data: data.prefix(2500), encoding: .utf8) ?? "(sin texto)"
                    lines.append("\(icon) \(method) \(url.path) → \(status)\n\(text)")
                }
            } catch {
                lines.append("❌ \(method) \(url.path) → \(error.localizedDescription)")
            }
        }
        return lines.joined(separator: "\n\n")
    }
}
