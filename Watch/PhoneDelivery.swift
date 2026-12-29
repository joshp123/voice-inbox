import Foundation
import OSLog
import WatchConnectivity

@MainActor
final class PhoneDelivery: NSObject, WCSessionDelegate {
    static let shared = PhoneDelivery()
    private let session = WCSession.default
    private let log = Logger(subsystem: "watch.voice.inbox", category: "Delivery")
    private var fallback: [UUID: Task<Void, Never>] = [:]
    private var receiptCheck: Task<Void, Never>?
    private var cancelled = Set<ObjectIdentifier>()
    private var store: ClipStore { AudioCaptureController.shared.store }

    func activate() {
        session.delegate = self
        if session.activationState == .notActivated { session.activate() }
        if session.activationState == .activated { flush() }
    }

    private func flush() {
        guard session.activationState == .activated else { return }
        let controller = AudioCaptureController.shared
        controller.needsUnlock = session.iOSDeviceNeedsUnlockAfterRebootForReachability
        controller.installed = session.isCompanionAppInstalled
        for clip in store.pending { send(clip) }
        checkReceipts()
    }

    func drain() async {
        activate()
        // The system can wake us just to deliver a receipt. Don't finish the
        // watchOS background task before the delegate has persisted it.
        for _ in 0..<80 {
            let ready = session.activationState == .activated && !session.hasContentPending
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            if ready && !session.hasContentPending { break }
        }
        flush()
    }

    private func transfers(_ id: UUID) -> [WCSessionFileTransfer] {
        session.outstandingFileTransfers.filter { $0.file.metadata?["id"] as? String == id.uuidString }
    }

    private func cancel(_ id: UUID) {
        fallback.removeValue(forKey: id)?.cancel()
        for transfer in transfers(id) {
            cancelled.insert(ObjectIdentifier(transfer))
            transfer.cancel()
        }
    }

    func retry(_ clip: VoiceClipRecord) {
        guard clip.status.needsPhoneDelivery else { return }
        cancel(clip.id)
        store.update(clip.id, .pendingDelivery)
        send(clip)
    }

    func send(_ clip: VoiceClipRecord) {
        let id = clip.id
        guard session.activationState == .activated, fallback[id] == nil, transfers(id).isEmpty,
              let url = store.audioFileURL(for: clip) else { return }
        store.update(id, .pendingDelivery)
        if !live(clip, url) { transfer(id) }
    }

    private func live(_ clip: VoiceClipRecord, _ url: URL) -> Bool {
        let id = clip.id
        guard session.isReachable, clip.fileSizeBytes <= 56_000,
              let audio = try? Data(contentsOf: url), audio.count <= 56_000 else { return false }
        let payload = Data(id.uuidString.utf8) + audio
        log.info("Sending \(clip.shortIdentifier) live, \(audio.count) bytes")
        fallback[id] = Task {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            transfer(id)
        }
        session.sendMessageData(payload) { data in
            Task { @MainActor in
                if data == Data("saved".utf8) { self.received(id, .savedOnPhone) }
                else { self.transfer(id) }
            }
        } errorHandler: { error in
            Task { @MainActor in
                self.log.info("Live send failed: \(error)")
                self.transfer(id)
            }
        }
        return true
    }

    private func wakePhone() {
        if session.isReachable {
            session.sendMessage(["wake": true], replyHandler: { _ in }, errorHandler: { _ in })
        }
    }

    private func transfer(_ id: UUID) {
        fallback.removeValue(forKey: id)?.cancel()
        guard session.activationState == .activated, transfers(id).isEmpty,
              let clip = store.clips.first(where: { $0.id == id && $0.status == .pendingDelivery }),
              let file = store.audioFileURL(for: clip) else { return }
        log.info("Queueing audio file \(clip.shortIdentifier)")
        wakePhone()
        session.transferFile(file, metadata: ["id": id.uuidString])
    }

    // A transfer can finish before the iPhone app wakes. Try the live channel
    // once more with the same ID while keeping the file until a real receipt.
    private func checkReceipts() {
        guard receiptCheck == nil, store.clips.contains(where: { $0.status == .awaitingReceipt }) else { return }
        receiptCheck = Task {
            try? await Task.sleep(for: .seconds(2))
            receiptCheck = nil
            guard session.activationState == .activated, session.isReachable else { return }
            for clip in store.clips where clip.status == .awaitingReceipt && fallback[clip.id] == nil {
                if let url = store.audioFileURL(for: clip), !live(clip, url) { wakePhone() }
            }
        }
    }

    private func received(_ id: UUID, _ status: VoiceClipStatus) {
        cancel(id)
        if store.markAcknowledged(id: id, status: status) {
            log.info("Receipt \(status.rawValue) for \(id.uuidString.prefix(8))")
            AudioCaptureController.shared.received(status)
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            if let error { self.log.error("Activation failed: \(error)") }
            self.flush()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.flush() }
    }

    nonisolated func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
        Task { @MainActor in self.flush() }
    }

    nonisolated func session(_ session: WCSession, didFinish transfer: WCSessionFileTransfer, error: Error?) {
        guard let raw = transfer.file.metadata?["id"] as? String, let id = UUID(uuidString: raw) else { return }
        Task { @MainActor in
            guard self.cancelled.remove(ObjectIdentifier(transfer)) == nil else { return }
            if let error {
                self.log.error("File transfer failed: \(error)")
                self.store.update(id, .pendingDelivery, error: error.localizedDescription)
            } else {
                self.log.info("File transferred, waiting for receipt")
                self.store.update(id, .awaitingReceipt)
                self.checkReceipts()
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo info: [String: Any]) {
        guard let raw = info["id"] as? String, let id = UUID(uuidString: raw),
              let status = info["status"] as? String, ["accepted", "saved"].contains(status) else { return }
        Task { @MainActor in self.received(id, status == "accepted" ? .acceptedByRelay : .savedOnPhone) }
    }
}
