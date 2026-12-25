package com.cassette.workbench

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import org.json.JSONObject

internal fun awaitingApproval(phase: String) = phase == "awaitingApproval" || phase == "awaiting_approval" || phase == "approval"

internal fun remotePhaseLabel(phase: String): String? = when (phase) {
    "working" -> "处理中"
    "completed" -> "本轮结束"
    "interrupted" -> "已中断"
    "failed" -> "本轮失败"
    "awaitingReply", "awaiting_reply", "awaiting_input" -> "等待回答"
    "approval", "awaitingApproval", "awaiting_approval" -> "等待审批"
    else -> null
}

internal fun remoteLaunchScopes(client: String, capabilities: List<String>) = buildList {
    add("workbench" to "工作台配置（电脑）")
    if (client == "codex" && "official-codex" in capabilities) add("official" to "官方账号（电脑）")
    add("system" to "系统 CLI（电脑）")
}

/** New and recent official sessions are resolved on the host without any gateway overrides. */
internal fun officialLaunch(client: String, capabilities: List<String>, workspace: String, action: String): Map<String, String>? {
    if (client != "codex" || "official-codex" !in capabilities || action !in listOf("", "recent")) return null
    return buildMap {
        put("op", "launch")
        put("scope", "official")
        put("client", "codex")
        put("workspace", workspace)
        put("mode", if (action == "recent") "resume" else "new")
        if (action == "recent") put("history_action", "recent")
    }
}

// Do not let pasted controls leave bracketed paste mode or submit a prompt.
internal fun draftPaste(text: String): String? =
    if (text.isBlank() || text.length > 4096 || text.any { it.isISOControl() || it == '\u2028' || it == '\u2029' }) null
    else "\u001b[200~$text\u001b[201~"

internal fun TerminalSession.acceptsDraft(from: TerminalSession, target: String?, selected: String, active: Boolean) =
    active && id == selected && id == from.id && remoteTarget.isNotBlank() && remoteTarget == target &&
        remoteTarget == from.remoteTarget && remoteId.isNotBlank() && remoteId == from.remoteId &&
        client == "codex" && bridgePort == from.bridgePort && input.epoch == from.input.epoch &&
        canWrite && from.canWrite && exitCode == null && error.isBlank() && conversationOpen &&
        !confirmConversationDraft && !from.confirmConversationDraft &&
        conversationDraft == from.conversationDraft

internal fun TerminalSession.sameLocalConversation(from: TerminalSession) =
    localConversation && from.localConversation && id == from.id && bridgePort == from.bridgePort &&
        client == "codex" && remoteTarget.isEmpty() && remoteId.isEmpty() && !isChat &&
        conversationOpen && exitCode == null && error.isBlank()

internal data class RemoteMessage(val role: String, val text: String)

internal data class RemoteConversation(
    val sessionId: String,
    val revision: String,
    val phase: String,
    val messages: List<RemoteMessage>,
    val truncated: Boolean,
    val replyId: String,
    val canSend: Boolean = false,
) {
    companion object {
        fun resolve(id: String, responseId: String, available: Boolean, revision: String, unchanged: Boolean,
                    previous: RemoteConversation?, read: () -> RemoteConversation): RemoteConversation? {
            require(id.isNotBlank() && id == responseId)
            if (!available) return null
            require(revision.isNotBlank())
            if (unchanged) {
                require(previous?.matches(id, revision) == true)
                return previous
            }
            return read()
        }

        fun parse(value: JSONObject, id: String, previous: RemoteConversation?): RemoteConversation? {
            val revision = (value.opt("revision") as? String).orEmpty()
            return resolve(id, value.getString("session_id"), value.optBoolean("available"), revision, value.optBoolean("unchanged"), previous) {
                decodeMessages(value, id, revision)
            }?.copy(canSend = value.opt("can_send") == true)
        }

        private fun decodeMessages(value: JSONObject, id: String, revision: String): RemoteConversation {
            val rows = value.getJSONArray("messages")
            val messages = (0 until rows.length()).mapNotNull { index ->
                val row = rows.getJSONObject(index)
                val role = row.optString("role")
                if (role != "user" && role != "assistant") return@mapNotNull null
                RemoteMessage(role, row.getString("text"))
            }
            return RemoteConversation(id, revision, value.optString("phase"), messages,
                value.optBoolean("truncated"), (value.opt("reply_id") as? String).orEmpty())
        }
    }

    fun matches(id: String, version: String) = sessionId == id && revision == version

    fun acceptsSend(tab: TerminalSession, attached: Boolean = false) = canSend && !awaitingApproval(phase) && revision.isNotBlank() &&
        sessionId.isNotBlank() && sessionId == tab.remoteId && tab.remoteTarget.isNotBlank() &&
        tab.client == "codex" && tab.canWrite && tab.conversationOpen && !tab.transferringDraft &&
        !tab.confirmConversationDraft && validChatText(tab.conversationDraft, attached)
}

@Composable internal fun TerminalConversationPane(
    model: WorkbenchModel,
    session: TerminalSession,
    terminal: () -> Unit,
    terminalExpanded: Boolean,
    expandTerminal: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var conversation by remember(session.id, session.remoteTarget, session.remoteId) { mutableStateOf<RemoteConversation?>(null) }
    var status by remember(session.id, session.remoteTarget, session.remoteId) { mutableStateOf("正在读取对话…") }
    val task = if (session.remoteTarget == model.sshTarget?.id)
        model.remoteWorkbench?.tasks?.firstOrNull { it.id == session.remoteId } else null
    var atBottom by remember(session.id) { mutableStateOf(false) }
    var jump by remember(session.id) { mutableIntStateOf(0) }
    val online = model.connected && (if (session.localConversation) session.exitCode == null else task?.running == true) &&
        session.input.control !in listOf(RemoteControlState.Unavailable, RemoteControlState.Checking)

    // This effect belongs to a visible pane. No RPCs for hidden tabs.
    LaunchedEffect(session.id, session.remoteTarget, session.remoteId, online, session.transferringDraft) {
        if (session.transferringDraft) return@LaunchedEffect
        if (!online) {
            status = "对话同步已暂停"
            return@LaunchedEffect
        }
        while (true) {
            try {
                conversation = model.fetchConversation(session, conversation)
                status = if (conversation == null) "暂未确认对话归属。请先在终端发送消息。" else ""
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                status = "对话同步中断，正在重试"
            }
            delay(if (status.isNotEmpty()) 3000 else if (session.localConversation) 600 else 900)
        }
    }
    val current = conversation
    val messages = current?.messages.orEmpty()
    val seen = current?.replyId.orEmpty()
    LaunchedEffect(seen, atBottom, status, task?.replyId) {
        if (seen.isNotBlank() && atBottom && status.isEmpty()) model.markRemoteRead(session, seen)
    }
    Column(modifier) {
        HorizontalDivider()
        if (status.isNotEmpty()) Text(status, style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(10.dp))
        else if (messages.isEmpty()) Text("这条会话还没有消息。", modifier = Modifier.padding(10.dp))
        ChatTranscript(model, session, current?.sessionId.orEmpty(), messages, current?.truncated == true, jump, { atBottom = it },
            Modifier.fillMaxWidth().weight(1f).padding(horizontal = 12.dp))
        if (session.conversationNotice.isNotBlank()) {
            Row(Modifier.padding(horizontal = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(session.conversationNotice, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall,
                    color = if (session.confirmConversationDraft) MaterialTheme.colorScheme.error
                        else MaterialTheme.colorScheme.onSurfaceVariant)
                if (session.confirmConversationDraft) TextButton(onClick = { model.unlockConversationDraft(session.id) },
                    enabled = online && session.canWrite && !session.transferringDraft) { Text("已核对，继续编辑") }
            }
        }
        val selected = model.selectedSession == session.id
        val approval = awaitingApproval(current?.phase.orEmpty()) || awaitingApproval(task?.phase.orEmpty())
        val attention = approval || listOf(current?.phase, task?.phase).any {
            it in listOf("awaitingReply", "awaiting_reply", "awaiting_input")
        }
        // The transcript can signal attention, but cannot identify which option
        // a key would pick. Display the original PTY and let the user choose.
        LaunchedEffect(attention, selected, online, session.transferringDraft) {
            if (attention && online && selected && !session.transferringDraft && !terminalExpanded) expandTerminal()
        }
        if (terminalExpanded) {
            Text(if (session.canWrite) "请核对下方终端提示，用方向键选择，回车确认" else "接管输入后可操作原终端",
                style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp))
            return@Column
        }
        val ready = online && status.isEmpty() && current != null && session.canWrite && selected && !approval
        if (ready) {
            val draft = session.conversationDraft
            val direct = current?.canSend == true
            val files = model.files(session)
            val supported = direct && model.supportsFiles(session)
            val valid = if (direct) validChatText(draft, files.items.isNotEmpty()) else draftPaste(draft) != null
            val editable = !session.transferringDraft && !session.confirmConversationDraft
            ChatAttachmentStrip(model, session, editable)
            Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                if (supported) ChatAttachmentPicker(model, session, editable && !files.loading)
                OutlinedTextField(value = draft, onValueChange = { model.editConversationDraft(session.id, it) },
                    enabled = editable, singleLine = !direct, maxLines = if (direct) 5 else 1, modifier = Modifier.weight(1f),
                    label = { Text(if (direct) "继续对话…" else "回复草稿") }, isError = draft.isNotBlank() && !valid)
                Button(onClick = {
                    if (direct && current != null) {
                        model.sendConversationDraft(session, current)
                        jump++
                    } else if (current != null) model.transferConversationDraft(session, current)
                }, enabled = valid && editable && files.available && (files.items.isEmpty() || supported)) {
                    Text(when {
                        session.transferringDraft -> "处理中…"
                        direct -> "发送"
                        else -> "填入终端"
                    })
                }
            }
            val hint = when {
                files.items.isNotEmpty() && !supported -> "当前会话无法发送附件，草稿已保留"
                draft.isNotBlank() && !valid && direct -> "消息不能含空字符，最多 16 KiB"
                draft.isNotBlank() && !valid -> "请用单行纯文本，最多 4096 字，不能包含控制字符。"
                direct -> remotePhaseLabel(current?.phase.orEmpty()).orEmpty()
                else -> "填入后请在终端核对，按回车发送"
            }
            if (hint.isNotEmpty()) Text(hint, style = MaterialTheme.typography.labelSmall,
                modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp))
        } else Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(when {
                approval -> "等待审批，请展开原终端"
                status.isNotEmpty() -> "完整输出请查看终端"
                !session.canWrite -> "接管输入后可填写回复草稿"
                else -> "选中此标签后可填写回复草稿"
            }, modifier = Modifier.weight(1f), style = MaterialTheme.typography.labelSmall)
            TextButton(onClick = if (attention) expandTerminal else terminal, enabled = !session.transferringDraft) {
                Text(if (attention) "处理请求" else "查看终端")
            }
        }
    }
}
