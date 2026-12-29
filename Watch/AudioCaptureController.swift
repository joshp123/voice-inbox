import AVFAudio
import Observation
import OSLog
import WatchKit
import WidgetKit

@MainActor @Observable
final class AudioCaptureController: NSObject, AVAudioRecorderDelegate {
    static let shared = AudioCaptureController()
    let store = ClipStore()
    let delivery = PhoneDelivery.shared
    private let session = AVAudioSession.sharedInstance()
    private let log = Logger(subsystem: "watch.voice.inbox", category: "Recorder")

    struct Recording {
        let id: UUID
        let recorder: AVAudioRecorder
        let started: Date
    }

    private(set) var recording: Recording?
    private(set) var busy = false
    private(set) var level = 0.0
    private(set) var message: String?
    var installed = true
    var needsUnlock = false
    private var active = false
    private var dimmed = false
    private var stopped = Date.distantPast
    private var meter: Task<Void, Never>?
    private var clear: Task<Void, Never>?

    private override init() {
        super.init()
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ reason: String, when matches: @escaping (Notification) -> Bool = { _ in true }) {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard matches(notification) else { return }
                MainActor.assumeIsolated { self?.finish(interruption: reason) }
            }
        }
        if #available(watchOS 27, *) {
            observe(AVAudioSession.didBecomeInactiveNotification, "Audio interrupted") { note in
                let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                return context == nil || context?.source == .system
            }
        } else {
            observe(AVAudioSession.interruptionNotification, "Audio interrupted") { note in
                note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
            }
        }
        observe(AVAudioSession.mediaServicesWereLostNotification, "Audio service lost")
        observe(AVAudioSession.mediaServicesWereResetNotification, "Audio service reset")
        Task { delivery.activate() }
    }

    func display(active: Bool, dimmed: Bool) {
        if active && !self.active { delivery.activate() }
        self.active = active
        self.dimmed = dimmed
        meter?.cancel()
        level = 0
        guard active, !dimmed, let recorder = recording?.recorder else { return }
        meter = Task {
            while !Task.isCancelled && recorder.isRecording {
                recorder.updateMeters()
                level = min(1, max(0, Double(recorder.averagePower(forChannel: 0) + 55) / 50))
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    func toggle() async throws {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if recording != nil { finish(); return }

        let id = UUID()
        let url = store.stagingRecordingURL(for: id)
        guard await AVAudioApplication.requestRecordPermission() else {
            show("Allow mic in Settings", .failure)
            throw CocoaError(.userCancelled)
        }
        do {
            try session.setCategory(.record)
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true)
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ])
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            guard recorder.record() else { throw CocoaError(.fileWriteUnknown) }
            recording = Recording(id: id, recorder: recorder, started: Date())
            log.info("Started recording \(id.uuidString.prefix(8))")
            show(nil, .start)
            changed()
        } catch {
            log.error("Recorder start failed: \(error)")
            try? session.setActive(false)
            try? FileManager.default.removeItem(at: url)
            show("Couldn’t start mic", .failure)
            throw error
        }
    }

    private func changed() {
        display(active: active, dimmed: dimmed)
        ControlCenter.shared.reloadControls(ofKind: VoiceInboxControlKind.toggleRecording)
    }

    func finish(cancel: Bool = false, interruption: String? = nil) {
        guard let current = recording else { return }
        recording = nil
        let recorder = current.recorder
        let reason = interruption ?? (recorder.isRecording ? nil : "Recording stopped early")
        recorder.delegate = nil
        recorder.stop()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        changed()
        if cancel {
            do { try FileManager.default.removeItem(at: recorder.url); show("Cancelled", .click) }
            catch { show("Couldn’t discard", .failure) }
            return
        }
        guard case let .valid(bytes, seconds) = store.validateAudioFile(at: recorder.url) else {
            show("Empty recording", .failure)
            return
        }
        do {
            let clip = try store.save(current.id, recorder.url, current.started, seconds, bytes, reason)
            if let reason {
                log.warning("Interrupted \(clip.shortIdentifier): \(reason)")
                show("Draft saved", .failure)
            } else {
                log.info("Queued \(clip.shortIdentifier), \(seconds)s, \(bytes) bytes")
                stopped = Date()
                show("Queued for phone", .stop)
                delivery.send(clip)
            }
        } catch {
            log.error("Saving audio failed: \(error)")
            show("Couldn’t save note", .failure)
        }
    }

    func sendDraft(_ clip: VoiceClipRecord) {
        guard clip.status == .interruptedDraft else { return }
        do {
            let queued = try store.save(clip.id, store.draftFileURL(for: clip.id), clip.createdAt,
                                        clip.durationSeconds, clip.fileSizeBytes, nil)
            show("Queued for phone", .click)
            delivery.send(queued)
        } catch { show("Couldn’t send draft", .failure) }
    }

    func received(_ status: VoiceClipStatus) {
        guard recording == nil else { return }
        if status == .acceptedByRelay { show("Sent to inbox", nil) }
        else { show("Saved on phone", active || stopped.timeIntervalSinceNow > -10 ? .success : nil) }
    }

    private func show(_ text: String?, _ haptic: WKHapticType?) {
        if let haptic { WKInterfaceDevice.current().play(haptic) }
        clear?.cancel()
        message = text
        guard text != nil else { return }
        clear = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { message = nil }
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            if recording?.recorder === recorder { finish(interruption: flag ? "Ended by system" : "Recording failed") }
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in
            if recording?.recorder === recorder { finish(interruption: error?.localizedDescription ?? "Encoding failed") }
        }
    }
}
