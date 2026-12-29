import AppIntents
import Foundation

enum VoiceInboxControlKind {
    static let toggleRecording = "voice.inbox.toggle-recording"
}

enum InboxDestination: String, AppEnum {
    case recorder
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Voice Inbox")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.recorder: "Recorder"]
}

// The app owns the audio session. The control extension only publishes the action.
struct ToggleVoiceInboxRecordingIntent: OpenIntent {
    static let title: LocalizedStringResource = "Voice Inbox"
    static let description = IntentDescription("Start or stop recording a voice note for your inbox.")
    @Parameter(title: "Destination") var target: InboxDestination
    init() { target = .recorder }

    @available(watchOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        try await AudioCaptureController.shared.toggle()
        #endif
        return .result()
    }
}
