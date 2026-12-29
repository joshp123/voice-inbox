import Foundation

extension Pairing {
    func upload(_ id: UUID) -> URLRequest {
        var request = request("note/" + id.uuidString.lowercased())
        request.httpMethod = "POST"
        request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        return request
    }

    func request(_ path: String) -> URLRequest {
        var request = URLRequest(url: url.appending(path: path))
        request.timeoutInterval = 10
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        return request
    }
}

enum UploadResult {
    case accepted, rejected, retry

    init(_ code: Int?) {
        switch code {
        case 200, 202: self = .accepted
        case 400, 409, 413, 422: self = .rejected
        default: self = .retry
        }
    }
}

struct Note {
    let id: UUID
    let audio: Data

    init?(_ id: String?, _ audio: Data) {
        guard let id, let uuid = UUID(uuidString: id), (16...16_777_216).contains(audio.count),
              audio.dropFirst(4).prefix(4) == Data("ftyp".utf8) else { return nil }
        self.id = uuid
        self.audio = audio
    }

    init?(message: Data) {
        self.init(String(data: message.prefix(36), encoding: .ascii), Data(message.dropFirst(36)))
    }
}

// Access exclusively on the courier's serial queue.
struct Outbox {
    var root: URL
    private let files = FileManager.default
    func path(_ id: UUID) -> URL { root.appending(path: id.uuidString + ".m4a") }
    func pending() throws -> [UUID] {
        try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "m4a" }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
    }
    func heldCount() throws -> Int {
        try files.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".m4a.held") }.count
    }
    func hold(_ id: UUID) throws {
        try files.moveItem(at: path(id), to: path(id).appendingPathExtension("held"))
    }

    func receive(_ note: Note) throws {
        let file = path(note.id)
        if files.fileExists(atPath: file.path) {
            guard try Data(contentsOf: file) == note.audio else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        try note.audio.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
