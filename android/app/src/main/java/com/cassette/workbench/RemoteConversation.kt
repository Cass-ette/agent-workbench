package com.cassette.workbench

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import org.json.JSONObject

internal fun awaitingApproval(phase: String) = phase == "awaitingApproval" || phase == "awaiting_approval"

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
        conversationDraft == from.conversationDraft

internal data class RemoteMessage(val role: String, val text: String)

internal data class RemoteConversation(
    val sessionId: String,
    val revision: String,
    val phase: String,
    val messages: List<RemoteMessage>,
    val truncated: Boolean,
    val replyId: String,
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
            }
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
}

@Composable internal fun RemoteConversationPane(
    model: WorkbenchModel,
    session: TerminalSession,
    terminal: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var conversation by remember(session.remoteTarget, session.remoteId) { mutableStateOf<RemoteConversation?>(null) }
    var status by remember(session.remoteTarget, session.remoteId) { mutableStateOf("正在读取对话…") }
    val task = model.remoteWorkbench?.tasks?.firstOrNull { it.id == session.remoteId }
    val list = rememberLazyListState()
    val atBottom by remember { derivedStateOf { !list.canScrollBackward } }
    val online = model.connected && task?.running == true &&
        session.input.control !in listOf(RemoteControlState.Unavailable, RemoteControlState.Checking)

    // This effect belongs to a visible pane. No RPCs for hidden tabs or local sessions.
    LaunchedEffect(session.id, session.remoteTarget, session.remoteId, online) {
        if (!online) {
            status = "对话同步已暂停"
            return@LaunchedEffect
        }
        while (true) {
            try {
                conversation = model.fetchRemoteConversation(session, conversation)
                status = if (conversation == null) "电脑暂未确认对话归属，可切到终端查看。" else ""
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                status = "对话同步中断，正在重试"
            }
            delay(if (status.isEmpty()) 2500 else 4000)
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
        LazyColumn(
            state = list, reverseLayout = true, modifier = Modifier.fillMaxWidth().weight(1f),
            contentPadding = PaddingValues(horizontal = 14.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.Bottom),
        ) {
            items(messages.asReversed()) { message ->
                Column {
                    Text(if (message.role == "user") "你" else clientLabel(session.client),
                        color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.labelMedium)
                    SelectionContainer { Text(message.text, style = MaterialTheme.typography.bodyMedium) }
                }
            }
            if (current?.truncated == true) item {
                Text("仅显示最近的消息", style = MaterialTheme.typography.labelSmall)
            }
        }
        val selected = model.selectedSession == session.id
        val approval = awaitingApproval(current?.phase.orEmpty()) || awaitingApproval(task?.phase.orEmpty())
        val ready = online && status.isEmpty() && session.canWrite && selected && !approval
        if (ready) {
            val draft = session.conversationDraft
            val valid = draftPaste(draft) != null
            Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                OutlinedTextField(value = draft, onValueChange = { model.editConversationDraft(session.id, it) },
                    enabled = !session.transferringDraft, singleLine = true, modifier = Modifier.weight(1f),
                    label = { Text("回复草稿") }, isError = draft.isNotBlank() && !valid)
                Button(onClick = { model.transferConversationDraft(session) }, enabled = valid && !session.transferringDraft) {
                    Text(if (session.transferringDraft) "填入中…" else "填入终端")
                }
            }
            Text(if (draft.isNotBlank() && !valid) "请用单行纯文本，最多 4096 字，不能包含控制字符。"
                else listOfNotNull(remotePhaseLabel(current?.phase.orEmpty()), "填入后请在终端核对，按回车发送").joinToString(" · "),
                style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp))
        } else Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(when {
                approval -> "等待审批，请在终端确认"
                status.isNotEmpty() -> "完整输出请查看终端"
                !session.canWrite -> "接管输入后可填写回复草稿"
                else -> "选中此标签后可填写回复草稿"
            }, modifier = Modifier.weight(1f), style = MaterialTheme.typography.labelSmall)
            TextButton(onClick = terminal, enabled = !session.transferringDraft) {
                Text("查看终端")
            }
        }
    }
}
