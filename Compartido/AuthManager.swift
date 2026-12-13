import Foundation
import Combine

struct Tokens: Codable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
}

/// Login con código de dispositivo: el reloj muestra un código y tú lo apruebas
/// desde el iPhone o la Mac. Luego renueva la sesión sola.
@MainActor
final class AuthManager: ObservableObject {
    enum State: Equatable {
        case loggedOut
        case requestingCode
        case waitingForApproval(userCode: String, verificationURL: String, qrURL: String)
        case loggedIn
        case error(String)
    }

    @Published private(set) var state: State = .loggedOut

    var isLoggedIn: Bool { state == .loggedIn }

    private var tokens: Tokens?
    private var loginTask: Task<Void, Never>?
    private var refreshTask: Task<String, Error>?
    private let tokensAccount = "tokens"

    init() {
        if let data = Keychain.load(account: tokensAccount),
           let saved = try? JSONDecoder().decode(Tokens.self, from: data) {
            tokens = saved
            state = .loggedIn
        }
    }

    // MARK: - Login

    func startLogin() {
        loginTask?.cancel()
        loginTask = Task { await runDeviceFlow() }
    }

    func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        state = .loggedOut
    }

    func logout() {
        loginTask?.cancel()
        tokens = nil
        Keychain.delete(account: tokensAccount)
        state = .loggedOut
    }

    private struct DeviceCodeResponse: Decodable {
        let device_code: String
        let user_code: String
        let verification_uri: String?
        let verification_url: String?
        let verification_uri_complete: String?
        let expires_in: Double?
        let interval: Double?
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Double?
    }

    private struct OAuthErrorResponse: Decodable {
        let error: String
        let error_description: String?
    }

    private enum PollResult {
        case success(Tokens)
        case pending
        case slowDown
    }

    private func runDeviceFlow() async {
        state = .requestingCode
        do {
            let code = try await requestDeviceCode()
            let shownURL = code.verification_uri ?? code.verification_url
                ?? code.verification_uri_complete ?? "accounts.x.ai"
            state = .waitingForApproval(
                userCode: code.user_code,
                verificationURL: shownURL,
                qrURL: code.verification_uri_complete ?? shownURL
            )

            let deadline = Date().addingTimeInterval(max(code.expires_in ?? 600, 60))
            var interval = max(code.interval ?? 5, 1)

            while Date() < deadline {
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                try Task.checkCancellation()
                switch try await pollToken(deviceCode: code.device_code) {
                case .success(let newTokens):
                    store(newTokens)
                    state = .loggedIn
                    return
                case .pending:
                    continue
                case .slowDown:
                    interval += 5
                }
            }
            state = .error("El código expiró. Intenta de nuevo.")
        } catch is CancellationError {
            // El usuario canceló.
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    private func requestDeviceCode() async throws -> DeviceCodeResponse {
        var request = URLRequest(url: Config.deviceCodeURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(GrokHeaders.clientVersion, forHTTPHeaderField: "x-grok-client-version")
        request.setValue("cli", forHTTPHeaderField: "x-grok-client-surface")
        request.httpBody = Self.formBody([
            "client_id": Config.clientID,
            "scope": Config.scope,
            "referrer": Config.referrer,
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = Self.status(response)
        guard (200..<300).contains(status) else { throw AppError.http(status, data) }
        return try JSONDecoder().decode(DeviceCodeResponse.self, from: data)
    }

    private func pollToken(deviceCode: String) async throws -> PollResult {
        let (data, status) = try await postToken([
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            "device_code": deviceCode,
            "client_id": Config.clientID,
        ])
        if (200..<300).contains(status) {
            return .success(try makeTokens(from: data, previousRefresh: nil))
        }
        if let oauthError = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data) {
            switch oauthError.error {
            case "authorization_pending": return .pending
            case "slow_down": return .slowDown
            case "access_denied": throw AppError("Rechazaste el acceso.")
            case "expired_token": throw AppError("El código expiró. Intenta de nuevo.")
            default: throw AppError(oauthError.error_description ?? oauthError.error)
            }
        }
        throw AppError.http(status, data)
    }

    // MARK: - Token válido y renovación

    func validAccessToken() async throws -> String {
        guard let current = tokens else { throw AppError("Inicia sesión primero.") }
        if current.expiresAt > Date().addingTimeInterval(60) {
            return current.accessToken
        }
        return try await refresh()
    }

    /// Renueva la sesión. Si varias partes de la app lo piden a la vez, se hace una sola vez.
    func refresh() async throws -> String {
        if let running = refreshTask {
            return try await running.value
        }
        guard let refreshToken = tokens?.refreshToken else {
            logout()
            throw AppError("Tu sesión expiró. Vuelve a iniciar sesión.")
        }
        let task = Task { () throws -> String in
            let (data, status) = try await self.postToken([
                "grant_type": "refresh_token",
                "client_id": Config.clientID,
                "refresh_token": refreshToken,
            ])
            guard (200..<300).contains(status) else {
                if let oauthError = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data),
                   ["invalid_grant", "invalid_client"].contains(oauthError.error) {
                    self.logout()
                    throw AppError("Tu sesión expiró. Vuelve a iniciar sesión.")
                }
                throw AppError.http(status, data)
            }
            let newTokens = try self.makeTokens(from: data, previousRefresh: refreshToken)
            self.store(newTokens)
            return newTokens.accessToken
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    // MARK: - Utilidades

    private func postToken(_ fields: [String: String]) async throws -> (Data, Int) {
        var request = URLRequest(url: Config.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Self.formBody(fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, Self.status(response))
    }

    private func makeTokens(from data: Data, previousRefresh: String?) throws -> Tokens {
        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        let lifetime = max((decoded.expires_in ?? 3600) - 300, 60)
        return Tokens(
            accessToken: decoded.access_token,
            refreshToken: decoded.refresh_token ?? previousRefresh,
            expiresAt: Date().addingTimeInterval(lifetime)
        )
    }

    private func store(_ newTokens: Tokens) {
        tokens = newTokens
        if let data = try? JSONEncoder().encode(newTokens) {
            Keychain.save(data, account: tokensAccount)
        }
    }

    private static func status(_ response: URLResponse) -> Int {
        (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    private static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = fields.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }
}
