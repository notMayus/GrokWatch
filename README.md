# GrokWatch ⌚️🤖

**A personal Apple Watch + iPhone app to talk to Grok — by text and by voice — using my own X Premium subscription.**

> 🇪🇸 *Resumen en español al final.*

GrokWatch started with a simple question: *can I have Grok on my wrist?*  
There is no official Grok app for Apple Watch, so I built one: a watchOS app with an iPhone companion that logs in with my X account, syncs my grok.com history, and supports real-time voice conversations — including a "think" mode that answers with **Grok 4.7**.

I'm a medical student, not a professional developer. I built this over a few days with Xcode on my Mac and an AI coding assistant (Claude), testing every step on my real Apple Watch and iPhone. This README documents **what the app does and how it was built — including the problems along the way.**

---

## 📅 When this was built

This repository has a single commit, so GitHub shows only the day I uploaded the code — not when the app was actually made. The real dates, taken from the project files on my Mac:

| | Date (UTC−4, Bolivia) | Evidence |
|---|---|---|
| **Project started** | **Sunday 29 November 2026, ~20:49** | `Compartido/Keychain.swift` — the first file I wrote by hand |
| Xcode project created | 29 November 2026, 21:13 | `GrokWatch.xcodeproj`, the asset catalog and both test targets — the files Xcode writes when a project is created — all timestamped 21:13:52–53 |
| First backup of my own | 29 November 2026, 21:30 | first file in my local `respaldos/` folder |
| **Uploaded to GitHub** | **Sunday 13 December 2026, 17:51** | the only commit in this repo (`git log`) |

So there are **14 days of work between the first line of code and this repository existing**, and none of it shows in the commit history.

<details>
<summary>How solid is this, and what I'm leaving out</summary>

These are **file modification times**, not creation times: macOS birth timestamps weren't available through the tooling I used. For files that were never edited again — the Xcode template files for the test targets, the asset catalog — modification time is effectively creation time, and three independent ones agree on the same minute, which is what makes 29 November the date I trust.

One file does carry an older timestamp: `GrokWatch Watch App/GrokWatch Watch App-Bridging-Header.h`, dated 19 October 2026. It is 104 bytes and contains nothing but the stock comment Xcode puts in a new bridging header. Xcode copies that file from its own templates and the template's date comes with it, so the date belongs to my Xcode install, not to this project. I'm excluding it, and saying so rather than quietly dropping it.

The app itself carries the start date in code — `Compartido/VersionGrok.swift` — written as a constant on purpose. Build dates change on every build and file dates are lost the moment anything is copied, backed up or uploaded here, which is exactly how the original date went missing in the first place.

</details>

---

## ✨ Features

| | Apple Watch | iPhone |
|---|---|---|
| Login with X account (QR code / link) | ✅ | ✅ |
| Text chat with Grok (dictation on the watch) | ✅ | ✅ |
| Full grok.com history — read & continue chats | ✅ last chats | ✅ all, with images & formatting |
| Chats sync with the official Grok app | ✅ | ✅ |
| Chat mode: Auto / Fast / Expert | ✅ | ✅ |
| **Live voice — Fast** (real-time voice model) | ✅ | relay |
| **Live voice — Think** (Grok 4.7 + voice) | ✅ | relay |
| Swipe navigation: History ← Chat → Live | ✅ | ✅ + Liquid Glass tab bar |

---

## 🏗 Architecture

```mermaid
flowchart LR
    W[⌚ Apple Watch<br/>mic + speaker + UI] -- WatchConnectivity<br/>16 kHz PCM audio + events --> P[📱 iPhone<br/>relay in background]
    W -- HTTPS --> G1[grok.com<br/>chat + history]
    P -- WebSocket --> V[xAI Realtime Voice<br/>grok-voice-latest]
    P -- WebSocket --> S[xAI Speech-to-Text]
    P -- HTTPS stream --> M[Grok 4.7<br/>Grok CLI endpoint]
    P -- HTTPS --> T[xAI Text-to-Speech]
```

- **`GrokWatch Watch App/`** — watchOS UI, chat, settings, Live voice (mic capture, resampling, playback).
- **`GrokWatch iPhone/`** — iPhone app: history, chat, and the **relay** that talks to xAI's voice APIs.
- **`Compartido/`** (shared) — OAuth login, API client, Keychain, text formatting for Grok replies.

---

## 🛠 How it was built (and what went wrong)

### 1. Logging in with an X Premium account
Third-party apps can't use a regular API key tied to a personal subscription, so the app uses the **OAuth 2.0 device-code flow** (the same flow the Grok CLI uses): the watch shows a **QR code**, I approve it on my phone, and the app receives access + refresh tokens stored in the Keychain.

### 2. Text chat
First version used the Grok CLI chat endpoint with streaming (Server-Sent Events).  
❗ *Problem:* the server started returning **HTTP 426 – client version too old**.  
✅ *Fix:* the app reads the required version from the error and retries automatically.

### 3. Live voice on the watch — the big one
❗ *Problem:* **watchOS does not allow WebSocket connections** for regular apps (Apple TN3135), so the watch can't talk to the real-time voice API directly.  
✅ *Fix:* the **iPhone acts as a relay**. The watch records the mic, converts it to 16 kHz PCM, and streams it over **WatchConnectivity**; the iPhone forwards it to xAI's realtime voice API and streams Grok's voice back to the watch.

Other problems solved here:
- Mic level stayed at **0%** → switched the audio session mode and wrote a manual linear resampler instead of `AVAudioConverter`.
- The iPhone app had to stay open → it now keeps itself alive in the background **only during a Live session** (silent audio), and shuts down automatically.
- Speech was transcribed in random languages (Telugu, Arabic…) → a buffer-reading bug distorted the audio; fixed by reading the raw `AudioBufferList` correctly. Also added a soft-limited **mic gain** because the watch mic is quiet.

### 4. My real grok.com history on the watch and iPhone
Using the conversations scope, the app reads and writes my **grok.com history**, so chats started on the watch appear in the official Grok app and vice versa — including **generated images** and Grok's formatting (tables, lists, code), which had internal tags that needed cleaning.

### 5. "Which model is actually answering?"
❗ grok.com rejected the model name `grok-4.7` ("Model is not found").  
✅ By querying grok.com's model list I learned it selects models by **mode** (Auto → `grok-4-auto`, Fast → `grok-3`, Expert → `grok-4`). The app now sends the mode and **shows which model answered** each message.

### 6. Live "Think" mode with Grok 4.7
The real-time voice model is fast but it's a voice model. To get answers from **Grok 4.7** by voice I built a pipeline on the iPhone:
**streaming speech-to-text → Grok 4.7 (streamed) → text-to-speech sentence by sentence → watch**.  
Fixes along the way: phrases transcribed twice (deduplication of final transcripts), answers in English (forced Spanish instructions + `es-MX` voice).

### 7. Battery
Reviewed both apps for background drain:
- iPhone closes the Live session if the watch stops sending a heartbeat for 60 s.
- Watch auto-closes Live after 2 minutes of silence and pauses the mic while Grok 4.7 is thinking.
- Removed a debug view that refreshed twice per second.
- Cleaned all Xcode warnings, including iOS/watchOS 27 audio API deprecations.

---

## ⚠️ Important note (honest disclosure)

This is a **personal prototype**. It authenticates with **my own X Premium account** using the Grok CLI OAuth client and some **internal / undocumented endpoints** (grok.com app-chat API). These are not official APIs for third-party apps and may change at any time. It is not distributed and not intended for production use — I'd love to rebuild it on official APIs.

## ▶️ Running it
Requires Xcode (iOS/watchOS 27 SDK), a paired Apple Watch, and an X Premium / Grok account.  
Open `GrokWatch.xcodeproj`, set your own **Team** and **Bundle Identifier** (they are blank / `com.example` in this repo), run the `GrokWatch` scheme on iPhone and `GrokWatch Watch App` on the watch, then log in with the QR code.

---

## 🇪🇸 Resumen en español

**GrokWatch** es una app personal para Apple Watch y iPhone que me permite hablar con Grok por texto y por voz usando mi suscripción de X Premium. Soy estudiante de Medicina y la construí en pocos días con Xcode y un asistente de programación con IA (Claude), probando cada paso en mi reloj y mi iPhone reales.

**La empecé el domingo 29 de noviembre de 2026 por la noche** y la subí aquí el 13 de diciembre, en un solo commit. Esos 14 días de trabajo no aparecen en el historial de GitHub; arriba está el detalle de las fechas y de en qué me baso para afirmarlas.

Lo más interesante del proceso:
- El reloj **no permite conexiones de voz en tiempo real**, así que el **iPhone hace de puente**: recibe mi voz del reloj, habla con Grok y le devuelve la respuesta.
- La app **lee y escribe mi historial de grok.com**, así que los chats se ven también en la app oficial.
- Tiene un **modo Live "Pensado"** que responde con **Grok 4.7** por voz (voz → texto → Grok 4.7 → voz).
- Resolví problemas de versión de cliente, micrófono, transcripciones en otros idiomas, nombres de modelos y **consumo de batería**.

Es un **prototipo personal** que usa endpoints no oficiales; no se distribuye.
