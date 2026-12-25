package com.cassette.workbench

import org.json.JSONObject
import java.util.UUID

internal fun supportsChat(client: String, mode: String = "new", scope: String = "workbench",
                          host: List<String>? = null): Boolean =
    client == "codex" && mode == "new" &&
        (host == null || "chat-v1" in host) &&
        (scope == "workbench" || (scope == "official" && host?.contains("official-codex") == true))

internal fun localChatOwner(
    history: LocalConversation, tabs: List<TerminalSession>, read: (TerminalSession) -> ChatSnapshot?,
): TerminalSession? = tabs.firstOrNull { tab ->
    tab.isChat && tab.remoteTarget.isEmpty() && tab.exitCode == null && tab.client == history.client &&
        history.id.isNotBlank() && read(tab)?.let {
            !it.closed && it.sessionId == tab.id && it.threadId == history.id
        } == true
}

internal fun validChatText(text: String, attached: Boolean = false) = (attached || text.isNotBlank()) && text.length <= 16384 &&
    '\u0000' !in text && text.toByteArray(Charsets.UTF_8).size <= 16384

internal data class ChatApproval(val id: String, val command: String, val reason: String)
internal data class ChatSnapshot(
    val sessionId: String, val threadId: String, val phase: String, val canWrite: Boolean,
    val turnId: String = "", val lastInputId: String = "", val closed: Boolean = false,
    val messages: List<RemoteMessage> = emptyList(), val approval: ChatApproval? = null,
    val activities: List<String> = emptyList(), val diff: String = "", val error: String = "",
    val model: String = "",
    val supportsFiles: Boolean = false,
    val terminalProfile: String = "",
    val revision: String = "",
    val terminal: Boolean = false,
    val rejectedInputId: String = "",
) {
    val ready get() = !closed && canWrite && threadId.isNotBlank() && turnId.isEmpty() &&
        approval == null && phase in listOf("idle", "interrupted", "failed")
    val active get() = !closed && turnId.isNotBlank() && phase in listOf("working", "approval")

    companion object {
        fun parse(data: JSONObject, id: String, remote: Boolean): ChatSnapshot {
            require(id.isNotBlank() && data.getString("session_id") == id) { "返回的对话与当前标签不符" }
            if (!remote && data.opt("terminal") == true) {
                val thread = data.getString("thread_id")
                require(thread.isNotBlank())
                return ChatSnapshot(id, thread, "terminal", false, terminal = true)
            }
            val rows = data.getJSONArray("messages")
            val messages = (0 until rows.length()).mapNotNull { i ->
                val item = rows.getJSONObject(i)
                val role = item.getString("role")
                if (role in listOf("assistant", "user")) RemoteMessage(role, item.getString("text")) else null
            }
            val approval = data.optJSONObject("approval")?.let {
                ChatApproval(it.getString("id"), it.optString("command"), it.optString("reason"))
            }?.takeIf { it.id.isNotBlank() }
            return ChatSnapshot(id, data.getString("thread_id"), data.getString("phase"),
                !remote || data.opt("can_write") == true, data.getString("turn_id"),
                data.getString("last_input_id"), data.getBoolean("closed"), messages, approval,
                data.optJSONArray("activities").strings(), data.optString("diff"), data.optString("error"),
                data.optString("model"), !remote && data.opt("chat_attachments") == true,
                if (remote) "" else data.optString("terminal_profile"), data.optString("revision"),
                rejectedInputId = data.optString("rejected_input_id"))
        }
    }
}

internal sealed class ChatAction(val name: String) {
    data object State : ChatAction("state")
    data object Claim : ChatAction("claim")
    data object Release : ChatAction("release")
    data class Send(val text: String, val id: String = UUID.randomUUID().toString(),
        val files: List<ChatAttachment> = emptyList()) : ChatAction("send")
    data class Stop(val turn: String) : ChatAction("stop")
    data class Decision(val request: String, val allow: Boolean) : ChatAction("decision")
    data class Terminal(val thread: String, val revision: String, val profile: String) : ChatAction("terminal")

    fun body(remoteId: String) = JSONObject().put("action", name).apply {
        if (remoteId.isNotEmpty()) put("op", "chat").put("session_id", remoteId)
        when (this@ChatAction) {
            is Send -> put("input_id", id).put("text", text)
            is Stop -> put("turn_id", turn)
            is Decision -> put("request_id", request).put("allow", allow)
            is Terminal -> put("thread_id", thread).put("revision", revision)
            else -> Unit
        }
    }
}

/** In-memory only. Never replay a write, even when the phone regains connectivity. */
internal data class ChatTab(
    val snapshot: ChatSnapshot? = null,
    val draft: String = "",
    val pending: ChatAction.Send? = null,
    val running: ChatAction? = null,
    val error: String = "",
    val synced: Boolean = false,
    val sequence: Long = 0,
    val queued: List<ChatAction.Send> = emptyList(),
    val queuePaused: Boolean = false,
) {
    val busy get() = running != null && running != ChatAction.State
    val writable get() = synced && !busy && snapshot?.canWrite == true && !snapshot.closed
    val switching get() = running is ChatAction.Terminal
    fun terminalAction() = snapshot?.takeIf {
        writable && it.ready && pending == null && queued.isEmpty() && !queuePaused &&
            draft.isEmpty() && it.lastInputId.isNotBlank() &&
            it.terminalProfile.isNotBlank() && it.revision.isNotBlank()
    }?.let { ChatAction.Terminal(it.threadId, it.revision, it.terminalProfile) }
    val canSend get() = canSendWith(emptyList())
    fun canSendWith(files: List<ChatAttachment>) = writable && snapshot?.ready == true &&
        pending == null && queued.isEmpty() && !queuePaused &&
        files.size <= MAX_CHAT_FILES && validChatText(draft, files.isNotEmpty())

    fun canQueue(files: List<ChatAttachment>) = writable && pending == null && !queuePaused &&
        queued.size < 10 && snapshot?.phase == "working" && snapshot.active && snapshot.approval == null &&
        files.size <= MAX_CHAT_FILES && validChatText(draft, files.isNotEmpty())

    fun enqueue(files: List<ChatAttachment>, interrupt: Boolean): ChatTab {
        require(canQueue(files))
        val item = ChatAction.Send(draft, files = files)
        return copy(draft = "", queued = if (interrupt) listOf(item) + queued else queued + item, error = "")
    }

    fun accepts(action: ChatAction, remote: Boolean): Boolean = when (action) {
        ChatAction.State -> running == null && snapshot?.closed != true
        ChatAction.Claim -> remote && !busy && snapshot?.closed != true
        ChatAction.Release -> remote && writable
        is ChatAction.Send -> canSendWith(action.files) && draft == action.text
        is ChatAction.Stop -> writable && snapshot?.active == true && snapshot.turnId == action.turn
        is ChatAction.Decision -> writable && snapshot?.phase == "approval" && snapshot.approval?.id == action.request
        is ChatAction.Terminal -> !remote && terminalAction() == action
    }

    fun begin(action: ChatAction) = copy(sequence = sequence + 1, running = action,
        pending = action as? ChatAction.Send ?: pending, error = if (action == ChatAction.State) error else "")

    fun receive(next: ChatSnapshot): ChatTab {
        require(snapshot == null || snapshot.sessionId == next.sessionId)
        require(snapshot == null || snapshot.threadId.isBlank() || snapshot.threadId == next.threadId)
        val acknowledged = pending != null && next.lastInputId == pending.id
        val rejected = pending != null && next.rejectedInputId == pending.id
        val fromQueue = pending != null && pending.id == queued.firstOrNull()?.id
        val queue = if (acknowledged && fromQueue) queued.drop(1) else queued
        val pause = (queuePaused && !(acknowledged && fromQueue)) ||
            !next.canWrite || next.phase == "failed" || (fromQueue && rejected) ||
            (running is ChatAction.Stop && next.error.isNotEmpty())
        return copy(snapshot = next, running = null, synced = true, error = "",
            pending = if (acknowledged || rejected) null else pending,
            draft = if (acknowledged && !fromQueue && draft == pending?.text) "" else draft,
            queued = queue, queuePaused = queue.isNotEmpty() && pause)
    }

    // Only a verified claim can unlock a remote tab. Polls may report an old lease.
    fun receiveRemote(next: ChatSnapshot): ChatTab {
        val authorized = running == ChatAction.Claim || (running != ChatAction.Release && synced && snapshot?.canWrite == true)
        return receive(next.copy(canWrite = authorized && next.canWrite && !next.closed))
    }

    fun disconnected(reason: String) = copy(synced = false, running = null, error = reason,
        sequence = sequence + 1, queuePaused = queued.isNotEmpty())
}
