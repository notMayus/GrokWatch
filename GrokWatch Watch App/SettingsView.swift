import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var auth: AuthManager
    @AppStorage("clientVersion") private var clientVersion = ""
    @AppStorage("liveVoice") private var liveVoice = "eve"
    @State private var probeResult: String?
    @State private var probing = false

    var body: some View {
        Form {
            Section {
                Picker("Modo", selection: $store.chatMode) {
                    ForEach(GrokChatMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
            } header: {
                Text("Chat")
            } footer: {
                Text(store.chatMode.detail + ". Igual que el menú de grok.com.")
            }

            Section {
                Picker("Modelo", selection: $store.selectedModelID) {
                    ForEach(store.availableModels) { model in
                        Text(model.displayName).tag(model.id)
                    }
                }
                Button("Actualizar lista") {
                    Task { await store.loadModels(force: true) }
                }
            } header: {
                Text("Modelo del Live Pensado")
            } footer: {
                if let error = store.modelsError {
                    Text(error)
                }
            }

            Section {
                TextField("Versión de cliente", text: $clientVersion)
            } header: {
                Text("Avanzado")
            } footer: {
                Text("Versión de cliente: déjalo vacío salvo que te lo pida la guía.")
            }

            Section {
                Picker("Voz de Grok", selection: $liveVoice) {
                    ForEach(LiveSession.voices, id: \.self) { voice in
                        Text(voice.capitalized).tag(voice)
                    }
                }
            } header: {
                Text("Modo Live")
            } footer: {
                Text("Se aplica la próxima vez que inicies el modo Live.")
            }

            Section {
                Button(probing ? "Probando…" : "Probar modo Live") {
                    probing = true
                    probeResult = nil
                    Task {
                        probeResult = await store.probeLive()
                        probing = false
                    }
                }
                .disabled(probing)
                if let probeResult {
                    Text(probeResult)
                        .font(.caption2)
                }
            } header: {
                Text("Experimento: voz en vivo")
            }

            Section {
                Button("Cerrar sesión", role: .destructive) { auth.logout() }
            }

            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text(VersionGrok.texto).font(.caption.weight(.semibold))
                    Text("Creada el \(VersionGrok.creadaTexto)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Acerca")
            } footer: {
                Text("GrokWatch existe desde hace \(VersionGrok.edadTexto).")
            }
        }
        .navigationTitle("Ajustes")
    }
}
