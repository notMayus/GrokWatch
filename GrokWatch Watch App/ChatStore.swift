import Foundation
import Combine
import AVFoundation
import WatchConnectivity

struct ChatMessage: Identifiable, Equatable {
    enum Role: String {
        case user, assistant
    }

    let id: UUID
    let role: Role
    var text: String

    init(role: Role, text: String) {
        self.id = UUID()
        self.role = role
        self.text = text
    }
}

/// Estado del chat: mensajes, modelo elegido y nivel de pensamiento.
@MainActor
final class ChatStore: ObservableObject {
    @Published var models: [GrokModel] = []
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
            modelsError = "No se pudo cargar la lista de modelos: \(error.localizedDescription)"
        }
    }

    // MARK: Historial de Grok (grok.com)

    func grokConversations() async throws -> [GrokRemoteConversation] {
        try await api.grokConversations(pageSize: 30)
    }

    func grokMessages(_ id: String) async throws -> [GrokRemoteMessage] {
        try await api.grokMessages(conversationID: id)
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

    func probeLive() async -> String {
        await api.probeRealtime()
    }

}

/// Conversación de voz en tiempo real con Grok. El reloj graba tu voz y la envía
/// al iPhone (el Apple Watch no permite conexiones de voz en vivo); el iPhone habla
/// con Grok y devuelve la voz, que el reloj reproduce a medida que llega.
@MainActor
final class LiveSession: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, listening, thinking, speaking
        case failed(String)
    }

    static let voices = ["eve", "ara", "rex", "sal", "leo"]

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var userText = ""
    @Published private(set) var grokText = ""
    @Published private(set) var notice: String?
    @Published private(set) var diagnostics = ""

    /// Modo Pensado: responde el modelo elegido (p. ej. Grok 4.7) en vez del modelo de voz rápido.
    @Published var thinkMode = UserDefaults.standard.bool(forKey: "liveThink") {
        didSet { UserDefaults.standard.set(thinkMode, forKey: "liveThink") }
    }

    /// Modelo que usa el modo Pensado (el que elegiste en Ajustes).
    var thinkModel: String {
        UserDefaults.standard.string(forKey: "selectedModelID") ?? GrokModel.fallback[0].id
    }

    private let auth: AuthManager
    private let relay = WatchRelay.shared
    private var audio: LiveAudio?
    private var statsTask: Task<Void, Never>?
    private var newResponse = true
    private var lastActivity = Date()
    /// Si nadie habla durante este tiempo, el Live se cierra solo.
    static let idleTimeout: TimeInterval = 120
    private var eventCount = 0
    private var lastEvent = "-"
    private var audioPackets = 0

    init(auth: AuthManager) {
        self.auth = auth
        relay.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in self?.handle(event) }
        }
        relay.onAudio = { [weak self] pcm in
            Task { @MainActor [weak self] in self?.handleAudio(pcm) }
        }
        relay.activate()
    }

    var isActive: Bool {
        switch phase {
        case .connecting, .listening, .thinking, .speaking: return true
        default: return false
        }
    }

    func start() async {
        guard !isActive else { return }
        phase = .connecting
        notice = nil
        userText = ""
        grokText = ""
        eventCount = 0
        lastEvent = "-"
        audioPackets = 0
        do {
            guard relay.isReachable else {
                throw AppError("Abre la app GrokWatch en tu iPhone, déjala abierta y cerca, y vuelve a intentar.")
            }
            guard await AVAudioApplication.requestRecordPermission() else {
                throw AppError("Sin permiso de micrófono. Actívalo en Ajustes del reloj → Privacidad → Micrófono.")
            }
            try await LiveAudioSession.activate()

            let token = try await auth.validAccessToken()
            let voice = UserDefaults.standard.string(forKey: "liveVoice") ?? "eve"
            if thinkMode {
                relay.sendControl([
                    "cmd": "startThink",
                    "token": token,
                    "voice": voice,
                    "model": thinkModel,
                ])
            } else {
                relay.sendControl([
                    "cmd": "start",
                    "token": token,
                    "voice": voice,
                    "instructions": Config.voiceInstructions,
                ])
            }

            let audio = LiveAudio(sampleRate: LiveAudio.relayRate)
            let relay = self.relay
            audio.onMicChunk = { chunk in relay.sendAudio(chunk) }
            audio.onPlaybackIdle = { [weak self] in
                Task { @MainActor [weak self] in self?.playbackFinished() }
            }
            try audio.start()
            self.audio = audio

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, self.phase == .connecting else { return }
                self.cleanup()
                self.relay.sendControl(["cmd": "stop"])
                self.phase = .failed("El iPhone no respondió. Abre GrokWatch en el iPhone (con la última versión instalada) y vuelve a intentar.")
            }

            lastActivity = Date()
            // Revisa cada 5 s si la conversación quedó inactiva, para no gastar batería.
            statsTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    self?.checkInactivity()
                }
            }
        } catch {
            cleanup()
            phase = .failed(error.localizedDescription)
        }
    }

    /// Corta lo que Grok está diciendo para que puedas hablar.
    func interrupt() {
        audio?.interrupt()
        relay.sendControl(["cmd": "cancel"])
        audio?.micPaused = false
        lastActivity = Date()
        if phase == .speaking || phase == .thinking { phase = .listening }
    }

    /// Modo Pensado: envía ya lo que dijiste, sin esperar el silencio.
    func sendNow() {
        relay.sendControl(["cmd": "commit"])
    }

    func stop() {
        if isActive { relay.sendControl(["cmd": "stop"]) }
        cleanup()
        phase = .idle
    }

    private func cleanup() {
        statsTask?.cancel()
        statsTask = nil
        audio?.stop()
        audio = nil
        LiveAudioSession.deactivate()
    }

    private func playbackFinished() {
        if phase == .speaking { phase = .listening }
    }

    private var ticks = 0

    private func checkInactivity() {
        ticks += 1
        // Latido para que el iPhone sepa que el reloj sigue ahí (cada ~20 s).
        if isActive && ticks % 4 == 0 { relay.sendControl(["cmd": "ping"]) }
        guard isActive, phase != .speaking, phase != .thinking else {
            lastActivity = Date()
            return
        }
        if Date().timeIntervalSince(lastActivity) > Self.idleTimeout {
            stop()
            notice = "El Live se cerró solo tras 2 minutos sin conversación, para ahorrar batería."
        }
    }

    private func handleAudio(_ pcm: Data) {
        lastActivity = Date()
        guard let audio else { return }
        audioPackets += 1
        audio.play(pcm16: pcm)
        phase = .speaking
    }

    private func handle(_ event: [String: Any]) {
        guard let type = event["evt"] as? String else { return }
        if ["user", "grok", "speechStarted", "responseStart", "thinking"].contains(type) {
            lastActivity = Date()
        }
        eventCount += 1
        lastEvent = type
        switch type {
        case "ready":
            if phase == .connecting { phase = .listening }
        case "responseStart":
            newResponse = true
        case "grok":
            if let text = event["text"] as? String {
                if newResponse {
                    grokText = ""
                    newResponse = false
                }
                grokText += text
            }
        case "user":
            if let text = event["text"] as? String, !text.isEmpty { userText = text }
        case "thinking":
            if isActive { phase = .thinking }
            audio?.micPaused = true
            grokText = ""
        case "responseDone":
            audio?.micPaused = false
            if phase == .thinking { phase = .listening }
        case "speechStarted":
            userText = "…"
        case "error":
            notice = event["text"] as? String ?? "Error de Grok."
        case "closed":
            if isActive {
                cleanup()
                phase = .failed(event["text"] as? String ?? "Se cerró la conexión con Grok.")
            }
        default:
            break
        }
    }

    private func refreshDiagnostics() {
        let stats = audio?.stats
        diagnostics = "mic: \(stats?.chunks ?? 0) paquetes · nivel \(Int((stats?.level ?? 0) * 100))%\n"
            + "iPhone: \(relay.isReachable ? "conectado" : "NO conectado") · \(eventCount) eventos · audio \(audioPackets)\n"
            + "último: \(lastEvent)"
    }
}

/// Conexión entre el reloj y la app GrokWatch del iPhone.
nonisolated final class WatchRelay: NSObject, WCSessionDelegate, @unchecked Sendable {
    static let shared = WatchRelay()

    var onEvent: (@Sendable ([String: Any]) -> Void)?
    var onAudio: (@Sendable (Data) -> Void)?

    private let lock = NSLock()
    private var pendingAudio = Data()

    func activate() {
        guard WCSession.isSupported(), WCSession.default.delegate == nil else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    var isReachable: Bool {
        WCSession.default.activationState == .activated && WCSession.default.isReachable
    }

    func sendControl(_ message: [String: Any]) {
        guard isReachable else { return }
        WCSession.default.sendMessage(message, replyHandler: nil) { [weak self] error in
            self?.onEvent?(["evt": "error", "text": "iPhone: \(error.localizedDescription)"])
        }
    }

    /// Junta el audio en paquetes de ~100 ms antes de enviarlo al iPhone.
    func sendAudio(_ chunk: Data) {
        lock.lock()
        pendingAudio.append(chunk)
        guard pendingAudio.count >= Int(LiveAudio.relayRate) * 2 / 10 else {
            lock.unlock()
            return
        }
        var payload = Data([1])
        payload.append(pendingAudio)
        pendingAudio.removeAll(keepingCapacity: true)
        lock.unlock()
        guard isReachable else { return }
        WCSession.default.sendMessageData(payload, replyHandler: nil, errorHandler: nil)
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        onEvent?(message)
    }

    func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        guard messageData.first == 2 else { return }
        onAudio?(Data(messageData.dropFirst()))
    }
}

/// Activa el audio del reloj para hablar y escuchar a la vez.
nonisolated enum LiveAudioSession {
    static func activate() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.activate(options: []) { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if !success {
                    continuation.resume(throwing: AppError("No se pudo activar el audio del reloj."))
                } else {
                    continuation.resume()
                }
            }
        }
    }

    static func deactivate() {
        // Fuera del hilo principal para no congelar la pantalla.
        Task.detached {
            try? AVAudioSession.sharedInstance().setActive(false)
        }
    }
}

/// Graba el micrófono (PCM 16 bits, 24 kHz) y reproduce la voz de Grok.
/// Mientras Grok habla, el micrófono no envía nada para que no se escuche a sí mismo.
nonisolated final class LiveAudio: @unchecked Sendable {
    var onMicChunk: (@Sendable (Data) -> Void)?
    var onPlaybackIdle: (@Sendable () -> Void)?

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    static let relayRate: Double = 16000
    /// Cuánto se amplifica el micrófono antes de enviarlo.
    static let micGain: Float = 3.5

    private let playFormat: AVAudioFormat
    private let sendFormat: AVAudioFormat

    init(sampleRate: Double = 24000) {
        playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        sendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
    }
    private let lock = NSLock()
    private var pendingBuffers = 0
    private var chunksSent = 0
    private var lastLevel: Float = 0
    private var sendErrors = 0

    /// Datos para el diagnóstico en pantalla.
    var stats: (chunks: Int, level: Float, errors: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (chunksSent, lastLevel, sendErrors)
    }

    func noteSendError() {
        lock.lock()
        sendErrors += 1
        lock.unlock()
    }

    /// Modo Pensado: no se envía el micrófono mientras Grok piensa (ahorra batería y Bluetooth).
    var micPaused: Bool {
        get { lock.withLock { _micPaused } }
        set { lock.withLock { _micPaused = newValue } }
    }
    private var _micPaused = false

    private var isPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingBuffers > 0
    }

    func start() throws {
        engine.attach(player)
        try engine.connectNode(player, to: engine.mainMixerNode, format: playFormat)

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0 else {
            let session = AVAudioSession.sharedInstance()
            let detail = "\(Int(inputFormat.sampleRate)) Hz, \(inputFormat.channelCount) canal(es), "
                + "\(session.currentRoute.inputs.count) entrada(s), categoría \(session.category.rawValue)"
            throw AppError("No se pudo usar el micrófono (\(detail)).")
        }
        try input.installAudioTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            self?.handleMic(buffer)
        }
        engine.prepare()
        try engine.start()
        try player.playAudio()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
    }

    func interrupt() {
        player.stop()
        lock.lock()
        pendingBuffers = 0
        lock.unlock()
        try? player.playAudio()
    }

    func play(pcm16 data: Data) {
        let frames = data.count / 2
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                channel[i] = Float(sample) / 32768
            }
        }
        lock.lock()
        pendingBuffers += 1
        lock.unlock()
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pendingBuffers = max(0, self.pendingBuffers - 1)
            let idle = self.pendingBuffers == 0
            self.lock.unlock()
            if idle { self.onPlaybackIdle?() }
        }
    }

    private func handleMic(_ buffer: AVReadOnlyAudioPCMBuffer) {
        guard !isPlaying, !micPaused, let onMicChunk else { return }
        let frames = buffer.frameLength
        guard frames > 1 else { return }

        // Lee el micrófono como números entre -1 y 1.
        // Toma solo el primer canal. Si el audio viene intercalado (varios canales
        // juntos), salta de a `channels` muestras para no mezclar canales.
        let common = buffer.format.commonFormat
        var input = [Float](repeating: 0, count: frames)
        let ok: Bool = buffer.withUnsafeAudioBufferList { list in
            let first = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))[0]
            guard let raw = first.mData else { return false }
            let channels = max(1, Int(first.mNumberChannels))
            let bytes = Int(first.mDataByteSize)
            switch common {
            case .pcmFormatFloat32:
                guard bytes >= frames * channels * 4 else { return false }
                let p = raw.assumingMemoryBound(to: Float.self)
                for i in 0..<frames { input[i] = p[i * channels] }
            case .pcmFormatInt16:
                guard bytes >= frames * channels * 2 else { return false }
                let p = raw.assumingMemoryBound(to: Int16.self)
                for i in 0..<frames { input[i] = Float(p[i * channels]) / 32768 }
            case .pcmFormatInt32:
                guard bytes >= frames * channels * 4 else { return false }
                let p = raw.assumingMemoryBound(to: Int32.self)
                for i in 0..<frames { input[i] = Float(p[i * channels]) / 2_147_483_648 }
            default:
                return false
            }
            return true
        }
        guard ok else { return }

        var peak: Float = 0
        for value in input { peak = max(peak, abs(value)) }

        // Cambia la frecuencia de muestreo a la que espera Grok (interpolación lineal).
        let step = buffer.format.sampleRate / sendFormat.sampleRate
        var output: [Int16] = []
        output.reserveCapacity(Int(Double(frames) / step) + 2)
        var position = 0.0
        while position < Double(frames - 1) {
            let index = Int(position)
            let fraction = Float(position - Double(index))
            let value = input[index] * (1 - fraction) + input[index + 1] * fraction
            // Amplifica el micrófono del reloj (llega bajo) sin saturar: tanh suaviza los picos.
            let boosted = tanh(value * LiveAudio.micGain)
            output.append(Int16(boosted * 32767))
            position += step
        }
        guard !output.isEmpty else { return }

        lock.lock()
        chunksSent += 1
        lastLevel = peak
        lock.unlock()
        onMicChunk(output.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}
