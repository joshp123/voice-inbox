import AppIntents
import SwiftUI
import WidgetKit

@main
struct VoiceInboxControlBundle: WidgetBundle {
    var body: some Widget {
        VoiceInboxControl()
    }
}

struct VoiceInboxControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: VoiceInboxControlKind.toggleRecording) {
            ControlWidgetButton(action: ToggleVoiceInboxRecordingIntent()) {
                Label("Voice Inbox", systemImage: "waveform")
            }
        }
        .displayName("Voice Inbox")
        .description("Start or stop a voice note.")
    }
}
