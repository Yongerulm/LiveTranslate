# Live Translator Development Phases

This document is the product and engineering contract for Live Translator. The app is built phase by phase. A later phase should not be implemented until the current phase is stable enough to use on a real iPhone.

## Product Vision

Live Translator evolves in four product stages:

1. Live Translator
2. Transcript Recorder
3. AI Meeting Assistant
4. AI Productivity Tool

The codebase should stay modular enough for future local persistence, meeting summaries, exports, usage analytics, cloud sync, macOS support, team accounts, and enterprise features.

## Phase 1: Core Translation MVP

Status: implemented and build-verified.

Goal: stable realtime speech translation.

Current scope:

- Microphone capture through `AVAudioEngine`
- Realtime audio streaming to OpenAI translation sessions
- Multilingual spoken input transcript
- English translated output stream
- Chinese Pinyin display when Chinese characters are detected
- Start/stop translation control
- API key entry and Keychain storage
- Basic connection and runtime error handling
- Low-latency PCM16 audio pipeline
- Network reachability monitoring
- Audio interruption handling
- Idle timer control while translation is active
- Safe pause behavior when the app moves to the background

Architecture:

- `Views/`: SwiftUI screens and reusable UI components
- `ViewModels/`: UI state, recording control, transcript buffering
- `Services/`: audio capture, audio conversion, OpenAI Realtime transport, network monitoring
- `Models/`: domain state and error types
- `Utilities/`: constants, styling helpers, secure key storage

Stability checklist before Phase 2:

- Real iPhone recording starts and stops reliably
- Spoken input appears while speaking
- English translation streams with acceptable latency
- Chinese input produces Pinyin when transcript text contains Chinese characters
- API-key errors and WebSocket errors are visible to the user
- Network loss stops active capture and surfaces a clear error
- Audio interruptions stop active capture and leave the app recoverable
- Active translation keeps the screen awake
- App builds cleanly for generic iOS device
- No required feature depends on simulator-only behavior

Testing:

- Run a generic iOS build with `CODE_SIGNING_ALLOWED=NO`
- Run on a physical iPhone
- Test microphone permission denied, invalid API key, network disconnect, and repeated start/stop
- Test short and long speech in at least Chinese, German, and English

## Phase 2: UI / UX Foundation

Status: implemented and build-verified.

Goal: make the MVP feel like a polished premium Apple-native app.

Scope:

- Navigation structure
- Settings screen
- Polished dark-mode-first visual system
- Responsive layout
- Premium cards, buttons, typography, spacing
- Apple-style animations
- App icon concept
- Tab structure for translation, transcripts, and settings

Exit criteria:

- The first screen feels complete and focused
- Settings exist for API key and core preferences
- Layout is stable on common iPhone sizes

## Phase 3: Live Status System

Status: implemented and build-verified.

Goal: make the realtime system visibly alive.

Scope:

- API states: connected, disconnected, reconnecting, invalid API key, server unreachable
- Translation states: idle, listening, translating, speaking, error
- Audio states: microphone active, audio detected, no audio
- Animated status indicators, audio waves, pulsing microphone, smooth transitions
- Live microphone level feedback in the translation screen

Exit criteria:

- The UI clearly communicates what the app is doing at every moment
- Audio wave animation reacts to live microphone levels

## Phase 4: Device & Runtime Stability

Status: implemented and build-verified.

Goal: reliable behavior during real conversations.

Scope:

- Disable iPhone auto-lock while translation is active
- Restore normal idle timer behavior when inactive
- Audio interruption recovery
- Network recovery
- Foreground stability
- Safe session save before interruption-driven stops

Implementation note:

- Use `UIApplication.shared.isIdleTimerDisabled = true` only while active translation is running.

## Phase 5: Transcript System

Status: implemented and build-verified.

Goal: persist conversations and transcripts.

Scope:

- Saved sessions
- Timestamps
- Multilingual spoken input and translated output separation
- Multilingual transcript storage
- Searchable session history
- Transcript detail view
- Local JSON persistence in Application Support

Data model:

- Title
- Date
- Languages
- Duration
- Transcript
- Translation
- Tags

## Phase 6: AI Meeting Summary

Status: implemented and build-verified.

Goal: turn ended sessions into useful meeting artifacts.

Scope:

- Save transcript
- Generate local heuristic summary
- Extract action items
- Export transcript
- Executive summary, decisions, risks, next steps
- Markdown export through the iOS share sheet

Next improvement:

- Replace the local heuristic summary with an OpenAI-powered summary pipeline behind an explicit user action.

## Phase 7: API Usage & Cost Tracking

Status: implemented and build-verified as local usage estimates.

Goal: business-grade transparency for API usage.

Scope:

- Today cost
- Monthly cost
- Total usage
- Model usage
- Session count
- Total recorded time
- Local realtime-session cost estimate in Settings

Security note:

- Production usage and billing data should be mediated through a backend, not fetched directly from an untrusted mobile client.

Next improvement:

- Add backend-mediated official usage retrieval, budget alerts, and charts once the app has a server-side component.
