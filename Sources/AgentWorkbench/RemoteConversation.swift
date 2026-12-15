import CryptoKit
import Foundation

/// Bind mobile reads and sends to the verified transcript of one existing terminal.
enum RemoteConversation {
    static func replyID(_ transcript: VerifiedTranscript?, openedAt: Date) -> String? {
        guard let message = transcript?.snapshot.messages.last(where: {
            $0.role == .assistant && ($0.timestamp ?? .distantPast) >= openedAt
        }) else { return nil }
        return Data(SHA256.hash(data: Data(message.id.utf8))).base64EncodedString()
    }

    static func response(sessionID: String, transcript: VerifiedTranscript?, openedAt: Date,
                         ifRevision: String = "", canSend: Bool = false) throws -> [String: Any] {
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
            "session_id": sessionID, "available": true, "can_send": canSend,
            "phase": snapshot.phase.rawValue, "truncated": tail.count < snapshot.messages.count,
        ]
        if let reply = replyID(transcript, openedAt: openedAt) { value["reply_id"] = reply }
        value["messages"] = Array(tail.reversed())
        // Even identical public messages must not allow a stale send after /new
        // or /resume. The private identifiers never appear in the mobile payload.
        let bound: [Any] = [transcript.id, snapshot.interruptedTurnID ?? "", snapshot.messages.last?.id ?? "", value]
        let body = try JSONSerialization.data(withJSONObject: bound, options: .sortedKeys)
        let revision = Data(SHA256.hash(data: body)).base64EncodedString()
        value["revision"] = revision
        if revision == ifRevision {
            value.removeValue(forKey: "messages")
            value["unchanged"] = true
        }
        return value
    }

    @MainActor
    static func handle(_ request: [String: Any], sending: Bool, session: TerminalSession, activity: SessionActivity,
                       uploads: RemoteAttachments? = nil,
                       using enqueue: (TerminalConversation.Submission) async throws -> TerminalConversation.Receipt)
        async throws -> [String: Any] {
        guard session.isRunning, let sessionID = request["session_id"] as? String,
              UUID(uuidString: sessionID) == session.id, let client = request["client_id"] as? String,
              UUID(uuidString: client) != nil else {
            throw RemoteWorkbenchError.invalid("电脑会话已结束或已切换，请刷新。")
        }
        let lease = session.control.replay
        var transcript = session.client == .codex ? activity.transcript : nil
        if activity.phase == .awaitingApproval || activity.phase == .awaitingReply {
            transcript?.snapshot.phase = activity.phase
        }
        let terminal = TranscriptRequest(session)
        let watch = activity.watch
        let chat = session.conversation
        let canSend = watch?.target.live == true && watch?.instance == session.id && watch?.pid == terminal?.pid
            && watch?.target.id == transcript?.id && chat.threadID == transcript?.id && chat.acceptsInput
            && activity.phase != .awaitingApproval && activity.phase != .awaitingReply && lease.controlsInput(client)
        let page = try response(sessionID: sessionID, transcript: transcript, openedAt: session.openedAt,
                                ifRevision: request["if_revision"] as? String ?? "", canSend: canSend)
        guard sending else { return page }
        guard canSend, let terminal, let transcript else {
            throw RemoteWorkbenchError.invalid("当前会话无法直接发送，请检查输入控制、审批或待发消息。")
        }
        guard let revision = request["revision"] as? String, revision == page["revision"] as? String else {
            throw RemoteWorkbenchError.invalid("电脑对话已更新，请刷新核对后再发送。")
        }
        guard let inputID = request["input_id"] as? String, let uuid = UUID(uuidString: inputID),
              let text = request["text"] as? String else {
            throw RemoteWorkbenchError.invalid("消息内容或标识无效。")
        }
        let attachments = try RemoteAttachments.resolve(request, store: uploads, session: session.id.uuidString, owner: client)
        let receipt = try await chat.submitRemote(to: terminal, thread: transcript.id,
                                                  id: uuid.uuidString.lowercased(), text: text, attachments: attachments) { submission in
            guard try lease.requireControl(client, inputID: submission.input_id) else {
                throw RemoteWorkbenchError.invalid("此消息已经提交，请刷新对话。")
            }
            return try await enqueue(submission)
        }
        guard receipt.paused_head == nil else {
            throw RemoteWorkbenchError.invalid("本条未发送。请在电脑对话中先点「继续发送」，处理更早的待发消息。")
        }
        var result: [String: Any] = ["session_id": sessionID, "input_id": inputID, "queued": true]
        if let notice = receipt.queue_notice { result["notice"] = notice }
        return result
    }
}
