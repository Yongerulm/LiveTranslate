# SpeechKey — Project Status

**Internal codename:** `LiveTranslator`
**Bundle ID:** `ai.vaitl.speechkey`
**Target use case:** Real-time speech translation for Bosch / UAES China-meetings (ZH ↔ EN ↔ DE)
**Last updated:** June 15, 2026

---

## What it is

Native iOS + Apple Watch app for low-latency speech translation. Optimised for the China-meeting scenario where ZH (Mandarin) gets transcribed by iFLYTEK IST and chained through gpt-4o-mini / DeepSeek into EN and DE in parallel. Three-column "Meeting" mode renders ZH source, EN translation, and DE translation side by side, each as separate chat-style bubbles per speaker pause.

BYOK (Bring Your Own Key) model. All credentials live in the iOS Keychain — nothing is ever sent home. The user picks which providers to enable at onboarding time; only those keys are requested.

## Provider stack

| Layer | Provider | Notes |
|---|---|---|
| Mandarin ASR | iFLYTEK IST (Global RTASR) | WebSocket, HMAC-SHA256 signed, `dwa=wpgs` streaming partials |
| Translation MT | gpt-4o-mini OR DeepSeek | DeepSeek is the China-accessible fallback (no VPN needed) |
| Latin ASR + MT (alt) | OpenAI Realtime translations endpoint | `gpt-realtime-translate`, separate from Hybrid path |
| TTS output | OpenAI / ElevenLabs / MiniMax / Apple System | Per-provider voice picker; A2DP playback to AirPods |
| Glossary | Local GlossaryStore | Aliases for ASR drift (e.g. "Max" → "Markus"), injected into MT system prompt |

## Phase log

The codebase has gone through nine phase clusters. Each phase is a self-contained chunk of work, usually 1–6 sub-tasks.

### Phase 2 — Meeting transcript foundation
- `MeetingTranscriptStore` with `appendChinese / English / German` API
- Chained EN → DE MT in iFLYTEK service
- Phase 2 #128 was per-segment latency log, later superseded by Phase 9A `LatencyTracer`

### Phase 3 — Three-column Meeting UI
- ZH / EN / DE columns, each independently scrollable
- DE fallback banner when target language is disabled
- Settings toggle for `translateToGermanEnabled`

### Phase 4 — Glossary / terminology
- `GlossaryEntry` model + `GlossaryStore` with aliases
- System-prompt injection for both EN and DE MT calls
- Post-MT correction for ASR drift on proper names

### Phase 5 — Latency
- 5A: Glossary master toggle (default OFF — adds tokens to every MT call)
- 5B: Parallel ZH→EN || ZH→DE instead of chained
- 5C: IST `wpgs` streaming partials
- 5E: DeepSeek as drop-in MT provider for China connectivity

### Phase 6 — Bug fix cascade
- 6A: AirPods Bluetooth audio-gate
- 6B: IST send-failure spam + stale-audio dump on reconnect
- 6C: 12s URLSession receive timeout — actual root cause of every IST stall before this fix
- 6D: Leading punctuation strip + OpenAI Realtime timeout
- 6E: OpenAI Realtime session.update schema migration (`audio.input.transcription`)
- 6F rollback: Translations endpoint still rejects `audio.output.voice`

### Phase 7 — Onboarding + provider UX
- 7A: 8-step onboarding (concept → pipeline → multi-pick → per-provider keys → done)
- 7B: `UserEnabledProvidersStore` + filtered AI-providers list + add-provider sheet

### Phase 8 — Readability
- Sentence-split transcript rendering (Latin `.!?` + CJK `。！？` with abbreviation guard)
- "Always show onboarding" debug toggle for testing the flow

### Phase 9 — Realtime investigation diagnostics + AirPods routing fix

This phase is currently active. It started as a debugging harness for "intermittent transcript freezes" on AirPods and grew into a Bluetooth-routing rework.

- **9A**: `LatencyTracer` service — per-segment UUID trace stamped at 7 stages (`capture`, `vad`, `wsSent`, `serverRecv`, `mtStart`, `mtEnd`, `uiUpdate`), emits a single greppable summary line per segment.
- **9B**: Audio telemetry in `AudioCaptureService` — 2 s sliding-window RMS / Peak, VAD state machine with hysteresis, AVAudioEngine zero-PCM sanity counter.
- **9C**: `MainThreadStallDetector` — background `DispatchSourceTimer` at 100 ms probe interval, 50 ms stall threshold, emits `[main-stall] drift=Xms` lines.
- **9D**: Trace points wired through iFLYTEK + OpenAI Realtime pipelines using the meeting segment UUID as the trace key (no race).
- **9E**: Audio telemetry routed through the user-exportable diagnostic store + IST early-warning gap watchdog at 3 s (the existing 25 s reconnect is too coarse to debug stalls in real time).
- **9F**: Chat-bubble look — each sentence in its own RoundedRectangle, larger inter-segment spacing so IST `sub_end` pauses visually separate "speech blobs".
- **9G**: Drop `.allowBluetoothHFP` when input is locked to iPhone Mic. HFP was stealing the route even when iPhone-Mic was preferred, producing 24 s zero-PCM streaks while `engine.isRunning=true`.
- **9H**: Add `.allowBluetoothA2DP` explicitly. It is NOT implicit for `.playAndRecord` — dropping HFP without adding A2DP killed all Bluetooth output.
- **9I**: Drop `.defaultToSpeaker`. It fights A2DP for the output slot when HFP is no longer holding the route. Speaker fallback moved into `applyOutputPreferenceOnSessionQueue` as an explicit override.
- **9J**: Re-apply output preference 300 ms after `setActive(true)`. AirPods A2DP takes ~50–200 ms to register in the new session's route — the immediate check races that. The `.automatic` branch now checks `availableInputs` (which lists Bluetooth devices regardless of route timing) instead of `currentRoute.outputs`.
- **9K — important revert**: 9G was wrong. `.playAndRecord` without `.allowBluetoothHFP` does not route ANY Bluetooth output, even with `.allowBluetoothA2DP` set — iOS treats A2DP as media-only and refuses to bring it into a record-capable session. Markus' "No Output when recording starts" report traced back to this. HFP is now allowed again across all input preferences; the iPhone-Mic input enforcement happens via `setPreferredInput(builtInMic)` instead.
- **9L — second iteration**: Research (Apple Developer forum thread 741513, WWDC-lab accepted answer) pointed at `[.allowBluetoothA2DP]` only + activation-ordering fix. Tested but failed empirically — see 9R below.
- **9M / 9N**: Pre-warm the realtime output engine at recording start so iOS sees active output samples and can commit A2DP. 9N refined to use the HARDWARE output format (typically 48 kHz stereo) and a looping silent buffer — `AVAudioPlayerNode.play()` without scheduled buffers doesn't produce real samples and iOS' routing layer doesn't notice.
- **9O — receiver rescue**: If after 600 ms the route is still receiver-only (no headphones, no A2DP committed), explicitly call `overrideOutputAudioPort(.speaker)` so the user hears the translation through the loud built-in speaker instead of the inaudible call earpiece.
- **9P — speaker-as-valid output**: The single biggest blocker. `SpeechOutputService.currentRouteIsExternal()` historically returned false for `.builtInSpeaker`, which meant **all TTS playback was suppressed** when the route was the phone speaker (designed under the assumption "translation audio is private to headphones only"). After all the routing fixes above succeeded at getting iOS to route audio TO the speaker, this gate killed the output again. Speaker is now treated as a valid playback destination; only the call earpiece (`builtInReceiver`) is rejected.
- **9Q — release speaker override on newDeviceAvailable**: The 1.5 s self-trigger suppression window was swallowing the `newDeviceAvailable` events iOS posts when AirPods come into the route shortly after `setActive(true)`. Combined with 9O's receiver rescue, that meant once the speaker override fired it never released, blocking A2DP forever. Now any external device becoming available immediately releases the override regardless of suppression window.
- **9R — final empirical correction**: 9L's "`.allowBluetoothA2DP` alone" pattern worked in Apple's lab but on Markus' iOS 18 build it kicked AirPods out of the audio session entirely (route picker showed only iPhone and Lautsprecher). Reverted to `[.allowBluetoothHFP, .allowBluetoothA2DP]` so AirPods stay in the session. Output to AirPods now works through A2DP; input ideally stays on the built-in mic via `setPreferredInput`. Trade-off: iOS may still occasionally pick AirPods HFP for input, which degrades ASR quality — a Phase 10 user-mode picker will let the user explicitly choose between "iPhone mic + iPhone speaker" (max ASR) vs "AirPods both ways" (private listening) vs "AirPods output / iPhone mic" (current default).
- **9S — voice engine picker in Audio settings**: Adds a `Voice Engine` row to Settings → Audio bound to the active provider's `VoicePreference`. Previously the voice could only be changed inside each provider's detail page (Settings → AI Providers → iFLYTEK → Voice), four taps deep. The picker shows iOS / ElevenLabs / MiniMax with credential-status hints ("no key — falls back to iOS Voice") so users understand before picking whether the option will silently fall back. Per-provider persistence is preserved — each provider keeps its own preferred voice, the picker reflects whichever provider is active.

## Diagnostic export tags

Grep filters that surface specific signals in the user-exportable diagnostic log:

| Tag | Source | What it tells you |
|---|---|---|
| `[trace XXXX]` | `LatencyTracer` | Per-segment timeline `cap→ws→srv→mt→ui` with millisecond deltas |
| `[audio-telem]` | `AudioCaptureService` | 2 s window RMS / Peak / route / VAD state |
| `[vad]` | `AudioCaptureService` | Silent ↔ Speaking transitions with hysteresis |
| `[audio-sanity]` | `AudioCaptureService` | "engine running but zero-PCM" — Bluetooth-route corruption signature |
| `[main-stall]` | `MainThreadStallDetector` | Main-thread drift >50 ms |
| `[ws-gap]` | iFLYTEK RTASR + OpenAI Realtime | Server silence >3 s while audio still flowing |

## File map

```
Live_APP/Livetranslator/
├── LiveTranslator 2/
│   ├── Models/
│   │   ├── AppError.swift
│   │   ├── GlossaryEntry.swift
│   │   ├── MeetingTranscriptStore.swift
│   │   └── TranscriptModel.swift
│   ├── Services/
│   │   ├── AudioCaptureService.swift          ← Phase 9B/G/H/I/J live here
│   │   ├── GlossaryStore.swift
│   │   ├── HybridModeSettings.swift
│   │   ├── IFlytekRTASRService.swift          ← Phase 9E gap watchdog
│   │   ├── LatencyTracer.swift                ← Phase 9A
│   │   ├── MainThreadStallDetector.swift      ← Phase 9C
│   │   ├── MiniMaxTTSService.swift
│   │   ├── OpenAIRealtimeService.swift        ← Phase 9D trace stamps + ws-gap
│   │   ├── ProviderHealthTester.swift
│   │   ├── SpeechOutputService.swift
│   │   ├── UserEnabledProvidersStore.swift
│   │   └── …
│   ├── Utilities/
│   │   ├── Constants.swift
│   │   ├── KeychainHelper.swift
│   │   └── SentenceSplitter.swift              ← Phase 8
│   ├── ViewModels/
│   │   └── TranslationViewModel.swift          ← Phase 9 diagnostic wiring
│   └── Views/
│       ├── GlossaryView.swift
│       ├── MeetingTranscriptView.swift         ← Phase 9F chat-bubble look
│       ├── OnboardingView.swift                ← Phase 7A
│       ├── SettingsView.swift                  ← Phase 7B
│       └── TranslationView.swift               ← Phase 8 + 9F
└── LiveTranslator Watch App Watch App/
    ├── ContentView.swift
    └── LiveTranslator_Watch_AppApp.swift
```

## Open

- **Phase 5D**: SSE streaming for gpt-4o-mini MT calls (would cut perceived latency further by streaming tokens instead of waiting for the full response).
- Marketing hero images via Nano Banana Pro (waiting for user to confirm provider key option).

## How to read the trace lines

A typical healthy segment trace:

```
[trace 2C8C] route=ist capture→serverRecv:0ms serverRecv→uiUpdate:591ms total:591ms
```

`capture` and `serverRecv` are stamped together at IST's `sub_end` (the segment lock). The 591 ms is the MT round-trip + UI commit. With Hybrid MT (OpenAI / DeepSeek) instead of xftrans, this drops to 400–700 ms; with `mtStart` / `mtEnd` stamps showing the MT span, you can tell whether a slow segment is server-bound or client-bound.

A stalled trace looks like this:

```
[ws-gap] IST server silent for 3.5s while audio still flowing
```

That fires after 3 s. If you see it in the export, the IST WebSocket has stopped responding while we were still sending audio. The 25 s `IST read silence` reconnect line follows if the silence continues.
