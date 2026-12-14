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

internal fun validChatText(text: String) = text.isNotBlank() && text.length <= 16384 &&
    '\u0000' !in text && text.toByteArray(Charsets.UTF_8).size <= 16384

internal data class ChatApproval(val id: String, val command: String, val reason: String)
internal data class ChatSnapshot(
    val sessionId: String, val threadId: String, val phase: String, val canWrite: Boolean,
    val turnId: String = "", val lastInputId: String = "", val closed: Boolean = false,
    val messages: List<RemoteMessage> = emptyList(), val approval: ChatApproval? = null,
    val activities: List<String> = emptyList(), val diff: String = "", val error: String = "",
    val model: String = "",
) {
    val ready get() = !closed && canWrite && threadId.isNotBlank() && turnId.isEmpty() &&
        approval == null && phase in listOf("idle", "interrupted", "failed")
    val active get() = !closed && turnId.isNotBlank() && phase in listOf("working", "approval")

    companion object {
        fun parse(data: JSONObject, id: String, remote: Boolean): ChatSnapshot {
            require(id.isNotBlank() && data.getString("session_id") == id) { "返回的对话与当前标签不符" }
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
                data.optString("model"))
        }
    }
}

internal sealed class ChatAction(val name: String) {
    data object State : ChatAction("state")
    data object Claim : ChatAction("claim")
    data object Release : ChatAction("release")
    data class Send(val text: String, val id: String = UUID.randomUUID().toString()) : ChatAction("send")
    data class Stop(val turn: String) : ChatAction("stop")
    data class Decision(val request: String, val allow: Boolean) : ChatAction("decision")

    fun body(remoteId: String) = JSONObject().put("action", name).apply {
        if (remoteId.isNotEmpty()) put("op", "chat").put("session_id", remoteId)
        when (this@ChatAction) {
            is Send -> put("input_id", id).put("text", text)
            is Stop -> put("turn_id", turn)
            is Decision -> put("request_id", request).put("allow", allow)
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
) {
    val busy get() = running != null && running != ChatAction.State
    val writable get() = synced && !busy && snapshot?.canWrite == true && !snapshot.closed
    val canSend get() = writable && snapshot?.ready == true && pending == null && validChatText(draft)

    fun accepts(action: ChatAction, remote: Boolean): Boolean = when (action) {
        ChatAction.State -> running == null && snapshot?.closed != true
        ChatAction.Claim -> remote && !busy && snapshot?.closed != true
        ChatAction.Release -> remote && writable
        is ChatAction.Send -> canSend && draft == action.text
        is ChatAction.Stop -> writable && snapshot?.active == true && snapshot.turnId == action.turn
        is ChatAction.Decision -> writable && snapshot?.phase == "approval" && snapshot.approval?.id == action.request
    }

    fun begin(action: ChatAction) = copy(sequence = sequence + 1, running = action,
        pending = action as? ChatAction.Send ?: pending, error = if (action == ChatAction.State) error else "")

    fun receive(next: ChatSnapshot): ChatTab {
        require(snapshot == null || snapshot.sessionId == next.sessionId)
        require(snapshot == null || snapshot.threadId.isBlank() || snapshot.threadId == next.threadId)
        val acknowledged = pending != null && next.lastInputId == pending.id
        return copy(snapshot = next, running = null, synced = true, error = "",
            pending = if (acknowledged) null else pending,
            draft = if (acknowledged && draft == pending?.text) "" else draft)
    }

    fun disconnected(reason: String) = copy(synced = false, running = null, error = reason,
        sequence = sequence + 1)
}
