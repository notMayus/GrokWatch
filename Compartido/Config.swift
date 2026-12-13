import Foundation

/// Datos fijos del login de xAI y del servidor de chat.
/// Son los mismos que usa la herramienta oficial de terminal "grok" (Grok Build).
enum Config {
    static let deviceCodeURL = URL(string: "https://auth.x.ai/oauth2/device/code")!
    static let tokenURL = URL(string: "https://auth.x.ai/oauth2/token")!
    static let clientID = "b1a00492-073a-47ea-816f-4c329264a828"
    static let scope = "openid profile email offline_access grok-cli:access api:access conversations:read conversations:write"
    static let referrer = "grok-build"

    static let proxyBaseURL = URL(string: "https://cli-chat-proxy.grok.com/v1")!
    static let clientIdentifier = "grok-shell"
    /// Si algo falla, pon en Ajustes > Versión de cliente lo que muestra `grok --version` en tu Mac.
    static let defaultClientVersion = "1.0.13"

    /// Para el modo voz: la respuesta se lee en voz alta.
    static let voiceInstructions = """
    Eres Grok en una conversación hablada desde un Apple Watch. Tu respuesta se leerá en voz alta: \
    responde en el idioma del usuario, en tono natural y conversacional, con frases cortas, \
    sin listas, sin tablas, sin emojis y sin formato markdown. Sé breve salvo que te pidan detalle.
    """
}

enum GrokHeaders {
    static var clientVersion: String {
        let saved = UserDefaults.standard.string(forKey: "clientVersion")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? Config.defaultClientVersion : saved
    }

    /// Encabezados que espera el servidor de chat de Grok.
    static func proxy(model: String? = nil) -> [String: String] {
        var headers = [
            "User-Agent": "\(Config.clientIdentifier)/\(clientVersion) (watchos; aarch64)",
            "x-grok-client-identifier": Config.clientIdentifier,
            "x-grok-client-version": clientVersion,
            "x-grok-client-mode": "interactive",
            "X-XAI-Token-Auth": "xai-grok-cli",
            "x-authenticateresponse": "authenticate-response",
        ]
        if let model { headers["x-grok-model-override"] = model }
        return headers
    }
}

nonisolated struct AppError: LocalizedError {
    let message: String
    var status: Int? = nil

    init(_ message: String, status: Int? = nil) {
        self.message = message
        self.status = status
    }

    var errorDescription: String? { message }

    static func http(_ status: Int, _ data: Data) -> AppError {
        let body = String(data: data.prefix(400), encoding: .utf8) ?? ""
        switch status {
        case 401, 403:
            return AppError("Sin permiso (\(status)). Vuelve a iniciar sesión o revisa tu suscripción. \(body)", status: status)
        case 429:
            return AppError("Llegaste al límite de uso (429). Espera un rato. \(body)", status: status)
        default:
            return AppError("Error \(status): \(body)", status: status)
        }
    }
}
