//
//  LivetranslatorTests.swift
//  LivetranslatorTests
//
//  Created by Markus Vaitl on 2026/4/26.
//

import Foundation
import Testing
@testable import Livetranslator

struct LivetranslatorTests {

    @MainActor
    @Test func partialTranscriptReplacesInsteadOfAppending() async throws {
        let coordinator = TranscriptCoordinator()
        var transcript = LiveTranscript()
        let sessionID = UUID()

        #expect(coordinator.ingest(
            text: "I have no idea",
            role: .input,
            phase: .partial,
            provider: .iflytek,
            sessionID: sessionID,
            into: &transcript
        ))

        #expect(coordinator.ingest(
            text: "I have no idea why",
            role: .input,
            phase: .partial,
            provider: .iflytek,
            sessionID: sessionID,
            into: &transcript
        ))

        #expect(transcript.fullText == "I have no idea why")
    }

    @MainActor
    @Test func finalTranscriptCommitsOnlyOnce() async throws {
        let coordinator = TranscriptCoordinator()
        var transcript = LiveTranscript()
        let sessionID = UUID()

        _ = coordinator.ingest(
            text: "I have no idea why it is always like this",
            role: .input,
            phase: .partial,
            provider: .iflytek,
            sessionID: sessionID,
            into: &transcript
        )

        #expect(coordinator.ingest(
            text: "I have no idea why it is always like this",
            role: .input,
            phase: .final,
            provider: .iflytek,
            sessionID: sessionID,
            into: &transcript
        ))

        #expect(!coordinator.ingest(
            text: "I have no idea why it is always like this",
            role: .input,
            phase: .final,
            provider: .iflytek,
            sessionID: sessionID,
            into: &transcript
        ))

        #expect(transcript.fullText == "I have no idea why it is always like this")
    }

    @Test func transcriptNormalizerCleansSpacing() async throws {
        #expect(TranscriptTextNormalizer.normalize("Test123") == "Test 123")
        #expect(TranscriptTextNormalizer.normalize("Hello ,world") == "Hello, world")
    }

    @MainActor
    @Test func streamingDeltasPreserveSpacesWithoutBreakingSplitWords() async throws {
        var transcript = LiveTranscript()
        transcript.append("then")
        transcript.append(" I'm")
        transcript.append(" curious")
        transcript.append(" whether")
        transcript.append(" it's")
        transcript.append(" working")
        transcript.append(" here")

        #expect(transcript.fullText == "then I'm curious whether it's working here")

        var splitWordTranscript = LiveTranscript()
        splitWordTranscript.append("work")
        splitWordTranscript.append("ing")
        splitWordTranscript.append(" here")

        #expect(splitWordTranscript.fullText == "working here")
    }

    @MainActor
    @Test func transcriptCoordinatorPreservesDeltaSpacing() async throws {
        let coordinator = TranscriptCoordinator()
        var transcript = LiveTranscript()
        let sessionID = UUID()

        _ = coordinator.ingest(
            text: "then",
            role: .output,
            phase: .delta,
            provider: .openAI,
            sessionID: sessionID,
            into: &transcript
        )
        _ = coordinator.ingest(
            text: " I'm",
            role: .output,
            phase: .delta,
            provider: .openAI,
            sessionID: sessionID,
            into: &transcript
        )
        _ = coordinator.ingest(
            text: " curious",
            role: .output,
            phase: .delta,
            provider: .openAI,
            sessionID: sessionID,
            into: &transcript
        )

        #expect(transcript.fullText == "then I'm curious")
    }

    @MainActor
    @Test func adjacentShortDuplicateSegmentsAreDropped() async throws {
        var transcript = LiveTranscript()
        transcript.append("No way.")
        transcript.append(" No way.")

        #expect(transcript.fullText == "No way.")
    }

    @Test func diagnosticRedactorRemovesSecrets() async throws {
        let raw = "Authorization: Bearer sk-live-secret key=AIzaSy1234567890abcdef api_key=\"abc\" signature=\"sig\""
        let redacted = DiagnosticRedactor.redact(raw)

        #expect(!redacted.contains("sk-live-secret"))
        #expect(!redacted.contains("AIzaSy1234567890abcdef"))
        #expect(!redacted.contains("api_key=\"abc\""))
        #expect(!redacted.contains("signature=\"sig\""))
        #expect(redacted.contains("[REDACTED]"))
    }

}
