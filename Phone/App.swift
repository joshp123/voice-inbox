import SwiftUI

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Courier.shared.start()
        return true
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Courier.shared.handleEvents(completionHandler)
    }
}

@main struct InboxApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var phase
    @StateObject private var courier = Courier.shared
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    Section {
                        LabeledContent("Apple Watch", value: courier.paired ? "Installed" : "Waiting for app")
                        LabeledContent("Relay", value: courier.status)
                        LabeledContent("Queued on iPhone", value: String(courier.waiting))
                        if courier.held > 0 {
                            LabeledContent("Rejected · saved on phone", value: String(courier.held))
                        }
                        if let date = courier.lastReceived {
                            LabeledContent("Last delivery") { Text(date, style: .relative) }
                        }
                        Button("Check connection and retry") { courier.retry() }
                    }
                    Section("On your watch") {
                        Label("Open Voice Inbox and allow microphone access.", systemImage: "mic")
                        Label("In Settings, choose Voice Inbox for the Action button.", systemImage: "applewatch.side.right")
                        Label("Press once to record and again to send.", systemImage: "waveform")
                    }
                }
                .navigationTitle("Voice Inbox")
                .task(id: phase) {
                    guard phase == .active else { return }
                    courier.retry()
                    while !Task.isCancelled && !courier.configured {
                        try? await Task.sleep(for: .seconds(3))
                        if !Task.isCancelled { courier.retry() }
                    }
                }
            }
        }
    }
}
