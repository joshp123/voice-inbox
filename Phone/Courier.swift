import UIKit
import WatchConnectivity

final class Courier: NSObject, WCSessionDelegate, URLSessionTaskDelegate, ObservableObject, @unchecked Sendable {
    static let shared = Courier()
    @Published private(set) var waiting = 0
    @Published private(set) var held = 0
    @Published private(set) var status = "Connecting"
    @Published private(set) var lastReceived = UserDefaults.standard.object(forKey: "lastAccepted") as? Date
    @Published private(set) var configured = false
    @Published private(set) var paired = false

    private let queue = DispatchQueue(label: "dev.voiceinbox.delivery")
    private var outbox = Outbox(root: URL.applicationSupportDirectory.appending(path: "Pending"))
    private var fast = Set<UUID>()
    private var scheduled = Set<UUID>()
    private var receipts = UserDefaults.standard.dictionary(forKey: "receipts") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(receipts, forKey: "receipts") }
    }
    private var backgroundCompletion: (() -> Void)?
    private let immediate = URLSession(configuration: .ephemeral)
    private lazy var background: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "voice.inbox.upload")
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func start() {
        queue.sync {
            do {
                try FileManager.default.createDirectory(at: outbox.root, withIntermediateDirectories: true,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                var resource = URLResourceValues()
                resource.isExcludedFromBackup = true
                try outbox.root.setResourceValues(resource)
            } catch { update("Storage unavailable") }
            background.getAllTasks { tasks in
                self.queue.async {
                    for task in tasks {
                        if let id = Self.identifier(task) { self.scheduled.insert(id) }
                    }
                    self.flush()
                }
            }
        }
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    func retry() {
        queue.async {
            self.flush(manual: true)
            let item = try? Pairing.read()
            DispatchQueue.main.async { self.configured = item != nil }
            guard let pair = item else { self.update("Waiting for iCloud Keychain"); return }
            self.immediate.dataTask(with: pair.request("ready")) { _, response, _ in
                let code = (response as? HTTPURLResponse)?.statusCode
                self.queue.async {
                    guard self.fast.isEmpty else { return }
                    switch code {
                    case 204: self.update("Connected")
                    case 401: self.update("Pairing key rejected")
                    default: self.update("Check Tailscale")
                    }
                }
            }.resume()
        }
    }

    private func update(_ message: String? = nil, accepted: Bool = false) {
        let count = try? outbox.pending().count
        let held = try? outbox.heldCount()
        DispatchQueue.main.async {
            if let count { self.waiting = count }
            if let held { self.held = held }
            if let message { self.status = message }
            if accepted {
                self.lastReceived = Date()
                UserDefaults.standard.set(self.lastReceived, forKey: "lastAccepted")
            }
        }
    }

    private func acknowledge(_ id: UUID, _ state: String) {
        receipts[id.uuidString] = state
        sendReceipts()
    }

    private func sendReceipts() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        for (key, value) in receipts {
            WCSession.default.transferUserInfo(["id": key, "status": value])
        }
        receipts.removeAll()
    }

    private func accept(_ note: Note?) -> Bool {
        guard let note else { return false }
        do { try outbox.receive(note) } catch { update("Couldn’t save note"); return false }
        acknowledge(note.id, "saved")
        send(note.id)
        return true
    }

    private func flush(manual: Bool = false) {
        guard let ids = try? outbox.pending() else { update("Storage unavailable"); return }
        for id in ids where manual || !scheduled.contains(id) { send(id) }
        update()
    }

    private func send(_ id: UUID) {
        guard let pair = try? Pairing.read() else { update("Waiting for iCloud Keychain"); return }
        guard fast.insert(id).inserted else { return }
        update("Sending")
        let file = outbox.path(id)
        let upload = pair.upload(id)
        DispatchQueue.main.async {
            let lease = UploadLease()
            lease.begin {
                self.queue.async { self.deferUpload(id) }
            }
            self.immediate.uploadTask(with: upload, fromFile: file) { _, response, error in
                self.queue.async {
                    self.fast.remove(id)
                    self.finish(id, code: error == nil ? (response as? HTTPURLResponse)?.statusCode : nil)
                    DispatchQueue.main.async { lease.end() }
                }
            }.resume()
        }
    }

    private static func identifier(_ task: URLSessionTask) -> UUID? {
        task.originalRequest?.url.flatMap { UUID(uuidString: $0.lastPathComponent) }
    }

    private func finish(_ id: UUID, code: Int?, attempt: Int = 0) {
        guard FileManager.default.fileExists(atPath: outbox.path(id).path) else { return }
        switch UploadResult(code) {
        case .accepted: complete(id)
        case .rejected:
            do {
                try outbox.hold(id)
                update("Note held on phone")
            } catch { update("Storage unavailable") }
        case .retry:
            deferUpload(id, attempt: attempt, needsKey: code == 401)
        }
    }

    private func deferUpload(_ id: UUID, attempt: Int = 0, needsKey: Bool = false) {
        guard FileManager.default.fileExists(atPath: outbox.path(id).path),
              !scheduled.contains(id) else { return }
        guard let pair = try? Pairing.read() else { update("Waiting for iCloud Keychain"); return }
        update(needsKey ? "Pairing key rejected" : "Queued for delivery")
        scheduled.insert(id)
        let task = background.uploadTask(with: pair.upload(id), fromFile: outbox.path(id))
        task.taskDescription = String(attempt)
        if attempt > 0 {
            task.earliestBeginDate = Date(timeIntervalSinceNow: min(3600, 15 * pow(2, Double(min(attempt, 8)))))
        }
        task.resume()
    }

    private func complete(_ id: UUID) {
        acknowledge(id, "accepted")
        try? FileManager.default.removeItem(at: outbox.path(id))
        update("Connected", accepted: true)
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        guard state == .activated else { return }
        sessionWatchStateDidChange(session)
        queue.async {
            self.sendReceipts()
            self.flush()
        }
    }
    func sessionWatchStateDidChange(_ session: WCSession) {
        let installed = session.isPaired && session.isWatchAppInstalled
        DispatchQueue.main.async { self.paired = installed }
    }
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func session(_ session: WCSession, didReceiveMessageData data: Data, replyHandler: @escaping (Data) -> Void) {
        let ok = queue.sync { accept(Note(message: data)) }
        replyHandler(Data((ok ? "saved" : "retry").utf8))
    }
    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // The system reclaims fileURL when this delegate returns.
        guard let data = try? Data(contentsOf: file.fileURL) else { return }
        queue.sync { _ = accept(Note(file.metadata?["id"] as? String, data)) }
    }
    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        queue.async { self.flush() }
        replyHandler(["awake": true])
    }
    func handleEvents(_ done: @escaping () -> Void) {
        queue.sync {
            backgroundCompletion = done
            _ = background
        }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        queue.async {
            let done = self.backgroundCompletion
            self.backgroundCompletion = nil
            DispatchQueue.main.async { done?() }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = Self.identifier(task) else { return }
        queue.async {
            self.scheduled.remove(id)
            let code = error == nil ? (task.response as? HTTPURLResponse)?.statusCode : nil
            self.finish(id, code: code, attempt: (Int(task.taskDescription ?? "") ?? 0) + 1)
        }
    }
}

@MainActor private final class UploadLease {
    var id = UIBackgroundTaskIdentifier.invalid
    func begin(expired: @escaping () -> Void) {
        id = UIApplication.shared.beginBackgroundTask(withName: "Send voice note") {
            expired()
            self.end()
        }
    }
    func end() {
        if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid }
    }
}
