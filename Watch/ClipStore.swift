import AVFAudio
import Foundation
import Observation
import OSLog

enum VoiceClipStatus: String, Codable, Equatable, Sendable {
    case pendingDelivery
    case awaitingReceipt
    case savedOnPhone
    case acceptedByRelay
    case interruptedDraft

    // One unknown status would otherwise discard the whole history on upgrade.
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        if value == "acceptedByMini" {
            self = .acceptedByRelay
        } else if let status = Self(rawValue: value) {
            self = status
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                   debugDescription: "Unknown clip status"))
        }
    }

    var isDeliveredToPhone: Bool {
        self == .savedOnPhone || self == .acceptedByRelay
    }

    var needsPhoneDelivery: Bool {
        self == .pendingDelivery || self == .awaitingReceipt
    }
}

struct VoiceClipRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let createdAt: Date
    let durationSeconds: TimeInterval
    var status: VoiceClipStatus
    var fileSizeBytes: Int
    var lastAttemptAt: Date?
    var lastStatusUpdateAt: Date
    var lastErrorMessage: String?
    var interruptionReason: String?

    var shortIdentifier: String {
        String(id.uuidString.prefix(8))
    }
}

enum VoiceClipValidationResult: Equatable {
    case valid(fileSizeBytes: Int, durationSeconds: TimeInterval)
    case empty
}

@MainActor @Observable
final class ClipStore {
    private let log = Logger(subsystem: "watch.voice.inbox", category: "ClipStore")
    private let files = FileManager.default
    private let root: URL
    private var manifest: URL { root.appending(path: "manifest.json") }
    private(set) var clips: [VoiceClipRecord] = []

    init(baseDirectoryURL: URL = URL.documentsDirectory.appending(path: "VoiceInbox")) {
        root = baseDirectoryURL
        do {
            for name in ["Recording", "Drafts", "Queue"] {
                try files.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true)
            }
            if files.fileExists(atPath: manifest.path) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                clips = try decoder.decode([VoiceClipRecord].self, from: Data(contentsOf: manifest))
            }
        } catch { log.error("Loading queue: \(error)") }
        recover()
    }

    private func persist() {
        clips.sort { $0.createdAt > $1.createdAt }
        var sent = 0
        clips.removeAll {
            guard $0.status.isDeliveredToPhone else { return false }
            sent += 1
            return sent > 20
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do { try encoder.encode(clips).write(to: manifest, options: .atomic) }
        catch { log.error("Saving queue: \(error)") }
    }

    func stagingRecordingURL(for id: UUID) -> URL { root.appending(path: "Recording/\(id).m4a") }
    func queuedFileURL(for id: UUID) -> URL { root.appending(path: "Queue/\(id).m4a") }
    func draftFileURL(for id: UUID) -> URL { root.appending(path: "Drafts/\(id).m4a") }

    func audioFileURL(for clip: VoiceClipRecord) -> URL? {
        guard !clip.status.isDeliveredToPhone else { return nil }
        let url = clip.status == .interruptedDraft ? draftFileURL(for: clip.id) : queuedFileURL(for: clip.id)
        return files.fileExists(atPath: url.path) ? url : nil
    }

    func validateAudioFile(at url: URL) -> VoiceClipValidationResult {
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let audio = try AVAudioFile(forReading: url)
            guard size > 0, audio.length > 0, audio.processingFormat.sampleRate > 0 else { return .empty }
            return .valid(fileSizeBytes: size, durationSeconds: Double(audio.length) / audio.processingFormat.sampleRate)
        } catch {
            log.error("Checking audio: \(error)")
            return .empty
        }
    }

    // Only an explicit send moves a recording to Queue. File location survives
    // a crash between that move and the manifest write.
    private func recover() {
        for folder in ["Recording", "Drafts", "Queue"] {
            let urls: [URL]
            do {
                urls = try files.contentsOfDirectory(at: root.appending(path: folder),
                                                     includingPropertiesForKeys: [.creationDateKey])
            } catch { log.error("Reading \(folder): \(error)"); continue }
            for url in urls where url.pathExtension == "m4a" {
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
                if let clip = clips.first(where: { $0.id == id }) {
                    if clip.status.isDeliveredToPhone { try? files.removeItem(at: url); continue }
                    if folder == "Queue" && clip.status.needsPhoneDelivery { continue }
                    if folder == "Drafts" && clip.status == .interruptedDraft { continue }
                }
                let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                guard case let .valid(size, seconds) = validateAudioFile(at: url) else {
                    if (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0 {
                        try? files.removeItem(at: url)
                    }
                    continue
                }
                let reason = folder == "Queue" ? nil : "Recording ended unexpectedly"
                // Directory listings can use a different spelling of the app container
                // than documentsDirectory. Never move a queued file onto itself.
                do {
                    if folder == "Recording" { try files.moveItem(at: url, to: draftFileURL(for: id)) }
                    remember(id, date, seconds, size, reason)
                } catch { log.error("Recovering \(id): \(error)") }
            }
        }
        clips.removeAll { clip in
            guard !clip.status.isDeliveredToPhone else { return false }
            let folder = clip.status == .interruptedDraft ? "Drafts" : "Queue"
            return !FileManager.default.fileExists(atPath: root.appending(path: "\(folder)/\(clip.id).m4a").path)
        }
        persist()
    }

    @discardableResult
    func save(_ id: UUID, _ url: URL, _ date: Date, _ seconds: Double, _ size: Int,
              _ interruption: String?) throws -> VoiceClipRecord {
        let target = interruption == nil ? queuedFileURL(for: id) : draftFileURL(for: id)
        try files.moveItem(at: url, to: target)
        let clip = remember(id, date, seconds, size, interruption)
        persist()
        return clip
    }

    @discardableResult
    private func remember(_ id: UUID, _ date: Date, _ seconds: Double, _ size: Int,
                          _ interruption: String?) -> VoiceClipRecord {
        let clip = VoiceClipRecord(id: id, createdAt: date, durationSeconds: seconds,
                                   status: interruption == nil ? .pendingDelivery : .interruptedDraft,
                                   fileSizeBytes: size, lastStatusUpdateAt: Date(), interruptionReason: interruption)
        clips.removeAll { $0.id == id }
        clips.append(clip)
        return clip
    }

    func discardDraft(id: UUID) {
        guard clips.contains(where: { $0.id == id && $0.status == .interruptedDraft }) else { return }
        do { try files.removeItem(at: draftFileURL(for: id)) }
        catch { log.error("Removing draft: \(error)"); return }
        clips.removeAll { $0.id == id }
        persist()
    }

    func update(_ id: UUID, _ status: VoiceClipStatus, error: String? = nil, at date: Date = Date()) {
        guard let i = clips.firstIndex(where: { $0.id == id && $0.status.needsPhoneDelivery }) else { return }
        clips[i].status = status
        clips[i].lastAttemptAt = date
        clips[i].lastStatusUpdateAt = date
        clips[i].lastErrorMessage = error
        persist()
    }

    @discardableResult
    func markAcknowledged(id: UUID, status: VoiceClipStatus) -> Bool {
        guard status.isDeliveredToPhone, let i = clips.firstIndex(where: { $0.id == id }),
              clips[i].status != .interruptedDraft, clips[i].status != .acceptedByRelay,
              clips[i].status != status else { return false }
        clips[i].status = status
        clips[i].lastStatusUpdateAt = Date()
        clips[i].lastErrorMessage = nil
        persist()
        try? files.removeItem(at: queuedFileURL(for: id))
        return true
    }

    func clearDeliveredHistory() {
        clips.removeAll { $0.status.isDeliveredToPhone }
        persist()
    }

    var pending: [VoiceClipRecord] {
        clips.reversed().filter {
            $0.status == .pendingDelivery ||
            ($0.status == .awaitingReceipt && ($0.lastAttemptAt ?? $0.lastStatusUpdateAt).timeIntervalSinceNow < -45)
        }
    }
}
