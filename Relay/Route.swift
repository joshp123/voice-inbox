import Foundation

// One authenticated mobile dispatch, with a native context attachment.
// The caller supplies the credential via stdin and never delegates approvals.
@main struct Route {
    struct Job: Decodable {
        let token, thread: String
        var id, text, context, run: String?
    }
    struct Ticket: Decodable { let ticket: String }
    enum Failure: Error { case invalid, rejected }

    static func main() async {
        do {
            let job = try JSONDecoder().decode(Job.self, from: FileHandle.standardInput.readDataToEndOfFile())
            let command = try command(for: job, settle: CommandLine.arguments.dropFirst().first == "settle")
            try await send(command, token: job.token)
        } catch {
            // Never print the websocket URL (ticket), request body or transcript.
            let code = error as? Failure
            let detail = code.map { String(describing: $0) } ?? String((error as NSError).code)
            fputs("T3 dispatch failed: \(detail)\n", stderr)
            exit(75)
        }
    }

    static func command(for job: Job, settle: Bool) throws -> [String: Any] {
        if settle {
            guard let run = job.run, !run.isEmpty else { throw Failure.invalid }
            return ["type": "thread.settle", "commandId": "cmd:" + UUID().uuidString,
                    "threadId": job.thread, "expectedLatestRunId": run]
        }
        guard let id = job.id, UUID(uuidString: id) != nil, let text = job.text, !text.isEmpty,
              let context = job.context else { throw Failure.invalid }
        let key = "voice-note-" + id
        let record: [String: Any] = [
            "version": 1, "kind": "terminal", "contextId": key, "label": "Watch",
            "terminalId": "watch-inbox", "terminalLabel": "Watch inbox · private routing context",
            "lineStart": 1, "lineEnd": context.components(separatedBy: "\n").count, "text": context
        ]
        return [
            "type": "message.dispatch", "commandId": "cmd:" + key, "messageId": "msg:" + key,
            "threadId": job.thread, "createdBy": "user", "creationSource": "mobile",
            "text": "[⌚ Watch](t3-context://v1/terminal/\(key)) " + text,
            "attachments": [], "context": ["version": 1, "records": [record]] as [String: Any],
            "dispatchMode": ["type": "queue_after_active"], "explicitQueue": true
        ]
    }

    static func send(_ command: [String: Any], token: String) async throws {
        var auth = URLRequest(url: URL(string: "http://127.0.0.1:3773/api/auth/websocket-ticket/rpc")!)
        auth.httpMethod = "POST"
        auth.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (body, response) = try await URLSession.shared.data(for: auth)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.rejected }
        let ticket = try JSONDecoder().decode(Ticket.self, from: body)
        var url = URLComponents(string: "ws://127.0.0.1:3773/ws")!
        url.queryItems = [URLQueryItem(name: "wsTicket", value: ticket.ticket),
                          URLQueryItem(name: "orchestrationProtocol", value: "2"),
                          URLQueryItem(name: "clientSurface", value: "mobile"),
                          URLQueryItem(name: "clientDeviceType", value: "phone"),
                          URLQueryItem(name: "clientOs", value: "iOS")]
        let socket = URLSession.shared.webSocketTask(with: url.url!)
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }
        let request: [String: Any] = ["_tag": "Request", "id": "1", "tag": "orchestration.dispatchCommand",
                                      "payload": command, "headers": [Any]()]
        let data = try JSONSerialization.data(withJSONObject: request)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
        while true {
            let response: Data
            switch try await socket.receive() {
            case .data(let data): response = data
            case .string(let text): response = Data(text.utf8)
            @unknown default: throw Failure.invalid
            }
            guard let obj = try JSONSerialization.jsonObject(with: response) as? [String:Any] else { continue }
            if obj["_tag"] as? String == "Ping" {
                try await socket.send(.string(#"{"_tag":"Pong"}"#))
            } else if obj["_tag"] as? String == "Exit", obj["requestId"] as? String == "1" {
                guard let exit = obj["exit"] as? [String:Any], exit["_tag"] as? String == "Success"
                else { throw Failure.rejected }
                return
            }
        }
    }
}
