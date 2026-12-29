import SwiftUI
import WatchKit

struct InboxRootView: View {
    let controller: AudioCaptureController
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.scenePhase) private var phase
    @State private var history = false
    private var recording: Bool { controller.recording != nil }
    private var clips: [VoiceClipRecord] { controller.store.clips }

    var body: some View {
        VStack(spacing: 8) {
            Group {
                if let current = controller.recording {
                    Text(current.started, style: .timer).monospacedDigit().foregroundStyle(.red)
                } else if let message = controller.message {
                    Text(message)
                } else if !controller.installed {
                    Text("Install iPhone app").foregroundStyle(.orange)
                } else if controller.needsUnlock {
                    Text("Unlock iPhone once").foregroundStyle(.orange)
                } else {
                    Text("Voice Inbox").foregroundStyle(.secondary)
                }
            }
            .font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75).frame(minHeight: 24)

            Button { Task { try? await controller.toggle() } } label: {
                ZStack {
                    if recording {
                        Circle().stroke(.red.opacity(0.35), lineWidth: 4)
                            .scaleEffect(1 + controller.level * 0.18)
                            .animation(.easeOut(duration: 0.12), value: controller.level)
                    }
                    Circle().fill(.red)
                    Image(systemName: recording ? "stop.fill" : "mic.fill")
                        .font(.system(size: recording ? 28 : 34, weight: .semibold)).foregroundStyle(.white)
                }
                .frame(width: 96, height: 96)
            }
            .buttonStyle(.plain)
            .disabled(controller.busy)
            .handGestureShortcut(.primaryAction)
            .accessibilityLabel(recording ? "Stop recording" : "Start recording")

            footer.controlSize(.mini).frame(minHeight: 28)
        }
        .scenePadding(.horizontal)
        .onChange(of: phase, initial: true) { controller.display(active: phase == .active, dimmed: dimmed) }
        .onChange(of: dimmed) { controller.display(active: phase == .active, dimmed: dimmed) }
        .sheet(isPresented: $history) {
            NavigationStack {
                List {
                    if clips.isEmpty { Text("No recordings yet.") }
                    ForEach(clips) { clip in row(clip) }
                    if clips.contains(where: \.status.isDeliveredToPhone) {
                        Button("Clear Sent", role: .destructive) { controller.store.clearDeliveredHistory() }
                    }
                }
                .navigationTitle("History")
            }
        }
    }

    @ViewBuilder private var footer: some View {
        let drafts = clips.filter { $0.status == .interruptedDraft }.count
        let pending = clips.filter(\.status.needsPhoneDelivery).count
        if recording {
            Button("Cancel", role: .destructive) { controller.finish(cancel: true) }
        } else if drafts > 0 {
            Button(drafts == 1 ? "1 draft" : "\(drafts) drafts") { history = true }.tint(.orange)
        } else if pending > 0 {
            Button("\(pending) pending") { history = true }.tint(.yellow)
        } else if !clips.isEmpty {
            Button("History") { history = true }.buttonStyle(.plain).foregroundStyle(.secondary)
        } else {
            Color.clear.frame(height: 24)
        }
    }

    private func row(_ clip: VoiceClipRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(clip.createdAt, format: .dateTime.hour().minute().second())
                Spacer()
                Text(Duration.seconds(clip.durationSeconds), format: .time(pattern: .minuteSecond(padMinuteToLength: 1)))
            }.monospacedDigit()
            switch clip.status {
            case .pendingDelivery, .awaitingReceipt:
                Text(clip.status == .pendingDelivery ? "Pending transfer" : "Awaiting receipt").foregroundStyle(.yellow)
                if let error = clip.lastErrorMessage { Text(error).foregroundStyle(.red) }
                Button("Retry") { controller.delivery.retry(clip) }
            case .interruptedDraft:
                Text(clip.interruptionReason ?? "Draft").foregroundStyle(.orange)
                HStack {
                    Button("Discard", role: .destructive) {
                        controller.store.discardDraft(id: clip.id)
                        WKInterfaceDevice.current().play(.click)
                    }
                    Button("Send") { controller.sendDraft(clip) }.buttonStyle(.borderedProminent)
                }
            case .savedOnPhone: Label("Saved on phone", systemImage: "iphone").foregroundStyle(.green)
            case .acceptedByRelay: Label("Accepted by inbox", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }.font(.caption2).buttonStyle(.bordered).controlSize(.mini)
    }
}
