import Foundation
import WatchConnectivity
import AVFoundation

/// Recibe del reloj las órdenes y el audio del micrófono, habla con Grok en tiempo real
/// y le manda al reloj la voz y el texto de la respuesta.
final class PhoneRelay: NSObject, WCSessionDelegate, @unchecked Sendable {
    static let shared = PhoneRelay()

    static let sampleRate = 16000

    private let lock = NSLock()
    private var socket: URLSessionWebSocketTask?
    private var ready = false
    private var outgoingAudio = Data()
    private var think: ThinkSession?
    private var lastWatchActivity = Date()
    private var watchdog: Task<Void, Never>?
    /// Si el reloj deja de dar señales por este tiempo, el iPhone cierra el Live solo.
    static let watchSilenceTimeout: TimeInterval = 60

    /// Entrega un token vigente de la sesión del iPhone (se renueva solo).
    var tokenProvider: (@Sendable () async throws -> String)?

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: - Reloj → iPhone

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if let error {
            log("Error al conectar con el reloj: \(error.localizedDescription)")
        }
        updateWatchStatus(session)
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        WCSession.default.activate()
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        updateWatchStatus(session)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let command = message["cmd"] as? String else { return }
        noteWatchActivity()
        switch command {
        case "start":
            start(
                token: message["token"] as? String ?? "",
                voice: message["voice"] as? String ?? "eve",
                instructions: message["instructions"] as? String ?? ""
            )
        case "startThink":
            startThink(
                token: message["token"] as? String ?? "",
                voice: message["voice"] as? String ?? "eve",
                model: message["model"] as? String ?? "grok-4.7"
            )
        case "commit":
            currentThink()?.commitTurn()
        case "cancel":
            if let think = currentThink() {
                think.cancelTurn()
            } else {
                sendToGrok(["type": "response.cancel"])
            }
            clearOutgoingAudio()
        case "stop":
            stop()
            log("El reloj terminó el modo Live")
        default:
            break
        }
    }

    func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        guard messageData.first == 1 else { return }
        noteWatchActivity()
        if let think = currentThink() {
            think.appendAudio(Data(messageData.dropFirst()))
            return
        }
        lock.lock()
        let socket = ready ? self.socket : nil
        lock.unlock()
        guard let socket else { return }
        let pcm = Data(messageData.dropFirst())
        let message = "{\"type\":\"input_audio_buffer.append\",\"audio\":\"\(pcm.base64EncodedString())\"}"
        socket.send(.string(message)) { _ in }
    }

    // MARK: - iPhone ↔ Grok

    private func start(token: String, voice: String, instructions: String) {
        stop()
        guard !token.isEmpty, let url = URL(string: "wss://api.x.ai/v1/realtime?model=grok-voice-latest") else {
            toWatch(["evt": "closed", "text": "Falta la sesión. Vuelve a iniciar sesión en el reloj."])
            return
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        lock.lock()
        self.socket = socket
        ready = false
        outgoingAudio.removeAll()
        lock.unlock()
        socket.resume()
        BackgroundKeepAlive.shared.start()
        startWatchdog()
        log("Conectando con Grok…")

        let update: [String: Any] = [
            "type": "session.update",
            "session": [
                "voice": voice,
                "instructions": instructions,
                "turn_detection": ["type": "server_vad"],
                "audio": [
                    "input": ["format": ["type": "audio/pcm", "rate": Self.sampleRate]],
                    "output": ["format": ["type": "audio/pcm", "rate": Self.sampleRate]],
                ],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: update) else { return }
        socket.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            guard let self else { return }
            if let error {
                self.toWatch(["evt": "closed", "text": "No se pudo conectar con Grok: \(error.localizedDescription)"])
                self.log("No se pudo conectar con Grok: \(error.localizedDescription)")
                self.stop()
                return
            }
            self.lock.lock()
            self.ready = true
            self.lock.unlock()
            self.toWatch(["evt": "ready"])
            self.log("Conectado con Grok")
            Task { @MainActor in BridgeStatus.shared.grokConnected = true }
        }
        receive(on: socket)
    }

    private func noteWatchActivity() {
        lock.withLock { lastWatchActivity = Date() }
    }

    /// Cierra el Live si el reloj desaparece sin avisar (para no dejar el audio
    /// de fondo y la conexión con Grok gastando batería).
    private func startWatchdog() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self, !Task.isCancelled else { return }
                let silent = self.lock.withLock { Date().timeIntervalSince(self.lastWatchActivity) }
                if silent > Self.watchSilenceTimeout {
                    self.stop()
                    self.log("Live cerrado: el reloj dejó de responder (ahorro de batería)")
                    return
                }
            }
        }
        lock.withLock {
            lastWatchActivity = Date()
            watchdog = task
        }
    }

    private func currentThink() -> ThinkSession? {
        lock.lock()
        defer { lock.unlock() }
        return think
    }

    /// Modo Pensado: voz → texto → Grok 4.7 → voz.
    private func startThink(token: String, voice: String, model: String) {
        stop()
        let session = ThinkSession(
            watchToken: token, voice: voice, model: model,
            tokenProvider: tokenProvider,
            toWatch: { [weak self] in self?.toWatch($0) },
            audioToWatch: { [weak self] in self?.queueAudioForWatch($0) },
            flushAudio: { [weak self] in self?.flushAudioToWatch() },
            clearAudio: { [weak self] in self?.clearOutgoingAudio() },
            log: { [weak self] in self?.log($0) }
        )
        lock.lock()
        think = session
        lock.unlock()
        BackgroundKeepAlive.shared.start()
        startWatchdog()
        Task { @MainActor in BridgeStatus.shared.grokConnected = true }
        session.start()
    }

    private func stop() {
        lock.lock()
        let old = socket
        socket = nil
        ready = false
        outgoingAudio.removeAll()
        let oldThink = think
        think = nil
        let oldWatchdog = watchdog
        watchdog = nil
        lock.unlock()
        oldWatchdog?.cancel()
        oldThink?.close()
        old?.cancel(with: .goingAway, reason: nil)
        BackgroundKeepAlive.shared.stop()
        Task { @MainActor in BridgeStatus.shared.grokConnected = false }
    }

    private func isCurrent(_ socket: URLSessionWebSocketTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.socket === socket
    }

    private func receive(on socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                if self.isCurrent(socket) {
                    self.toWatch(["evt": "closed", "text": "Se cortó la conexión con Grok: \(error.localizedDescription)"])
                    self.log("Se cortó la conexión con Grok: \(error.localizedDescription)")
                    self.stop()
                }
            case .success(let message):
                if case .string(let text) = message {
                    self.handle(text)
                }
                self.receive(on: socket)
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return }

        switch type {
        case "response.output_audio.delta", "response.audio.delta":
            if let base64 = object["delta"] as? String, let pcm = Data(base64Encoded: base64) {
                queueAudioForWatch(pcm)
            }
        case "response.created":
            toWatch(["evt": "responseStart"])
        case "response.output_audio_transcript.delta", "response.audio_transcript.delta":
            if let delta = object["delta"] as? String {
                toWatch(["evt": "grok", "text": delta])
            }
        case "input_audio_buffer.speech_started":
            toWatch(["evt": "speechStarted"])
        case "response.done":
            flushAudioToWatch()
            toWatch(["evt": "responseDone"])
        case "error":
            let error = object["error"] as? [String: Any]
            let message = (error?["message"] as? String) ?? (object["message"] as? String) ?? "Error de Grok"
            toWatch(["evt": "error", "text": message])
            log("Grok: \(message)")
        default:
            if type.contains("input_audio_transcription"),
               let transcript = object["transcript"] as? String, !transcript.isEmpty {
                toWatch(["evt": "user", "text": transcript])
                log("Tú: \(transcript)")
            }
        }
    }

    // MARK: - iPhone → Reloj

    /// Junta el audio en paquetes de ~150 ms para no saturar la conexión con el reloj.
    private func queueAudioForWatch(_ pcm: Data) {
        lock.lock()
        outgoingAudio.append(pcm)
        let shouldSend = outgoingAudio.count >= Self.sampleRate * 2 * 15 / 100
        lock.unlock()
        if shouldSend { flushAudioToWatch() }
    }

    private func flushAudioToWatch() {
        lock.lock()
        guard !outgoingAudio.isEmpty else {
            lock.unlock()
            return
        }
        lastWatchActivity = Date()
        var payload = Data([2])
        payload.append(outgoingAudio)
        outgoingAudio.removeAll(keepingCapacity: true)
        lock.unlock()
        guard WCSession.default.isReachable else { return }
        WCSession.default.sendMessageData(payload, replyHandler: nil, errorHandler: nil)
    }

    private func clearOutgoingAudio() {
        lock.lock()
        outgoingAudio.removeAll()
        lock.unlock()
    }

    private func sendToGrok(_ object: [String: Any]) {
        lock.lock()
        let socket = self.socket
        lock.unlock()
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    private func toWatch(_ message: [String: Any]) {
        guard WCSession.default.isReachable else { return }
        WCSession.default.sendMessage(message, replyHandler: nil, errorHandler: nil)
    }

    private func updateWatchStatus(_ session: WCSession) {
        let connected = session.activationState == .activated && session.isPaired && session.isReachable
        Task { @MainActor in BridgeStatus.shared.watchConnected = connected }
    }

    private func log(_ line: String) {
        Task { @MainActor in BridgeStatus.shared.add(line) }
    }
}

/// Mantiene la app viva en segundo plano mientras dura una conversación Live,
/// reproduciendo silencio (sin interrumpir tu música). Se apaga al terminar.
final class BackgroundKeepAlive: @unchecked Sendable {
    static let shared = BackgroundKeepAlive()

    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var attached = false
    private var running = false

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)

            guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
                  let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000),
                  let channel = silence.floatChannelData?[0] else { return }
            silence.frameLength = 16000
            for i in 0..<16000 { channel[i] = 0 }

            if !attached {
                engine.attach(player)
                try engine.connectNode(player, to: engine.mainMixerNode, format: format)
                attached = true
            }
            try engine.start()
            player.scheduleBuffer(silence, at: nil, options: .loops)
            try player.playAudio()
            running = true
        } catch {
            running = false
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return }
        player.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        running = false
    }
}

// MARK: - Modo Pensado (Grok 4.7 con voz)

/// Modo "Pensado": tu voz → texto (xAI) → Grok 4.7 → voz (xAI) → reloj.
/// Más lento que el Live rápido, pero responde el modelo que elegiste en el reloj.
final class ThinkSession: @unchecked Sendable {
    static let instructions = """
    Eres Grok en una conversación hablada desde un Apple Watch con una usuaria hispanohablante. \
    Responde SIEMPRE en español (aunque la transcripción de su voz llegue con palabras en inglés), \
    salvo que ella te pida explícitamente otro idioma. Tu respuesta se leerá en voz alta: \
    usa frases completas y naturales, sin tablas, sin listas con viñetas, \
    sin emojis, sin markdown y sin símbolos. Puedes dar explicaciones detalladas cuando la pregunta lo pida, \
    pero ordénalas en frases claras que se entiendan al escucharlas.
    """

    private let lock = NSLock()
    private let watchToken: String
    private let voice: String
    private let model: String
    private let tokenProvider: (@Sendable () async throws -> String)?
    private let toWatch: @Sendable ([String: Any]) -> Void
    private let audioToWatch: @Sendable (Data) -> Void
    private let flushAudio: @Sendable () -> Void
    private let clearAudio: @Sendable () -> Void
    private let log: @Sendable (String) -> Void

    private var stt: URLSessionWebSocketTask?
    private var sttReady = false
    private var finalText = ""
    private var interimText = ""
    private var lastHeard = Date.distantPast
    private var busy = false
    private var closed = false
    private var turnTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var history: [[String: String]] = []
    private var useSystemVoice = false
    private var systemSynth: AVSpeechSynthesizer?

    init(watchToken: String, voice: String, model: String,
         tokenProvider: (@Sendable () async throws -> String)?,
         toWatch: @escaping @Sendable ([String: Any]) -> Void,
         audioToWatch: @escaping @Sendable (Data) -> Void,
         flushAudio: @escaping @Sendable () -> Void,
         clearAudio: @escaping @Sendable () -> Void,
         log: @escaping @Sendable (String) -> Void) {
        self.watchToken = watchToken
        self.voice = voice
        self.model = model
        self.tokenProvider = tokenProvider
        self.toWatch = toWatch
        self.audioToWatch = audioToWatch
        self.flushAudio = flushAudio
        self.clearAudio = clearAudio
        self.log = log
    }

    // MARK: Inicio y fin

    func start() {
        Task {
            do {
                let token = try await self.token()
                self.openSTT(token: token)
            } catch {
                self.fail("No hay sesión para el modo Pensado: \(error.localizedDescription)")
            }
        }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                self?.checkEndOfTurn()
            }
        }
    }

    func close() {
        lock.lock()
        closed = true
        let socket = stt
        stt = nil
        let turn = turnTask
        lock.unlock()
        watchdog?.cancel()
        turn?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
    }

    private func token() async throws -> String {
        if let tokenProvider, let fresh = try? await tokenProvider() { return fresh }
        guard !watchToken.isEmpty else { throw AppError("Vuelve a iniciar sesión.") }
        return watchToken
    }

    private func fail(_ message: String) {
        log(message)
        toWatch(["evt": "closed", "text": message])
        close()
    }

    // MARK: Voz → texto

    private func openSTT(token: String) {
        var components = URLComponents(string: "wss://api.x.ai/v1/stt")!
        components.queryItems = [
            URLQueryItem(name: "sample_rate", value: String(PhoneRelay.sampleRate)),
            URLQueryItem(name: "encoding", value: "pcm"),
            URLQueryItem(name: "language", value: "es"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "endpointing", value: "900"),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        lock.lock()
        if closed { lock.unlock(); return }
        stt = socket
        sttReady = false
        lock.unlock()
        socket.resume()
        log("Pensado: conectando…")
        receiveSTT(socket)

        // Si la conexión responde, ya se puede hablar (sin esperar otra señal del servidor).
        socket.sendPing { [weak self] error in
            guard let self else { return }
            if let error {
                self.fail("No se pudo conectar el reconocimiento de voz: \(error.localizedDescription)")
            } else {
                self.markReady()
            }
        }
        // Si en 10 segundos no hay respuesta, se avisa en vez de quedarse esperando.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self else { return }
            let stuck = self.lock.withLock { !self.sttReady && !self.closed && self.stt === socket }
            if stuck { self.fail("El reconocimiento de voz de xAI no respondió. Prueba de nuevo.") }
        }
    }

    private func markReady() {
        let first: Bool = lock.withLock {
            guard !sttReady, !closed else { return false }
            sttReady = true
            return true
        }
        guard first else { return }
        toWatch(["evt": "ready"])
        log("Pensado: listo (modelo \(model))")
    }

    private func receiveSTT(_ socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            guard let self else { return }
            self.lock.lock()
            let current = self.stt === socket && !self.closed
            self.lock.unlock()
            guard current else { return }
            switch result {
            case .failure(let error):
                self.fail("Se cortó el reconocimiento de voz: \(error.localizedDescription)")
            case .success(let message):
                if case .string(let text) = message { self.handleSTT(text) }
                self.receiveSTT(socket)
            }
        }
    }

    private func handleSTT(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return }
        switch type {
        case "transcript.created":
            markReady()
        case "transcript.partial":
            let piece = (object["text"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let isFinal = object["is_final"] as? Bool ?? false
            let speechFinal = object["speech_final"] as? Bool ?? false
            lock.lock()
            if busy { lock.unlock(); return }
            if isFinal {
                // El servicio puede repetir la frase ya confirmada (o mandarla completa
                // al final del turno): solo se agrega lo que de verdad es nuevo.
                let lowerFinal = finalText.lowercased()
                let lowerPiece = piece.lowercased()
                if piece.isEmpty || lowerFinal.hasSuffix(lowerPiece) {
                    // repetida: no se agrega
                } else if !finalText.isEmpty && lowerPiece.hasPrefix(lowerFinal) {
                    finalText = piece
                } else {
                    finalText += (finalText.isEmpty ? "" : " ") + piece
                }
                interimText = ""
            } else {
                interimText = piece
            }
            if !piece.isEmpty { lastHeard = Date() }
            let shown = [finalText, interimText].filter { !$0.isEmpty }.joined(separator: " ")
            lock.unlock()
            if !shown.isEmpty { toWatch(["evt": "user", "text": shown]) }
            if speechFinal { commitTurn() }
        case "error":
            let message = object["message"] as? String ?? "Error del reconocimiento de voz"
            log("Pensado: \(message)")
            toWatch(["evt": "error", "text": message])
        default:
            break
        }
    }

    func appendAudio(_ pcm: Data) {
        lock.lock()
        let socket = (sttReady && !busy && !closed) ? stt : nil
        lock.unlock()
        socket?.send(.data(pcm)) { _ in }
    }

    /// Si dejaste de hablar un momento, envía lo que dijiste aunque no llegue la señal de fin.
    private func checkEndOfTurn() {
        lock.lock()
        let silence = Date().timeIntervalSince(lastHeard)
        let ready = !busy && !closed && (!finalText.isEmpty && silence > 1.6 || !interimText.isEmpty && silence > 2.5)
        lock.unlock()
        if ready { commitTurn() }
    }

    /// Envía ya lo que dijiste (también cuando tocas el botón en el reloj).
    func commitTurn() {
        lock.lock()
        let text = [finalText, interimText].filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !closed, !text.isEmpty else { lock.unlock(); return }
        busy = true
        finalText = ""
        interimText = ""
        lock.unlock()

        toWatch(["evt": "user", "text": text])
        toWatch(["evt": "thinking"])
        log("Tú: \(text)")
        let task = Task { await self.runTurn(text) }
        lock.lock()
        turnTask = task
        lock.unlock()
    }

    /// Corta la respuesta actual y vuelve a escuchar.
    func cancelTurn() {
        lock.lock()
        let turn = turnTask
        turnTask = nil
        lock.unlock()
        turn?.cancel()
        clearAudio()
        finishTurn()
    }

    private func finishTurn() {
        lock.lock()
        busy = false
        finalText = ""
        interimText = ""
        lastHeard = .distantPast
        lock.unlock()
    }

    // MARK: Grok 4.7

    private func runTurn(_ text: String) async {
        let input: [[String: String]] = lock.withLock {
            history.append(["role": "user", "content": text])
            if history.count > 24 { history.removeFirst(history.count - 24) }
            return history
        }

        let (sentences, continuation) = AsyncStream<String>.makeStream()
        let speaker = Task { [weak self] in
            for await sentence in sentences {
                if Task.isCancelled { break }
                await self?.speak(sentence)
            }
        }

        var full = ""
        var pending = ""
        var first = true
        do {
            try await withTaskCancellationHandler {
                try await streamResponse(input: input) { [weak self] delta in
                    guard let self else { return }
                    if first {
                        first = false
                        self.toWatch(["evt": "responseStart"])
                    }
                    full += delta
                    pending += delta
                    self.toWatch(["evt": "grok", "text": delta])
                    while let cut = Self.sentenceEnd(in: pending, minimum: full.count == pending.count ? 12 : 40) {
                        continuation.yield(String(pending[..<cut]))
                        pending = String(pending[cut...])
                    }
                }
            } onCancel: {
                speaker.cancel()
            }
            if !pending.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continuation.yield(pending)
            }
            continuation.finish()
            await speaker.value
        } catch {
            continuation.finish()
            speaker.cancel()
            if !Task.isCancelled {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                log("Grok 4.7: \(message)")
                toWatch(["evt": "error", "text": message])
            }
        }

        if Task.isCancelled { return }
        flushAudio()
        let answer = full
        lock.withLock {
            if !answer.isEmpty { history.append(["role": "assistant", "content": answer]) }
        }
        if !full.isEmpty { log("Grok: \(full)") }
        finishTurn()
        toWatch(["evt": "responseDone"])
    }

    /// Dónde termina una frase completa (para empezar a hablar sin esperar toda la respuesta).
    private static func sentenceEnd(in text: String, minimum: Int) -> String.Index? {
        var count = 0
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            count += 1
            let next = text.index(after: index)
            if count >= minimum {
                if char == "\n" { return next }
                if ".!?…:;".contains(char), next < text.endIndex, text[next].isWhitespace { return next }
            }
            index = next
        }
        return nil
    }

    private func streamResponse(input: [[String: String]], onDelta: (String) -> Void) async throws {
        let body: [String: Any] = [
            "model": model,
            "instructions": Self.instructions,
            "input": input,
            "stream": true,
            "store": false,
        ]
        let json = try JSONSerialization.data(withJSONObject: body)
        var token = try await self.token()

        for attempt in 0..<3 {
            var request = URLRequest(url: Config.proxyBaseURL.appendingPathComponent("responses"))
            request.httpMethod = "POST"
            request.timeoutInterval = 300
            for (key, value) in GrokHeaders.proxy(model: model) {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.httpBody = json

            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                var data = Data()
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > 4000 { break }
                }
                if status == 401, attempt == 0, let fresh = try? await tokenProvider?() {
                    token = fresh
                    continue
                }
                if Self.adoptRequiredVersion(status: status, data: data) { continue }
                throw AppError.http(status, data)
            }

            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { return }
                guard let data = payload.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = object["type"] as? String else { continue }
                switch type {
                case "response.output_text.delta":
                    if let delta = object["delta"] as? String { onDelta(delta) }
                case "response.completed", "response.incomplete":
                    return
                case "response.failed", "error":
                    let error = (object["error"] as? [String: Any])?["message"] as? String
                        ?? ((object["response"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                    throw AppError(error ?? "La respuesta de Grok falló.")
                default:
                    continue
                }
            }
            return
        }
        throw AppError("No se pudo hablar con Grok 4.7.")
    }

    /// Si el servidor pide una versión más nueva del cliente (error 426), la guarda y reintenta.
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

    // MARK: Texto → voz

    private func speak(_ sentence: String) async {
        let clean = sentence
            .replacingOccurrences(of: #"[*_#`|>\[\]]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !Task.isCancelled else { return }

        let system = lock.withLock { useSystemVoice }

        var pcm: Data?
        if !system {
            do {
                pcm = try await grokVoice(clean)
            } catch let error as AppError where [401, 403, 404].contains(error.status ?? 0) {
                lock.withLock { useSystemVoice = true }
                log("La voz de Grok no está disponible con tu sesión (\(error.status ?? 0)); uso la voz del sistema.")
            } catch {
                log("Voz de Grok: \(error.localizedDescription)")
            }
        }
        if pcm == nil { pcm = await systemVoice(clean) }
        guard let pcm, !pcm.isEmpty, !Task.isCancelled else { return }

        // Se manda en trozos para no saturar la conexión con el reloj.
        let chunk = PhoneRelay.sampleRate * 2 * 15 / 100
        var offset = 0
        while offset < pcm.count, !Task.isCancelled {
            let end = min(offset + chunk, pcm.count)
            audioToWatch(pcm.subdata(in: offset..<end))
            offset = end
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        flushAudio()
    }

    /// Voz de Grok (API de xAI): devuelve audio PCM de 16 bits a 16 kHz.
    private func grokVoice(_ text: String) async throws -> Data {
        let body: [String: Any] = [
            "text": text,
            "voice_id": voice,
            "language": "es-MX",
            "output_format": ["codec": "pcm", "sample_rate": PhoneRelay.sampleRate],
        ]
        var request = URLRequest(url: URL(string: "https://api.x.ai/v1/tts")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw AppError.http(status, data) }
        return data
    }

    /// Voz del sistema (respaldo): convierte el texto a audio PCM de 16 bits a 16 kHz.
    private func systemVoice(_ text: String) async -> Data? {
        let collector = PCMCollector(targetRate: Double(PhoneRelay.sampleRate))
        let synth = AVSpeechSynthesizer()
        lock.withLock { systemSynth = synth }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "es-MX") ?? AVSpeechSynthesisVoice(language: "es-ES")
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            synth.write(utterance) { buffer in
                if let done = collector.add(buffer) {
                    continuation.resume(returning: done)
                }
            }
        }
    }
}

/// Junta el audio de la voz del sistema y lo pasa a PCM de 16 bits a 16 kHz.
final class PCMCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let targetRate: Double
    private var output = Data()
    private var finished = false

    init(targetRate: Double) {
        self.targetRate = targetRate
    }

    /// Devuelve el audio completo cuando llega el último trozo (vacío).
    func add(_ buffer: AVAudioBuffer) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
            finished = true
            return output
        }
        let frames = Int(pcm.frameLength)
        var input = [Float](repeating: 0, count: frames)
        if let floats = pcm.floatChannelData {
            for i in 0..<frames { input[i] = floats[0][i] }
        } else if let ints = pcm.int16ChannelData {
            for i in 0..<frames { input[i] = Float(ints[0][i]) / 32768 }
        } else {
            return nil
        }
        let step = pcm.format.sampleRate / targetRate
        var position = 0.0
        var samples: [Int16] = []
        samples.reserveCapacity(Int(Double(frames) / step) + 1)
        while position < Double(frames - 1) {
            let index = Int(position)
            let fraction = Float(position - Double(index))
            let value = input[index] * (1 - fraction) + input[index + 1] * fraction
            samples.append(Int16(max(-1, min(1, value)) * 32767))
            position += step
        }
        samples.withUnsafeBufferPointer { output.append(Data(buffer: $0)) }
        return nil
    }
}
