import Foundation

// Run on macOS with the same clip store and phone outbox compiled into the apps.
@main struct Delivery {
    @MainActor static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let watch = root.appending(path: "watch")
        let phone = Outbox(root: root.appending(path: "phone"))
        try FileManager.default.createDirectory(at: phone.root, withIntermediateDirectories: true)
        let id = UUID(), interrupted = UUID()
        let first = ClipStore(baseDirectoryURL: watch)
        let url = first.stagingRecordingURL(for: id)
        try bytes.write(to: url)
        guard case let .valid(size, seconds) = first.validateAudioFile(at: url) else { fatalError("invalid input") }
        try first.save(id, url, Date(), seconds, size, nil)
        // The app can die after the file move but before persisting its manifest.
        let orphan = UUID()
        try bytes.write(to: first.queuedFileURL(for: orphan))
        try bytes.write(to: first.stagingRecordingURL(for: interrupted))
        let recovered = ClipStore(baseDirectoryURL: watch)
        precondition(Set(recovered.pending.map(\.id)) == [id, orphan])
        let recoveredBytes = try Data(contentsOf: recovered.queuedFileURL(for: orphan))
        precondition(recoveredBytes == bytes)
        recovered.markAcknowledged(id: orphan, status: .acceptedByRelay)
        precondition(recovered.clips.first { $0.id == interrupted }?.status == .interruptedDraft)
        recovered.update(id, .awaitingReceipt, at: Date(timeIntervalSinceNow: -90))
        let retry = ClipStore(baseDirectoryURL: watch)
        precondition(retry.pending.map(\.id) == [id])
        retry.update(id, .pendingDelivery)
        let data = try Data(contentsOf: retry.queuedFileURL(for: id))
        let fast = Note(message: Data(id.uuidString.utf8) + data)!
        try phone.receive(fast)
        try phone.receive(Note(id.uuidString, data)!)
        let saved = try phone.pending()
        precondition(saved == [id])
        precondition(Note(message: data) == nil)
        do {
            try phone.receive(Note(id.uuidString, data + Data([1]))!)
            fatalError("conflicting retry replaced the note")
        } catch CocoaError.fileWriteFileExists {}
        retry.markAcknowledged(id: id, status: .acceptedByRelay)
        retry.markAcknowledged(id: id, status: .savedOnPhone)
        retry.update(id, .pendingDelivery, error: "late failure")
        // Simulate upgrading a queue with a completed note and an unsent draft.
        let manifest = watch.appending(path: "manifest.json")
        let old = try String(contentsOf: manifest, encoding: .utf8)
            .replacingOccurrences(of: "acceptedByRelay", with: "acceptedByMini")
        precondition(old.contains("acceptedByMini"))
        try old.write(to: manifest, atomically: true, encoding: .utf8)
        let final = ClipStore(baseDirectoryURL: watch)
        precondition(final.clips.first { $0.id == id }?.status == .acceptedByRelay)
        precondition(!FileManager.default.fileExists(atPath: final.queuedFileURL(for: id).path))
        precondition(FileManager.default.fileExists(atPath: final.draftFileURL(for: interrupted).path))
        let received = try Data(contentsOf: phone.path(id))
        precondition(received == bytes)
        precondition(UploadResult(202) == .accepted && UploadResult(200) == .accepted)
        precondition([nil, 401, 502, 503].allSatisfy { UploadResult($0) == .retry })
        precondition([409, 422].allSatisfy { UploadResult($0) == .rejected })
        try phone.hold(id)
        let remaining = try phone.pending()
        let held = try Data(contentsOf: phone.path(id).appendingPathExtension("held"))
        precondition(remaining.isEmpty && held == bytes)
        print("Recovered draft, lost receipt, duplicate transport, conflict and late receipts passed")
    }
}
