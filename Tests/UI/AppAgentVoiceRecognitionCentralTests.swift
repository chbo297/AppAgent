#if canImport(UIKit)
import AVFoundation
import XCTest
@testable import AppAgent

/// 引擎选择的回退规则：选中的引擎没打包进来或没配好凭据时，语音输入必须仍然可用（回退系统识别）。
@MainActor
final class AppAgentVoiceRecognitionCentralTests: XCTestCase {

    private final class StubRecognizer: AppAgentVoiceRecognitionProviding {
        var preferredLocales: [Locale] = []
        var canPrewarmNow = false
        var isRecording = false

        func startRecording(locale: Locale?) -> AsyncStream<AppAgentVoiceRecognitionEvent> {
            AsyncStream { continuation in
                continuation.finish()
            }
        }

        func requestStopRecording(reason: AppAgentVoiceRecognitionEndReason) {
        }

        func requestFinishRecording(trailingCapture: TimeInterval, finalizationTimeout: TimeInterval) {
        }
    }

    func testSelectionFallsBackToSystemWhenEngineMissingOrUnconfigured() throws {
        let suiteName = "AppAgentVoiceRecognitionCentralTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        // 上次选了第三方引擎，但这次打包没打进来：按系统识别处理。
        defaults.set("custom-engine", forKey: AppAgentVoiceRecognitionCentral.selectionKey)
        let central = AppAgentVoiceRecognitionCentral(defaults: defaults)
        XCTAssertEqual(central.selectedEngineID, AppAgentVoiceRecognitionCentral.systemEngineID)

        var configured = false
        let stub = StubRecognizer()
        central.register(AppAgentVoiceRecognitionEngine(
            id: "custom-engine",
            displayName: "第三方引擎",
            summary: "",
            recognizer: stub,
            isConfigured: {
                configured
            }
        ))
        XCTAssertEqual(central.selectedEngineID, "custom-engine")
        // 选中但没配凭据：实际仍用系统识别。
        XCTAssertEqual(central.activeEngine.id, AppAgentVoiceRecognitionCentral.systemEngineID)

        configured = true
        XCTAssertTrue(central.activeRecognizer === stub)
    }
}

final class RecordingAudioSessionTests: XCTestCase {
    private final class Audio: VoiceAudioSession {
        var category = AVAudioSession.Category.playback
        var mode = AVAudioSession.Mode.spokenAudio
        var categoryOptions: AVAudioSession.CategoryOptions = [.mixWithOthers]
        var allowHapticsAndSystemSoundsDuringRecording = false
        var activations: [Bool] = []
        var failActivation = false

        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                         options: AVAudioSession.CategoryOptions) {
            self.category = category
            self.mode = mode
            categoryOptions = options
            if options.contains(.duckOthers) {
                categoryOptions.insert(.mixWithOthers)
            }
        }

        func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) {
            allowHapticsAndSystemSoundsDuringRecording = value
        }

        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
            activations.append(active)
            if active && failActivation {
                throw CocoaError(.userCancelled)
            }
        }
    }

    func testPlaybackSkipsPrewarmButExplicitRecordingRestoresHost() throws {
        for category in [AVAudioSession.Category.playback, .playAndRecord, .multiRoute] {
            XCTAssertFalse(RecordingAudioSession.canPrewarm(category: category))
        }
        XCTAssertTrue(RecordingAudioSession.canPrewarm(category: .soloAmbient))
        let audio = Audio()
        var recording = try RecordingAudioSession(audio)
        try recording.activate()
        XCTAssertEqual(audio.category, .record)
        try recording.restore()
        XCTAssertEqual(audio.activations, [true, false])
        XCTAssertEqual(audio.category, .playback)
        XCTAssertEqual(audio.mode, .spokenAudio)
        XCTAssertEqual(audio.categoryOptions, [.mixWithOthers])
        XCTAssertFalse(audio.allowHapticsAndSystemSoundsDuringRecording)
    }

    func testFailedActivationRestoresWithoutDeactivatingHost() throws {
        let audio = Audio()
        audio.failActivation = true
        var recording = try RecordingAudioSession(audio)
        XCTAssertThrowsError(try recording.activate())
        try recording.restore()
        XCTAssertEqual(audio.activations, [true])
        XCTAssertEqual(audio.category, .playback)
    }

    func testHostReconfigurationTakesPrecedence() throws {
        let audio = Audio()
        var recording = try RecordingAudioSession(audio)
        try recording.activate()
        audio.setCategory(.playAndRecord, mode: .voiceChat, options: [])
        try recording.restore()
        XCTAssertEqual(audio.activations, [true])
        XCTAssertEqual(audio.category, .playAndRecord)
        XCTAssertEqual(audio.mode, .voiceChat)
    }
}
#endif
