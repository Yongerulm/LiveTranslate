# Live Translator

Live Translator is an iOS app for real-time AI-powered speech translation. The current foundation is a SwiftUI app that captures microphone audio, streams 24 kHz PCM16 audio to an OpenAI Realtime translation session, displays the multilingual spoken input transcript, shows Chinese Pinyin when Chinese characters are detected, and streams the English translation.

Development is intentionally phase-based. See [docs/DEVELOPMENT_PHASES.md](docs/DEVELOPMENT_PHASES.md) for the product and engineering roadmap.

## Current Status

- SwiftUI app shell with a translation-focused interface
- Tab navigation for translation, transcripts, and settings
- Secure OpenAI API key storage via Keychain
- Microphone capture with `AVAudioEngine`
- PCM16 audio conversion at 24 kHz
- One OpenAI Realtime translation WebSocket session targeting English output
- Multilingual spoken input transcript
- Chinese Pinyin display for Chinese input
- Start/stop translation button
- Live status indicators for API, translation, and audio activity
- Screen-awake handling while translation is active
- Local transcript history with searchable saved sessions
- Local meeting summary and Markdown share export
- Local API usage and cost estimates
- Dedicated `gpt-realtime-translate` model on `/v1/realtime/translations`
- Xcode project builds for iOS with code signing disabled for local verification

## Current Phase

Phase 7: API Usage & Cost Tracking.

The current app covers the first seven roadmap phases as local, build-verified functionality. Official billing retrieval, charts, alerts, and cloud-backed meeting intelligence should be added behind a backend before production release.

## OpenAI Realtime Notes

This app follows the OpenAI Realtime translation flow:

- Connect to `wss://api.openai.com/v1/realtime/translations?model=gpt-realtime-translate`
- Configure the target language with `session.update`
- Stream audio with `session.input_audio_buffer.append`
- Render spoken input from `session.input_transcript.delta`
- Render translated text from `session.output_transcript.delta`

For production mobile apps, prefer a backend-mediated setup with ephemeral credentials or WebRTC instead of embedding a standard API key directly on-device.

## Development

Open `Livetranslator.xcodeproj` in Xcode.

For a CLI build check:

```sh
xcodebuild -project Livetranslator.xcodeproj -scheme Livetranslator -destination generic/platform=iOS -derivedDataPath /tmp/LiveTranslatorDerivedData CODE_SIGNING_ALLOWED=NO build
```
