import Foundation
import Security

@main enum Pair {
    static func main() {
        do {
            if CommandLine.arguments.dropFirst().first == "forget" {
                try Pairing.forget()
                print("Removed Voice Inbox from iCloud Keychain.")
            } else {
                let input = FileHandle.standardInput.readDataToEndOfFile()
                try JSONDecoder().decode(Pairing.self, from: input).publish()
                print("Saved to Keychain. Open Voice Inbox on the iPhone to check sync.")
            }
        } catch {
            let failure = error as NSError
            let detail = failure.domain == NSOSStatusErrorDomain
                ? SecCopyErrorMessageString(OSStatus(failure.code), nil) as String? : nil
            fputs("Pairing failed: \(detail ?? "Check signing and the relay URL") (\(failure.code)).\n", stderr)
            exit(1)
        }
    }
}
