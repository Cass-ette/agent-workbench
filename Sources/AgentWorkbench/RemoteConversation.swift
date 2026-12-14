import CryptoKit
import Foundation

/// Mobile clients may only project the public messages already bound to a running tab.
/// No transcript paths, credentials, raw terminal output or control mutations here.
enum RemoteConversation {
    static func replyID(_ transcript: VerifiedTranscript?, openedAt: Date) -> String? {
        guard let message = transcript?.snapshot.messages.last(where: {
            $0.role == .assistant && ($0.timestamp ?? .distantPast) >= openedAt
        }) else { return nil }
        return Data(SHA256.hash(data: Data(message.id.utf8))).base64EncodedString()
    }

    static func response(sessionID: String, transcript: VerifiedTranscript?, openedAt: Date,
                         ifRevision: String = "") throws -> [String: Any] {
        guard let transcript else { return ["session_id": sessionID, "available": false] }
        let snapshot = transcript.snapshot
        var tail = [[String: String]]()
        var remaining = 48 * 1024
        // Keep whole messages in reverse order until the byte budget is reached.
        // The reader already limits each message to 16 KiB.
        for message in snapshot.messages.reversed().prefix(64) {
            guard message.text.utf8.count <= remaining else { break }
            remaining -= message.text.utf8.count
            tail.append(["role": message.role.rawValue, "text": message.text])
        }
        var value: [String: Any] = [
            "session_id": sessionID, "available": true,
            "phase": snapshot.phase.rawValue, "truncated": tail.count < snapshot.messages.count,
        ]
        if let reply = replyID(transcript, openedAt: openedAt) { value["reply_id"] = reply }
        value["messages"] = Array(tail.reversed())
        let body = try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
        let revision = Data(SHA256.hash(data: body)).base64EncodedString()
        value["revision"] = revision
        if revision == ifRevision {
            value.removeValue(forKey: "messages")
            value["unchanged"] = true
        }
        return value
    }
}
