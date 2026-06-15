import Foundation

struct TranslationLanguage: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let realtimeCode: String
    let speechVoiceIdentifier: String
    let testPhrase: String
    let flag: String

    static let english = TranslationLanguage(
        id: "en",
        name: "English",
        realtimeCode: "en",
        speechVoiceIdentifier: "en-US",
        testPhrase: "Live translation audio is ready.",
        flag: "🇬🇧"
    )

    static let supported: [TranslationLanguage] = [
        .english,
        TranslationLanguage(
            id: "de",
            name: "German",
            realtimeCode: "de",
            speechVoiceIdentifier: "de-DE",
            testPhrase: "Die Audioausgabe der Live-Uebersetzung ist bereit.",
            flag: "🇩🇪"
        ),
        TranslationLanguage(
            id: "zh",
            name: "Chinese",
            realtimeCode: "zh",
            speechVoiceIdentifier: "zh-CN",
            testPhrase: "实时翻译音频已准备就绪。",
            flag: "🇨🇳"
        ),
        TranslationLanguage(
            id: "fr",
            name: "French",
            realtimeCode: "fr",
            speechVoiceIdentifier: "fr-FR",
            testPhrase: "La sortie audio de traduction est prete.",
            flag: "🇫🇷"
        ),
        TranslationLanguage(
            id: "es",
            name: "Spanish",
            realtimeCode: "es",
            speechVoiceIdentifier: "es-ES",
            testPhrase: "El audio de traduccion en vivo esta listo.",
            flag: "🇪🇸"
        ),
        TranslationLanguage(
            id: "it",
            name: "Italian",
            realtimeCode: "it",
            speechVoiceIdentifier: "it-IT",
            testPhrase: "L'audio della traduzione live e pronto.",
            flag: "🇮🇹"
        ),
        TranslationLanguage(
            id: "ja",
            name: "Japanese",
            realtimeCode: "ja",
            speechVoiceIdentifier: "ja-JP",
            testPhrase: "ライブ翻訳の音声出力の準備ができました。",
            flag: "🇯🇵"
        )
    ]

    static func language(for id: String) -> TranslationLanguage {
        if id == auto.id { return auto }
        return supported.first { $0.id == id } ?? .english
    }

    /// Sentinel "auto-detect" language for source-side selection.
    /// Distinct from `.english` so providers can branch on `id == "auto"`
    /// and skip sending a `language` hint to their underlying API.
    ///
    /// Picked deliberately as `id: "auto"` (not a real ISO code) so any
    /// downstream code that forwards the id to a provider without
    /// translating it will fail loudly (server rejects "auto" as a
    /// language code), rather than silently treating it as a valid
    /// language and producing wrong output.
    static let auto = TranslationLanguage(
        id: "auto",
        name: "Auto-detect",
        realtimeCode: "auto",
        speechVoiceIdentifier: "en-US",   // TTS fallback if speech-output is on without a known source
        testPhrase: "Auto-detecting language.",
        flag: "🌐"
    )

    var isAuto: Bool { id == "auto" }
}
