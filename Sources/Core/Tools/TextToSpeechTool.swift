//
//  TextToSpeechTool.swift
//  AppAgent
//

import Foundation

#if canImport(AVFoundation)
import AVFoundation
import NaturalLanguage
#endif

/// Tool for converting text to speech using iOS AVSpeechSynthesizer.
///
/// Reference: hermes-agent `text_to_speech` tool.
public struct TextToSpeechTool: ToolProtocol {
    public let deferredGroup: String?
    public let name = "text_to_speech"
    public let description = """
        Speak text aloud on the device. For a request to read the same text multiple times,
        make one call with the text once and repeat_count set to the requested number.
        """
    public let parameters = Tool.Schema(
        properties: [
            "text": .string(description: "The text to speak once. Total playback text must fit 4000 characters."),
            "repeat_count": .integer(description: "Number of consecutive readings within this call. Defaults to 1.", minimum: 1, maximum: 4000),
            "language": .string(
                description: "Optional BCP 47 voice language (e.g., 'zh-CN'). When omitted, detect the language of the text."
            ),
            "rate": .number(
                description: "Speech rate (0.0 to 1.0, default: 0.5).",
                defaultValue: .number(0.5)
            )
        ],
        required: ["text"]
    )
    public let group: String = "media"
    public let safetyLevel: Tool.SafetyLevel = .safe

    public init(deferredGroup: String? = nil) {
        self.deferredGroup = deferredGroup
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        guard let text = arguments["text"]?.stringValue, !text.isEmpty else {
            return .error("Missing required parameter: text")
        }

        if text.count > 4000 {
            return .error("Text exceeds maximum length of 4000 characters (\(text.count) provided).")
        }

        let repetitions: Int
        if let value = arguments["repeat_count"] {
            guard let number = value.numberValue, let count = Int(exactly: number),
                  (1...4000).contains(count) else {
                return .error("repeat_count must be an integer between 1 and 4000.")
            }
            repetitions = count
        } else {
            repetitions = 1
        }

        guard text.count * repetitions + repetitions - 1 <= 4000 else {
            return .error("Repeated text exceeds the maximum playback length of 4000 characters.")
        }

        #if canImport(AVFoundation)
        try Task.checkCancellation()
        let spokenText = Array(repeating: text, count: repetitions).joined(separator: "\n")
        let language = Self.speechLanguage(for: text, requested: arguments["language"]?.stringValue)
        let rate = Float(arguments["rate"]?.numberValue ?? 0.5)
        let speechDelegate = SpeechCompletionDelegate()
        guard let playback = await SpeechPlayback(completion: speechDelegate, language: language) else {
            return .error("No speech voice is available for language: \(language).")
        }
        try await speechDelegate.wait(start: {
            Task { @MainActor in
                playback.start(text: spokenText, rate: rate)
            }
        }, stop: {
            Task { @MainActor in playback.stop() }
        })
        try Task.checkCancellation()

        return .json(.object([
            "success": .bool(true),
            "text_length": .number(Double(spokenText.count)),
            "repeat_count": .number(Double(repetitions)),
            "language": .string(playback.voiceLanguage),
            "message": .string("Finished speaking text (\(spokenText.count) chars)")
        ]))
        #else
        return .error("Text-to-speech is not available on this platform.")
        #endif
    }

    #if canImport(AVFoundation)
    static func speechLanguage(for text: String, requested: String?) -> String {
        if let tag = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty {
            return tag
        }
        if let language = NLLanguageRecognizer.dominantLanguage(for: text), language != .undetermined {
            return language.rawValue
        }
        return AVSpeechSynthesisVoice.currentLanguageCode()
    }
    #endif
}

#if canImport(AVFoundation)
/// Delegate that signals completion when speech finishes or is cancelled.
final class SpeechCompletionDelegate: NSObject, AVSpeechSynthesizerDelegate, AppAgentRuntimeOwned {
    /// `AVSpeechSynthesizerDelegate` 自带 Sendable 语义，合成器可以从任意队列回调，
    /// 所以 continuation 不能是裸 `var`：必须收进锁里，读-改-写在一个临界区内完成。
    private struct State: Sendable {
        var continuation: CheckedContinuation<Void, any Error>?
        var outcome: Result<Void, any Error>?
    }
    private let state = Locked(wrappedValue: State())

    var isFinished: Bool { state.wrappedValue.outcome != nil }

    func wait(start: @escaping @Sendable () -> Void, stop: @escaping @Sendable () -> Void) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                if attach(continuation) { start() }
            }
        } onCancel: {
            self.cancel()
            stop()
        }
    }

    /// 挂上本次朗读的 continuation（`speak` 之前调用，保证回调一定能取到）。
    private func attach(_ continuation: CheckedContinuation<Void, any Error>) -> Bool {
        let outcome = state.mutate { value -> Result<Void, any Error>? in
            if let outcome = value.outcome { return outcome }
            value.continuation = continuation
            return nil
        }
        if let outcome { continuation.resume(with: outcome); return false }
        return true
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didStart utterance: AVSpeechUtterance) {
        Logger.info("TextToSpeech", "Playback started")
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        Logger.info("TextToSpeech", "Playback finished")
        finish()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didCancel utterance: AVSpeechUtterance) {
        Logger.info("TextToSpeech", "Playback cancelled")
        cancel()
    }

    /// `didFinish` / `didCancel` 都可能到；原子取出保证只 resume 一次（double resume 直接 crash）。
    /// 分成「读 → 判空 → 清空」三步就不是原子的，两条回调撞在一起会各拿到同一个 continuation。
    func finish() { complete(.success(())) }
    func cancel() { complete(.failure(CancellationError())) }

    private func complete(_ outcome: Result<Void, any Error>) {
        let continuation = state.mutate { value -> CheckedContinuation<Void, any Error>? in
            guard value.outcome == nil else { return nil }
            value.outcome = outcome
            let pending = value.continuation
            value.continuation = nil
            return pending
        }
        continuation?.resume(with: outcome)
    }
}

/// AVFoundation objects stay on the main actor; cancellation resumes the waiter immediately.
@MainActor
private final class SpeechPlayback {
    private let completion: SpeechCompletionDelegate
    private var synthesizer: AVSpeechSynthesizer?

    private let voice: AVSpeechSynthesisVoice
    let voiceLanguage: String

    init?(completion: SpeechCompletionDelegate, language: String) {
        guard let voice = AVSpeechSynthesisVoice(language: language) else {
            return nil
        }
        self.voice = voice
        self.voiceLanguage = voice.language
        self.completion = completion
    }

    func start(text: String, rate: Float) {
        guard !completion.isFinished else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = max(0, min(1, rate)) * AVSpeechUtteranceMaximumSpeechRate
        guard !completion.isFinished else { return }
        let synthesizer = AVSpeechSynthesizer()
        #if os(iOS)
        // Voice input can leave the host session in record-only mode.
        // Let iOS route speech without reconfiguring the host's audio session.
        synthesizer.usesApplicationAudioSession = false
        #endif
        self.synthesizer = synthesizer
        synthesizer.delegate = completion
        guard !completion.isFinished else { stop(); return }
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer?.stopSpeaking(at: .immediate)
        synthesizer = nil
    }
}
#endif
