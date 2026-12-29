import SwiftUI

@main
struct WatchInboxApp: App {
    private let captureController = AudioCaptureController.shared

    var body: some Scene {
        WindowGroup {
            InboxRootView(controller: captureController)
        }
        .backgroundTask(.watchConnectivity) {
            await PhoneDelivery.shared.drain()
        }
    }
}
