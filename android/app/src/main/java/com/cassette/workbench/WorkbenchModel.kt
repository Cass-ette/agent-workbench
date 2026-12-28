package com.cassette.workbench

import android.app.Application
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.ScheduledFuture

data class OutputChunk(val serial: Long, val encoded: String, val replay: Boolean = false)
data class LocalConversation(
    val id: String, val reference: String, val client: String, val title: String,
    val workspace: String, val model: String, val profileId: String, val updatedAt: Long,
    val preview: String = "",
    val configuredModel: String = model,
    val gateway: String = "",
    val archived: Boolean = false,
    val projectId: String? = null,
    val projectPath: String = "",
    val customTitle: Boolean = false,
) {
    val displayTitle get() = if (title.trimStart().startsWith("# AGENTS.md instructions")) preview.ifBlank { "未命名对话" } else title
}
data class HistoryProject(
    val id: String,
    val name: String,
    val parentId: String? = null,
    val archived: Boolean = false,
    val parentArchived: Boolean = false,
)
data class UsageSummary(
    val inputTokens: Long? = null,
    val outputTokens: Long? = null,
    val cachedInputTokens: Long? = null,
    val cacheCreationInputTokens: Long? = null,
    val reasoningOutputTokens: Long? = null,
    val requests: Int = 0,
    val estimatedCost: Double? = null,
    val pricingStatus: String = "unavailable",
    val note: String = "网关/CLI 未返回费用；这里仅显示本地 Token 记录",
    val sessions: List<UsageConversation> = emptyList(),
    val scopeNote: String = "",
)

private fun JSONObject.longOrNull(name: String): Long? =
    if (!has(name) || isNull(name)) null else optLong(name).takeIf { it >= 0 }

internal enum class SetupStage { Install, Permission, Connect, Ready }

internal fun setupStage(installed: Boolean, permitted: Boolean, connected: Boolean) = when {
    !installed -> SetupStage.Install
    !permitted -> SetupStage.Permission
    !connected -> SetupStage.Connect
    else -> SetupStage.Ready
}

internal enum class TaskAction { Environment, Profile, Model, Directory, Confirm, Start }

internal fun needsLocalAgentReview(local: Boolean, shell: Boolean, reviewed: Boolean) =
    local && !shell && !reviewed

internal fun localTaskAction(ready: Boolean, hasProfile: Boolean, options: TaskOptions) = when {
    !ready -> TaskAction.Environment
    !hasProfile -> TaskAction.Profile
    options.model.isBlank() -> TaskAction.Model
    options.workspace.isBlank() -> TaskAction.Directory
    options.mode != "new" -> TaskAction.Confirm
    else -> TaskAction.Start
}

internal fun restoredTab(ids: List<String>, saved: String) = saved.takeIf { it in ids } ?: ids.firstOrNull().orEmpty()

internal data class TaskProject(val host: String, val environment: String, val path: String) {
    fun canPrepare(local: Boolean, current: String) = local && host.isBlank() && path.isNotBlank() &&
        environment in setOf("debian", "vm") && environment == current
}

internal fun TerminalSession.projectKey(): TaskProject {
    val host = remoteTarget.ifBlank { sshTargetId }.ifBlank {
        if (client == "ssh" || client == "ssh-login") "SSH" else ""
    }
    val environment = when {
        host.isNotBlank() -> "remote"
        client == "debian-shell" -> "debian"
        client == "vm-shell" -> "vm"
        client == "shell" -> "termux"
        else -> localEnvironment
    }
    return TaskProject(host, environment, workspace)
}

data class TerminalSession(
    val id: String, val title: String, val workspace: String, val client: String,
    val output: List<OutputChunk> = emptyList(), val after: Long = 0,
    val exitCode: Int? = null, val error: String = "",
    val bridgePort: Int = 0,
    val restoredOutputPending: Boolean = false,
    val remoteTarget: String = "",
    val remoteId: String = "",
    val sshTargetId: String = "",
    val input: TerminalInputState = TerminalInputState(),
    val conversationOpen: Boolean = false,
    val conversationDraft: String = "",
    val transferringDraft: Boolean = false,
    val isChat: Boolean = false,
    val conversationNotice: String = "",
    val confirmConversationDraft: Boolean = false,
    val localConversation: Boolean = false,
    val localEnvironment: String = "",
    val effortOptions: EffortOptions = ReasoningEffort.options(client, "", ""),
) {
    val canWrite get() = !isChat && input.canWrite
}

class WorkbenchModel(application: Application) : AndroidViewModel(application) {
    var remoteWorkbench by mutableStateOf<RemoteWorkbench?>(null); private set
    var remoteMessage by mutableStateOf(""); private set
    var remoteConnecting by mutableStateOf(false); private set
    var terminalInputSession by mutableStateOf(""); private set
    var terminalRevealVersion by mutableStateOf(0); private set
    fun terminalFocusChanged(id: String, focused: Boolean) {
        if (focused) terminalInputSession = id
        else if (terminalInputSession == id) terminalInputSession = ""
    }
    private var remoteLoginId = ""
    var remoteProfile by mutableStateOf("")
    var remoteModel by mutableStateOf("")
    var remoteClient by mutableStateOf("codex")
    var remoteWorkspace by mutableStateOf("")
    var remoteScope by mutableStateOf("workbench")
    private var remoteCatalog by mutableStateOf<Pair<RemoteProfile, ModelCatalog>?>(null)
    private fun remoteConfig(id: String) = remoteWorkbench?.profiles?.firstOrNull { it.id == id }
    val remoteModels get() = remoteCatalog?.takeIf { it.first == remoteConfig(remoteProfile) }?.second?.models.orEmpty()
    private var remoteTarget = ""
    private var remoteRefreshing = false
    private var remotePollAt = 0L
    private var remoteWantedId = ""
    private var remoteRetryAt = 0L
    private var forceRemoteReconnect = false
    private var remoteAutoRetry = false
    @Volatile private var remoteConnectionEpoch = 0
    internal var verification: DeviceVerification? = null
    private var verificationEpoch = 0
    internal var phoneFeedback by mutableStateOf(""); private set
    private var pendingSubmission: PhoneSubmission? = null
    internal var phoneWorking by mutableStateOf(false); private set
    private var phoneOperation = 0

    private fun lockRemoteInput() {
        sessions = sessions.map { tab ->
            if (tab.remoteTarget.isEmpty()) tab else {
                if (tab.isChat) chats[tab.id] = chat(tab.id).disconnected("")
                tab.copy(input = tab.input.locked())
            }
        }
    }

    private fun invalidateRemote() {
        verificationEpoch++
        phoneOperation++
        phoneWorking = false; phoneFeedback = ""; pendingSubmission = null
        remoteConnectionEpoch++
        lockRemoteInput()
    }

    // A system credential screen can stop the activity without changing the SSH connection.
    private fun verifyRemote(title: String, detail: String, signature: java.security.Signature? = null,
                             proceed: () -> Unit) {
        val target = sshTarget ?: return
        val login = remoteLoginId
        val version = verificationEpoch
        val selected = selectedSession
        val prompt = verification ?: return
        if (!foreground || !connected || target.id != remoteTarget || remoteWorkbench == null || busy) return
        prompt.request(title, "${target.name} · $detail", signature) { failure ->
            if (failure != null) { error = failure; return@request }
            if (!foreground || !connected || target != sshTarget || target.id != remoteTarget ||
                login != remoteLoginId || version != verificationEpoch || selected != selectedSession ||
                remoteWorkbench == null || busy) {
                error = "连接或会话已变化，操作已取消。"
                return@request
            }
            error = ""
            proceed()
        }
    }
    private var remoteOpeningEpoch = 0
    // Local, memory-only read positions. Two computers may use the same session ID.
    private val remoteReads = mutableStateMapOf<Pair<String, String>, String>()
    internal fun readReply(target: String, id: String) = remoteReads[target to id]

    internal fun markRemoteRead(session: TerminalSession, replyId: String) {
        if (!foreground || session.remoteTarget != sshTarget?.id || replyId.isBlank()) return
        val task = remoteWorkbench?.tasks?.firstOrNull { it.id == session.remoteId && it.running } ?: return
        if (task.replyId == replyId) remoteReads[session.remoteTarget to session.remoteId] = replyId
    }

    private val attachments = mutableStateMapOf<String, ChatFiles>()
    internal fun files(tab: TerminalSession) = attachments[tab.draftOwner] ?: ChatFiles()
    internal fun supportsFiles(tab: TerminalSession) = if (tab.remoteTarget.isNotEmpty())
        tab.remoteTarget == sshTarget?.id && remoteWorkbench?.capabilities?.contains("chat-attachments-v1") == true
        else tab.isChat && chat(tab.id).snapshot?.supportsFiles == true

    private fun clearFiles(tab: TerminalSession) {
        attachments.remove(tab.draftOwner)?.clear()
    }

    internal fun enqueueChatDraft(id: String, interrupt: Boolean = false) {
        val tab = sessions.firstOrNull { it.id == id && it.isChat } ?: return
        val current = chat(id)
        val state = current.snapshot ?: return
        val draftFiles = files(tab)
        if (!foreground || selectedSession != id || !chatOnline(tab) || !draftFiles.available ||
            !current.canQueue(draftFiles.items) || draftFiles.items.isNotEmpty() && !supportsFiles(tab)) return
        chats[id] = current.enqueue(draftFiles.items, interrupt)
        attachments.remove(tab.draftOwner) // The queue now owns these temporary files.
        if (interrupt) actOnChat(id, ChatAction.Stop(state.turnId), queued = true)
    }

    internal fun removeQueuedChat(id: String, inputId: String) {
        val current = chat(id)
        if (current.pending?.id == inputId || current.busy) return
        val removed = current.queued.filter { it.id == inputId }
        removed.flatMap { it.files }.forEach { it.source.delete() }
        val queued = current.queued.filterNot { it.id == inputId }
        chats[id] = current.copy(queued = queued,
            queuePaused = queued.isNotEmpty() && current.queuePaused)
        drainQueuedChat(id)
    }

    internal fun retryQueuedChat(id: String) {
        val current = chat(id)
        if (!current.writable || current.queued.isEmpty() ||
            current.pending != null && current.pending.id != current.queued.first().id) return
        chats[id] = current.copy(queuePaused = false,
            pending = current.pending?.takeUnless { it.id == current.queued.first().id })
        drainQueuedChat(id)
    }

    private fun drainQueuedChat(id: String) {
        val current = chat(id)
        val first = current.queued.firstOrNull() ?: return
        if (current.queuePaused || current.running != null || current.pending != null ||
            !current.synced || current.snapshot?.ready != true) return
        actOnChat(id, first, queued = true)
    }

    private fun editableFiles(tab: TerminalSession): Boolean {
        val current = sessions.firstOrNull { it.id == tab.id && it.draftOwner == tab.draftOwner } ?: return false
        return selectedSession == tab.id && if (current.isChat) chat(tab.id).pending == null && !chat(tab.id).switching
            else current.conversationOpen && current.canWrite && !current.transferringDraft && !current.confirmConversationDraft
    }

    internal fun addChatFiles(tab: TerminalSession, uris: List<android.net.Uri>) {
        val previous = files(tab)
        if (!editableFiles(tab) || !supportsFiles(tab) || previous.loading) return
        val owner = tab.draftOwner
        val failure = when {
            uris.isEmpty() -> "剪贴板没有可读取的图片或文件，请使用文件选择器"
            previous.items.size + uris.size > MAX_CHAT_FILES -> "每条消息最多添加 8 个附件"
            else -> ""
        }
        val expected = previous.copy(loading = failure.isEmpty(), error = failure)
        attachments[owner] = expected
        if (failure.isNotEmpty()) return
        worker.execute {
            val added = mutableListOf<ChatAttachment>()
            val error = try {
                for (uri in uris) {
                    added += readChatAttachment(getApplication(), uri)
                    require((previous.items + added).filter { it.thumbnail != null }.sumOf { it.size } <= MAX_CHAT_BYTES) {
                        "单条消息的图片合计不能超过 20 MiB"
                    }
                }
                ""
            } catch (e: Exception) { safeError(e) }
            main.post {
                if (attachments[owner] !== expected || error.isNotEmpty()) {
                    added.forEach { it.source.delete() }
                    if (attachments[owner] === expected) attachments[owner] = previous.copy(error = error)
                } else attachments[owner] = ChatFiles(previous.items + added)
            }
        }
    }

    internal fun removeChatFile(tab: TerminalSession, item: ChatAttachment?) {
        val previous = files(tab)
        if (previous.loading || !editableFiles(tab)) return
        if (item != null && item in previous.items) item.source.delete()
        attachments[tab.draftOwner] = ChatFiles(previous.items.filterNot { it == item })
    }

    private fun uploadChatFiles(tab: TerminalSession, items: List<ChatAttachment>, body: JSONObject, active: () -> Boolean) {
        if (items.isEmpty()) return
        fun request(op: String, upload: String, data: JSONObject = JSONObject()): JSONObject {
            data.put("op", op).put("upload_id", upload)
            return if (tab.remoteTarget.isNotEmpty())
                remoteRequest(tab.remoteTarget, data.put("session_id", tab.remoteId))
            else termux.request("/sessions/${tab.id}/attachment", "POST", data, 60000, tab.bridgePort)
        }
        val ids = mutableListOf<String>()
        try {
            val buffer = ByteArray(131072)
            for (item in items) {
                val id = java.util.UUID.randomUUID().toString()
                ids += id
                check(item.source.length() == item.size) { "附件缓存失效，请重新选择" }
                item.source.inputStream().use { input ->
                    var offset = 0L
                    while (offset < item.size) {
                        check(active()) { "当前会话或输入权已变化，取消传输" }
                        val count = input.read(buffer)
                        check(count > 0) { "附件读取失败" }
                        val reply = request("attachment", id, JSONObject().put("name", item.name)
                            .put("offset", offset).put("size", item.size)
                            .put("data", Base64.encodeToString(buffer, 0, count, Base64.NO_WRAP)))
                        offset += count
                        check(reply.getLong("received") == offset && reply.optBoolean("complete") == (offset == item.size)) {
                            "附件传输结果不一致"
                        }
                    }
                }
            }
            check(active()) { "当前会话或输入权已变化，未发送消息" }
            body.put("attachment_ids", JSONArray(ids))
        } catch (e: Exception) {
            ids.forEach { runCatching { request("attachment-cancel", it) } }
            throw e
        }
    }

    fun showConversation(id: String, visible: Boolean) {
        sessions = sessions.map { if (it.id == id && (it.remoteTarget.isNotEmpty() || it.localConversation)) it.copy(conversationOpen = visible) else it }
    }

    fun editConversationDraft(id: String, text: String) {
        sessions = sessions.map {
            if (it.id == id && selectedSession == id && it.conversationOpen && !it.transferringDraft &&
                !it.confirmConversationDraft && it.canWrite)
                it.copy(conversationDraft = text, conversationNotice = "") else it
        }
    }

    internal fun unlockConversationDraft(id: String) {
        sessions = sessions.map {
            if (it.id == id && selectedSession == id && it.conversationOpen && it.canWrite && !it.transferringDraft)
                it.copy(confirmConversationDraft = false, conversationNotice = "") else it
        }
    }

    internal fun sendConversationDraft(from: TerminalSession, page: RemoteConversation) {
        val draft = files(from)
        if (!draft.available || draft.items.isNotEmpty() && !supportsFiles(from) ||
            !page.acceptsSend(from, draft.items.isNotEmpty())) return
        val epoch = remoteConnectionEpoch
        fun active(): TerminalSession? {
            val host = remoteWorkbench ?: return null
            if ("conversation" !in host.capabilities ||
                host.tasks.none { it.id == from.remoteId && it.running && !awaitingApproval(it.phase) }) return null
            return sessions.firstOrNull { it.acceptsDraft(from, sshTarget?.id, selectedSession,
                foreground && connected && remoteConnectionEpoch == epoch) }
        }
        if (active()?.transferringDraft != false) return
        val inputId = java.util.UUID.randomUUID().toString()
        sessions = sessions.map {
            if (it.id == from.id) it.copy(transferringDraft = true, conversationNotice = "") else it
        }
        inputWorker.execute {
            var attempted = false
            val outcome = runCatching {
                check(active()?.transferringDraft == true) { "输入权或会话已变化，消息未发送" }
                val body = JSONObject().put("op", "conversation-send").put("session_id", from.remoteId)
                    .put("revision", page.revision).put("input_id", inputId).put("text", from.conversationDraft)
                uploadChatFiles(from, draft.items, body) { active()?.transferringDraft == true }
                attempted = true
                val receipt = remoteRequest(from.remoteTarget, body)
                check(receipt.opt("queued") == true && receipt.opt("input_id") == inputId &&
                    receipt.opt("session_id") == from.remoteId) { "未收到匹配的消息回执" }
                receipt.optString("notice").ifBlank { "电脑已确认收到提交" }
            }
            main.post {
                if (outcome.isSuccess && files(from) == draft) clearFiles(from)
                sessions = sessions.map {
                    if (it.id != from.id || it.remoteTarget != from.remoteTarget || it.remoteId != from.remoteId ||
                        !it.transferringDraft) it
                    else outcome.fold(
                        onSuccess = { notice -> it.copy(transferringDraft = false, conversationNotice = notice,
                            conversationDraft = if (it.conversationDraft == from.conversationDraft) "" else it.conversationDraft) },
                        onFailure = { failure -> it.copy(transferringDraft = false, confirmConversationDraft = attempted,
                            conversationNotice = (if (failure is Exception) safeError(failure) else "发送结果未知") +
                                if (attempted) "。请核对电脑对话，避免重复发送。" else "") },
                    )
                }
            }
        }
    }

    internal fun transferConversationDraft(from: TerminalSession, page: RemoteConversation) {
        if (files(from).items.isNotEmpty() || !files(from).available) return
        if (from.localConversation) {
            val data = draftPaste(from.conversationDraft)?.toByteArray(Charsets.UTF_8) ?: return
            fun active() = foreground && connected && selectedSession == from.id && sessions.any {
                it.sameLocalConversation(from) && it.conversationDraft == from.conversationDraft && it.canWrite
            }
            if (!active() || from.transferringDraft || from.id != page.sessionId) return
            sessions = sessions.map { if (it.id == from.id) it.copy(transferringDraft = true) else it }
            inputWorker.execute {
                val result = runCatching {
                    check(active() && localPage(from, page)?.revision == page.revision && active()) {
                        "对话已变化，请核对后再填入"
                    }
                    writeTerminal(from, data)
                }
                main.post {
                    sessions = sessions.map {
                        if (it.id != from.id || it.bridgePort != from.bridgePort) it
                        else if (result.isSuccess) it.copy(transferringDraft = false, conversationDraft = "",
                            conversationOpen = false, conversationNotice = "")
                        else it.copy(transferringDraft = false, conversationNotice = "未确认填入结果，请核对原终端。")
                    }
                }
            }
            return
        }
        val data = draftPaste(from.conversationDraft)?.toByteArray(Charsets.UTF_8) ?: return
        val epoch = remoteConnectionEpoch
        fun current(): TerminalSession? {
            val host = remoteWorkbench ?: return null
            if (from.isChat || "conversation" !in host.capabilities || host.tasks.none { it.id == from.remoteId && it.running && !awaitingApproval(it.phase) }) return null
            return sessions.firstOrNull { it.acceptsDraft(from, sshTarget?.id, selectedSession,
                foreground && connected && remoteConnectionEpoch == epoch) }
        }
        if (current()?.transferringDraft != false) return
        sessions = sessions.map { if (it.id == from.id) it.copy(transferringDraft = true) else it }
        inputWorker.execute {
            val failure = try {
                check(current()?.transferringDraft == true) { "会话或输入控制权已变化，取消填入草稿" }
                writeTerminal(from, data)
                null
            } catch (cause: Exception) { cause }
            main.post {
                sessions = sessions.map {
                    if (it.id != from.id || it.remoteTarget != from.remoteTarget || it.remoteId != from.remoteId) it
                    else if (failure == null) it.copy(transferringDraft = false, conversationDraft = "", conversationOpen = false,
                        input = it.input.copy(error = ""))
                    else it.copy(transferringDraft = false, input = it.input.failed(safeError(failure), from.input.epoch))
                }
            }
        }
    }

    private fun localPage(session: TerminalSession, previous: RemoteConversation?): RemoteConversation? {
        val request = JSONObject().put("if_revision", previous?.revision.orEmpty())
        val page = termux.request("/sessions/${session.id}/conversation", "POST", request, 4000, session.bridgePort)
        return RemoteConversation.parse(page, session.id, previous)?.copy(canSend = false)
    }

    internal suspend fun fetchConversation(session: TerminalSession, previous: RemoteConversation?): RemoteConversation? {
        if (session.localConversation) {
            fun valid() = foreground && connected && selectedSession == session.id &&
                sessions.any { it.sameLocalConversation(session) }
            check(valid())
            val next = withContext(Dispatchers.IO) { localPage(session, previous) }
            check(valid())
            return next
        }
        val epoch = remoteConnectionEpoch
        fun current() = foreground && connected && remoteConnectionEpoch == epoch &&
            session.remoteTarget == sshTarget?.id && remoteWorkbench?.capabilities?.contains("conversation") == true &&
            sessions.any { it.id == session.id && it.remoteId == session.remoteId && it.remoteTarget == session.remoteTarget &&
                it.exitCode == null && it.conversationOpen && it.client == "codex" }
        check(current())
        val next = withContext(Dispatchers.IO) {
            val request = JSONObject().put("op", "conversation").put("session_id", session.remoteId)
            if (previous?.sessionId == session.remoteId) request.put("if_revision", previous.revision)
            RemoteConversation.parse(remoteRequest(session.remoteTarget, request), session.remoteId, previous)
        }
        check(current())
        return next
    }
    internal suspend fun previewChatFile(session: TerminalSession, path: String): ChatFile {
        val remote = session.remoteTarget.isNotEmpty()
        val epoch = remoteConnectionEpoch
        fun current() = foreground && connected &&
            (!remote || remoteConnectionEpoch == epoch && session.remoteTarget == sshTarget?.id &&
                session.remoteId.isNotBlank() && remoteWorkbench?.capabilities?.contains("conversation-file-v1") == true) &&
            sessions.any { it.id == session.id && it.bridgePort == session.bridgePort &&
                it.remoteTarget == session.remoteTarget && it.remoteId == session.remoteId &&
                it.exitCode == null && it.client == "codex" && (it.isChat || it.conversationOpen) }
        check(current())
        val file = withContext(Dispatchers.IO) {
            val body = JSONObject().put("path", path)
            // The SSH bridge supplies its own client_id. This request reads
            // text only, without claiming input or opening anything on the host.
            val result = if (remote) remoteRequest(session.remoteTarget,
                body.put("op", "conversation-file").put("session_id", session.remoteId))
            else termux.request("/sessions/${session.id}/conversation-file", "POST", body, 5000, session.bridgePort)
            checkedChatFile(path, result.get("name") as String, result.get("text") as String)
        }
        check(current())
        return file
    }

    internal var newLocalChat by mutableStateOf(false)
    internal var newRemoteChat by mutableStateOf(false)
    private val readingPositions = mutableMapOf<String, TranscriptPosition>()
    internal fun readingPosition(id: String, thread: String): TranscriptPosition {
        val saved = readingPositions[id]
        if (saved?.thread == thread) return saved
        return TranscriptPosition(thread).also { readingPositions[id] = it }
    }
    private val chats = mutableStateMapOf<String, ChatTab>()

    internal fun chat(id: String) = chats[id] ?: ChatTab()
    internal fun editChat(id: String, text: String) {
        if (selectedSession != id || sessions.none { it.id == id && it.isChat }) return
        val current = chat(id)
        if (!current.switching && current.pending == null && current.snapshot?.closed != true) chats[id] = current.copy(draft = text)
    }

    internal fun unlockDraft(id: String) {
        val current = chats[id] ?: return
        if (selectedSession == id && !current.busy && current.synced) chats[id] = current.copy(pending = null)
    }

    internal fun chatOnline(tab: TerminalSession): Boolean = connected && (tab.remoteTarget.isEmpty() ||
        tab.remoteTarget == sshTarget?.id && remoteWorkbench?.capabilities?.contains("chat-v1") == true)

    private fun chatRequest(tab: TerminalSession, action: ChatAction, active: () -> Boolean = { false }): JSONObject {
        val body = action.body(tab.remoteId)
        if (action == ChatAction.State && tab.remoteTarget.isNotEmpty()) {
            val current = chat(tab.id)
            if (!current.synced || current.snapshot?.canWrite != true) body.put("read_only", true)
        }
        if (action is ChatAction.Terminal) {
            check(tab.remoteTarget.isEmpty() && tab.remoteId.isEmpty())
            val original = profiles.firstOrNull { it.id == action.profile } ?: error("原配置不存在，请保留当前对话")
            body.put("gateway", original.gateway).put("key", store.secret(original.id))
            return termux.request("/sessions/${tab.id}/chat", "POST", body, 20000, tab.bridgePort)
        }
        if (action is ChatAction.Send) uploadChatFiles(tab, action.files, body, active)
        return if (tab.remoteTarget.isNotEmpty()) remoteRequest(tab.remoteTarget, body)
            else termux.request("/sessions/${tab.id}/chat", "POST", body, 8000, tab.bridgePort)
    }

    internal fun actOnChat(id: String, action: ChatAction, queued: Boolean = false) {
        if (action == ChatAction.Claim) {
            val tab = sessions.firstOrNull { it.id == id && it.isChat && it.remoteTarget == sshTarget?.id } ?: return
            if (queued || selectedSession != id || !chat(id).accepts(action, true)) return
            verifyRemote("接管电脑对话", tab.title) {
                if (sessions.any { it.id == id && it.remoteId == tab.remoteId }) performChatAction(id, action)
            }
        } else performChatAction(id, action, queued)
    }

    private fun performChatAction(id: String, action: ChatAction, queued: Boolean = false) {
        val tab = sessions.firstOrNull { it.id == id && it.isChat } ?: return
        val remote = tab.remoteTarget.isNotEmpty()
        val previous = chat(id)
        val acceptedQueued = queued && action is ChatAction.Send && !previous.queuePaused && previous.queued.firstOrNull() == action &&
            previous.synced && !previous.busy && previous.pending == null && previous.snapshot?.ready == true
        if (selectedSession != id || !foreground || !chatOnline(tab) ||
            !(acceptedQueued || previous.accepts(action, remote))) return
        if (action is ChatAction.Terminal && (!files(tab).available || files(tab).items.isNotEmpty())) return
        val epoch = remoteConnectionEpoch
        if (action is ChatAction.Send && (!files(tab).available ||
            (!acceptedQueued && action.files != files(tab).items) ||
            action.files.isNotEmpty() && !supportsFiles(tab))) return
        val pause = previous.queued.isNotEmpty() && (action == ChatAction.Release || action is ChatAction.Stop && !queued)
        val next = previous.begin(action).copy(queuePaused = previous.queuePaused || pause)
        chats[id] = next
        // A user action may supersede a poll. Neither an earlier poll nor a
        // reply from an earlier connection can overwrite the newer state.
        worker.execute {
            val result = try {
                check(foreground && (!remote || epoch == remoteConnectionEpoch) &&
                    selectedSession == id && sessions.any { it == tab }) { "对话已切换，操作已取消" }
                val data = chatRequest(tab, action) {
                    foreground && selectedSession == id && (!remote || epoch == remoteConnectionEpoch) &&
                        sessions.any { it == tab } && chats[id]?.sequence == next.sequence
                }
                Result.success(ChatSnapshot.parse(data, tab.remoteId.ifEmpty { id }, remote))
            } catch (e: Exception) { Result.failure(e) }
            main.post {
                val current = chats[id] ?: return@post
                if (current.sequence != next.sequence) return@post
                chats[id] = if (!foreground || remote && epoch != remoteConnectionEpoch) {
                    current.disconnected("正在重新同步")
                } else try {
                    val received = if (remote) current.receiveRemote(result.getOrThrow()) else current.receive(result.getOrThrow())
                    if (received.snapshot?.terminal == true && !remote) {
                        // Same bridge and session ID. No second tab, no input replay.
                        sessions = sessions.map { if (it == tab) it.copy(isChat = false, localConversation = true,
                            conversationDraft = received.draft) else it }
                        chats.remove(id)
                        saveSessions()
                        if (selectedSession == id) terminalRevealVersion++
                        return@post
                    }
                    received.also {
                        val sent = current.pending
                        if (sent != null && received.snapshot?.lastInputId == sent.id) {
                            if (current.queued.firstOrNull()?.id == sent.id) sent.files.forEach { it.source.delete() }
                            else if (sent.files == files(tab).items) clearFiles(tab)
                        }
                    }
                } catch (e: Exception) {
                    if (e is java.net.ConnectException && tab.bridgePort == termux.currentPort) needsProbe = true
                    current.disconnected(safeError(e))
                }
                if (chats[id]?.queued?.isNotEmpty() == true) drainQueuedChat(id)
            }
        }
    }

    fun openRemoteChat(task: RemoteTask) {
        val target = sshTarget?.id ?: return
        if (!task.chat || !task.running || remoteWorkbench?.tasks?.contains(task) != true ||
            remoteWorkbench?.capabilities?.contains("chat-v1") != true) return
        addRemoteChat(target, task.id, task.title, task.workspace, task.client, false)
    }

    private fun addRemoteChat(target: String, id: String, title: String, workspace: String, client: String, claim: Boolean) {
        if (target != sshTarget?.id || id.isBlank()) return
        val tab = sessions.firstOrNull { it.isChat && it.remoteTarget == target && it.remoteId == id }
            ?: TerminalSession("chat-" + java.util.UUID.randomUUID(), title, workspace, client,
                bridgePort = termux.currentPort, remoteTarget = target, remoteId = id, isChat = true)
        if (tab !in sessions) { sessions = sessions + tab; saveSessions() }
        showRemoteTab(tab.id)
        // A new chat was already authorized at launch. Restored chats stay read-only.
        if (claim) performChatAction(tab.id, ChatAction.Claim)
    }

    private var networkSignature = ""
    val historyWorkspace get() = if (localExecution) options.workspace else remoteWorkspace

    private fun remoteRequest(target: String, body: JSONObject): JSONObject =
        termux.request("/remote/$target/rpc", "POST", body, 70000)

    internal fun enrollPhone(phone: PhoneAuth) {
        val target = sshTarget ?: return
        if (phoneWorking || !phone.stillPending(remoteWorkbench?.phoneAuth, null)) return
        phoneFeedback = ""
        verifyRemote("申请绑定手机验证器", phone.origin) {
            submitPhone(target, phone, null) {
                phone.body("enroll").put("key", PhoneKey(target, phone).enrollmentKey())
            }
        }
    }

    internal fun answerLogin(phone: PhoneAuth, request: BrowserRequest, decision: LoginDecision) {
        val target = sshTarget ?: return
        val enrolled = phone.enrolled ?: return
        if (!foreground || busy || phoneWorking || !phone.stillPending(remoteWorkbench?.phoneAuth, request)) return
        val epoch = remoteConnectionEpoch
        val operation = ++phoneOperation
        phoneWorking = true; phoneFeedback = ""
        worker.execute {
            val result = runCatching { PhoneKey(target, phone).signer(enrolled) }
            main.post {
                if (operation != phoneOperation) return@post
                phoneWorking = false
                if (!foreground || epoch != remoteConnectionEpoch || target != sshTarget ||
                    !phone.stillPending(remoteWorkbench?.phoneAuth, request)) return@post
                val signer = result.getOrNull() ?: run {
                    phoneFeedback = "此手机无法使用绑定密钥。请在电脑解除绑定后重新申请。"
                    return@post
                }
                verifyRemote("新浏览器：${decision.label}", "${phone.origin} · ${request.id}", signer) {
                    submitPhone(target, phone, PendingAnswer(request, decision)) {
                        phone.signedAnswer(request, decision, signer)
                    }
                }
            }
        }
    }

    private fun submitPhone(target: SshTarget, phone: PhoneAuth, answer: PendingAnswer?, body: () -> JSONObject) {
        val epoch = remoteConnectionEpoch
        fun valid() = connected && foreground && epoch == remoteConnectionEpoch && target == sshTarget &&
            phone.stillPending(remoteWorkbench?.phoneAuth, answer?.request)
        if (!valid() || phoneWorking) { phoneFeedback = "请求已变化，请重新核对。"; return }
        val operation = ++phoneOperation
        phoneWorking = true
        phoneFeedback = "正在提交到电脑…"
        worker.execute {
            val submitted = runCatching {
                val value = body()
                valid() && remoteRequest(target.id, value).opt("submitted") == true
            }.getOrDefault(false)
            main.post {
                if (operation != phoneOperation) return@post
                if (!submitted || epoch != remoteConnectionEpoch) {
                    phoneWorking = false
                    phoneFeedback = "未确认提交结果，请在电脑核对。不会自动重试。"
                    return@post
                }
                pendingSubmission = PhoneSubmission(phone.origin, phone.hostId, answer)
                phoneFeedback = "已提交，等待电脑确认…"
                refreshRemote()
                main.postDelayed({
                    if (operation == phoneOperation && phoneWorking) {
                        phoneWorking = false; pendingSubmission = null
                        phoneFeedback = "电脑未确认结果，请核对绑定或设备列表。不会自动重试。"
                    }
                }, 12_000)
            }
        }
    }

    private fun sshBody(target: SshTarget) = JSONObject().put("host", target.host).put("user", target.user)
        .put("port", target.port).put("id", target.id).put("platform", target.platform)
        .put("config_port", target.configPort).put("jump", target.jump).put("route", target.route)
        .put("host_key", target.hostKey).put("remember", target.remember)

    fun connectRemote() {
        val target = sshTarget ?: run { error = "请先在运行环境中添加并选择电脑"; return }
        if (target.platform.isBlank()) { error = "手动 SSH 主机请使用服务器启动或普通 SSH"; return }
        if (busy) { notice = "正在准备连接，请等待当前操作完成"; return }
        remoteWantedId = target.id
        remoteAutoRetry = true
        if (!connected) { connectInternal(false) { if (sshTarget == target && foreground) connectRemote() }; return }
        val replaceConnection = forceRemoteReconnect
        forceRemoteReconnect = false
        if (!replaceConnection && remoteWorkbench != null && remoteTarget == target.id) { refreshRemote(); return }
        if (!replaceConnection && remoteConnecting && remoteLoginId.isNotEmpty() && sessions.any { it.id == remoteLoginId && it.exitCode == null }) {
            selectedSession = remoteLoginId; notice = "电脑登录终端已打开，请在终端完成登录"; return
        }
        busy = true; error = ""; remoteMessage = "正在准备 ${target.name} 的 SSH 登录…"
        invalidateRemote()
        val epoch = remoteConnectionEpoch
        remoteOpeningEpoch = epoch
        remoteRetryAt = SystemClock.elapsedRealtime() + 30000
        worker.execute {
            try {
                if (!termux.supportsRuntime()) {
                    main.post {
                        remoteOpeningEpoch = 0; busy = false
                        if (remoteConnectionEpoch == epoch && sshTarget == target) {
                            forceRemoteReconnect = replaceConnection
                            connectInternal(false) { if (sshTarget == target && foreground) connectRemote() }
                        }
                    }; return@execute
                }
                val resolved = resolveRemoteAddress(target, epoch)
                check(remoteConnectionEpoch == epoch && foreground && sshTarget?.id == target.id) { "连接已取消" }
                val value = termux.request("/remote/connect", "POST", JSONObject().put("ssh", sshBody(resolved))
                    .put("replace_connection", replaceConnection), 15000)
                main.post {
                    if (remoteConnectionEpoch != epoch || sshTarget?.id != target.id) return@post
                    if (resolved != target) {
                        val next = sshTargets.map { if (it.id == target.id) resolved else it }
                        store.saveSshTargets(next)
                        sshTargets = next
                        notice = "已核对电脑身份并自动更新局域网地址，原配对保留"
                    }
                    val id = value.getString("id")
                    val duplicateSessions = duplicateLoginSessions(resolved, id)
                    sessions = upsertLoginSession(resolved, id, duplicateSessions)
                    remoteConnecting = true; remoteLoginId = id
                    selectedSession = id; saveSessions(); remoteMessage = "正在连接电脑；如需密码，请在下方电脑登录终端输入"; refreshRemote()
                    duplicateSessions.forEach { stale ->
                        worker.execute { runCatching { termux.request("/sessions/${stale.id}", "DELETE", bridgePort = stale.bridgePort) } }
                    }
                }
            } catch (cause: Exception) { main.post {
                if (remoteConnectionEpoch == epoch && sshTarget?.id == target.id) {
                    remoteWorkbench = null; remoteConnecting = false; remoteMessage = safeError(cause)
                }
            } } finally { main.post { if (remoteOpeningEpoch == epoch) { remoteOpeningEpoch = 0; busy = false } } }
        }
    }

    private fun resolveRemoteAddress(target: SshTarget, epoch: Int): SshTarget {
        // No LAN lookup or fallback for a jump route. The inner SSH client
        // verifies the pinned computer key before it can prompt for a password.
        if (target.jump.isNotEmpty()) return target
        fun verify(host: String, port: Int): JSONObject = termux.request("/remote/verify-address", "POST",
            JSONObject().put("ssh", sshBody(target)).put("host", host).put("port", port), 14000)
        val current = verify(target.host, target.port)
        if (current.optBoolean("verified")) return target.copy(host = current.getString("host"))
        main.post { if (remoteConnectionEpoch == epoch) remoteMessage = "正在局域网自动寻找 ${target.name} 的新地址…" }
        for (candidate in computerDiscovery.find(target)) {
            check(remoteConnectionEpoch == epoch && foreground) { "连接已取消" }
            val checked = verify(candidate.host, candidate.port)
            if (checked.optBoolean("verified")) return target.copy(host = checked.getString("host"), port = candidate.port)
        }
        throw IllegalStateException(if (current.optString("reason") == "identity")
            "原地址的电脑身份已变化，局域网内尚未找到原电脑；原配对保留，请勿向未知主机输入密码"
            else "尚未在局域网找到已配对电脑；请让两端连接同一 Wi-Fi，保持电脑工作台与 SSH 开启，将在前台自动重试")
    }

    fun refreshRemote() {
        val target = sshTarget ?: return
        if (!connected || remoteRefreshing) return
        val epoch = remoteConnectionEpoch
        remoteRefreshing = true
        worker.execute {
            try {
                val status = termux.request("/remote/${target.id}")
                val result = if (status.optBoolean("connected")) RemoteWorkbench.parse(remoteRequest(target.id, JSONObject().put("op", "state"))) else null
                main.post {
                    if (remoteConnectionEpoch != epoch || sshTarget?.id != target.id) return@post
                    if (remoteOpeningEpoch != 0) return@post
                    val loginId = status.optString("login_id")
                    if (loginId.isNotEmpty()) {
                        val duplicates = duplicateLoginSessions(target, loginId)
                        val next = upsertLoginSession(target, loginId, duplicates)
                        if (next.map { it.id } != sessions.map { it.id } || next != sessions) {
                            sessions = next
                            saveSessions()
                            duplicates.forEach { stale ->
                                worker.execute { runCatching { termux.request("/sessions/${stale.id}", "DELETE", bridgePort = stale.bridgePort) } }
                            }
                        }
                    }
                    if (result != null && (remoteWorkbench == null || remoteTarget != target.id)) {
                        scopeEfforts(result.profiles.associate { "ssh:${target.id}:${it.id}" to (it.gateway to it.protocol) })
                        remoteProfile = result.profile; remoteWorkspace = result.workspace; remoteClient = result.client.takeIf { it in result.clients } ?: result.clients.firstOrNull().orEmpty(); remoteModel = result.model
                        remoteCatalog = null; selectedHistory = null
                    }
                    if (result != null) {
                        val active = result.tasks.filter { it.running }.mapTo(mutableSetOf()) { it.id }
                        remoteReads.keys.filter { it.first == target.id && it.second !in active }.forEach(remoteReads::remove)
                        if (remoteScope == "official" && (remoteClient != "codex" || "official-codex" !in result.capabilities)) {
                            remoteScope = "workbench"
                        }
                    }
                    if (remoteWorkbench != null && (result == null || remoteLoginId != loginId)) invalidateRemote()
                    remoteTarget = target.id; remoteWorkbench = result
                    val phone = result?.phoneAuth
                    val submission = pendingSubmission
                    if (phone != null && submission != null && submission.confirmedBy(phone)) {
                        phoneFeedback = submission.answer?.let { "电脑已确认：${it.decision.label} · ${it.request.id}" }.orEmpty()
                        pendingSubmission = null; phoneWorking = false
                    }
                    remoteLoginId = loginId
                    remoteConnecting = status.optString("phase") == "connecting"
                    remoteAutoRetry = result != null || status.optBoolean("retryable") || status.optString("phase") == "idle"
                    remoteMessage = if (result == null) status.optString("error").ifBlank {
                        if (remoteConnecting) "正在连接电脑；请查看下方电脑登录终端，按提示输入密码" else "尚未连接电脑工作台"
                    } else "已连接 ${target.name} · ${result.platform}"
                    if (result != null && notice == "正在打开 SSH。首次连接时请在终端登录电脑账号") notice = remoteMessage
                    if (result == null && !remoteConnecting && remoteWantedId == target.id && foreground && !busy &&
                        (status.optBoolean("retryable") || status.optString("phase") == "idle") &&
                        SystemClock.elapsedRealtime() >= remoteRetryAt) connectRemote()
                }
            } catch (cause: Exception) { main.post { if (remoteConnectionEpoch == epoch && sshTarget?.id == target.id) {
                if (remoteWorkbench != null) invalidateRemote()
                remoteWorkbench = null; remoteConnecting = false; remoteMessage = safeError(cause)
            } } }
            finally { main.post { remoteRefreshing = false } }
        }
    }

    private fun duplicateLoginSessions(target: SshTarget, keepId: String): List<TerminalSession> {
        val title = "电脑登录 · ${target.name}"
        return sessions.filter { session ->
            session.client == "ssh-login" && session.id != keepId &&
                (session.sshTargetId == target.id ||
                    (session.sshTargetId.isEmpty() && session.title == title &&
                        session.workspace == target.destination))
        }
    }

    private fun loginSession(target: SshTarget, id: String): TerminalSession {
        val title = "电脑登录 · ${target.name}"
        val existing = sessions.firstOrNull { it.id == id }
        return existing?.copy(title = title, workspace = target.destination, sshTargetId = target.id,
            bridgePort = termux.currentPort)
            ?: TerminalSession(id, title, target.destination, "ssh-login", bridgePort = termux.currentPort,
                sshTargetId = target.id)
    }

    private fun upsertLoginSession(target: SshTarget, id: String, duplicates: List<TerminalSession>): List<TerminalSession> {
        val duplicateIds = duplicates.mapTo(mutableSetOf()) { it.id }
        val existed = sessions.any { it.id == id }
        val login = loginSession(target, id)
        val next = sessions.mapNotNull { session ->
            when {
                session.id == id -> login
                session.id in duplicateIds -> null
                else -> session
            }
        }.toMutableList()
        if (!existed) next += login
        return next
    }

    fun selectRemoteProfile(id: String) { remoteProfile = id; remoteModel = ""; remoteCatalog = null; loadRemoteModels() }
    fun loadRemoteModels() {
        val target = sshTarget?.id ?: return
        val profile = remoteConfig(remoteProfile) ?: return
        val epoch = remoteConnectionEpoch
        if (busy) return
        busy = true
        worker.execute {
            try {
                val catalog = ModelCatalog.remote(remoteRequest(target, JSONObject().put("op", "models").put("profile_id", profile.id)))
                main.post {
                    if (epoch == remoteConnectionEpoch && sshTarget?.id == target && remoteConfig(remoteProfile) == profile) {
                        remoteCatalog = profile to catalog
                        if (remoteModel.isBlank()) remoteModel = catalog.models.firstOrNull().orEmpty()
                    }
                }
            } catch (cause: Exception) { main.post { error = safeError(cause) } }
            finally { main.post { busy = false } }
        }
    }

    fun launchRemote(action: String = "", source: LocalConversation? = null, chat: Boolean = false) {
        val target = sshTarget?.id ?: return
        val remote = remoteWorkbench ?: return
        if (busy) return
        if (chat && (action.isNotEmpty() || source != null ||
            !supportsChat(remoteClient, scope = remoteScope, host = remote.capabilities))) {
            error = "当前电脑或启动方式不支持新建图形对话"
            return
        }
        // An explicit history row always restores its original configuration on the host.
        val body = if (remoteScope == "official" && !(action == "original" && source != null)) {
            val launch = officialLaunch(remoteClient, remote.capabilities, remoteWorkspace, action)
            if (launch == null || source != null) {
                error = "请在支持官方账号的电脑上新建或恢复 Codex 会话"
                return
            }
            JSONObject(launch)
        } else {
            JSONObject().put("op", "launch").put("client", source?.client ?: remoteClient)
                .put("workspace", source?.workspace ?: remoteWorkspace)
                .put("scope", if (remoteScope == "official") "workbench" else remoteScope)
                .put("history_action", action).apply {
                    if (remoteScope != "official") put("model", remoteModel).put("profile_id", remoteProfile)
                }
        }
        if (remoteScope == "workbench" && remoteWorkbench?.capabilities?.contains("reasoning-effort") == true) {
            // Original history uses its own configuration. A recent-history lookup
            // is resolved on the computer, so never apply an unrelated UI selection.
            val effort = when {
                action == "recent" -> null
                action == "original" && source != null -> remoteSavedEffort(source.client, source.profileId, source.configuredModel)?.let {
                    remoteOptions(source.client, source.profileId, source.configuredModel).effective(it)
                }
                else -> remoteEffortOptions.effective(remoteStartupReasoningEffort)
            }
            if (effort != null) body.put("reasoning_effort", effort)
        }
        if (chat) body.put("chat", true).put("mode", "new")
        if (source != null) body.put("history_ref", source.reference)
        verifyRemote(if (action.isEmpty()) "在电脑上启动任务" else "在电脑上接续任务",
            "${clientLabel(body.getString("client"))} · ${body.optString("workspace")}") {
            launchVerified(target, body, action, chat, remote)
        }
    }

    private fun launchVerified(target: String, body: JSONObject, action: String, chat: Boolean, remote: RemoteWorkbench) {
        val epoch = remoteConnectionEpoch
        val effortOptions = if (action in listOf("", "fork") && body.has("profile_id"))
            remoteOptions(body.getString("client"), body.getString("profile_id"), body.optString("model")) else null
        busy = true; error = ""
        worker.execute {
            try {
                check(foreground && epoch == remoteConnectionEpoch && target == sshTarget?.id) { "连接已切换，未启动任务" }
                val value = remoteRequest(target, body)
                // Restoring history may resolve to an already open desktop chat.
                // Observe that session without taking its owner's input lease.
                if (chat || value.opt("chat") == true) {
                    check(value.opt("chat") == true && "chat-v1" in remote.capabilities) { "电脑未确认图形会话，请检查电脑工作台版本" }
                    val id = value.getString("id")
                    val client = body.getString("client")
                    main.post {
                        if (epoch == remoteConnectionEpoch && foreground) {
                            addRemoteChat(target, id, value.optString("title", clientLabel(client)),
                                value.optString("workspace", body.optString("workspace")), client, claim = chat)
                        }
                    }
                } else attachRemoteInWorker(target, value.getString("id"), epoch, when (action) {
                    "original", "recent" -> "已用电脑原配置恢复对话"
                    "fork" -> "已用当前电脑配置创建独立分支"
                    else -> "已在电脑新建会话"
                }, effortOptions = effortOptions)
                main.post { selectedHistory = null }
            } catch (cause: Exception) { main.post { error = safeError(cause) } }
            finally { main.post { busy = false; refreshRemote() } }
        }
    }

    fun showRemoteTab(id: String) {
        if (sessions.none { it.id == id }) return
        selectedSession = id
        terminalRevealVersion++
    }

    fun attachRemote(id: String, computer: String? = null, observe: Boolean = false) {
        val target = computer ?: sshTarget?.id ?: return
        if (busy || target != sshTarget?.id || !foreground) return
        val task = remoteWorkbench?.tasks?.firstOrNull { it.id == id && it.running && !it.chat } ?: return
        if (observe) {
            if (remoteWorkbench?.capabilities?.contains("observe") == true) attachVerified(target, id, true)
            return
        }
        verifyRemote("接管电脑终端", task.title) {
            if (remoteWorkbench?.tasks?.any { it.id == id && it.running && !it.chat } == true) attachVerified(target, id, false)
            else error = "电脑任务已变化，请刷新后重试。"
        }
    }

    private fun attachVerified(target: String, id: String, observe: Boolean) {
        val epoch = remoteConnectionEpoch
        busy = true; error = ""
        worker.execute {
            try { attachRemoteInWorker(target, id, epoch, observe = observe) }
            catch (cause: Exception) { main.post { error = safeError(cause) } }
            finally { main.post { busy = false } }
        }
    }
    private fun attachRemoteInWorker(target: String, id: String, epoch: Int, resultMessage: String = "已接管电脑会话输入", observe: Boolean = false,
                                     effortOptions: EffortOptions? = null) {
        check(foreground && epoch == remoteConnectionEpoch) { "连接已切换，请重新选择会话" }
        val route = if (observe) "observe" else "attach"
        val row = termux.request("/remote/$target/$route", "POST", JSONObject().put("session_id", id), 70000)
        require(row.getString("remote_id") == id) { "电脑返回的会话不匹配，请刷新后重试" }
        val readOnly = observe || !row.optBoolean("can_write", true)
        val session = TerminalSession(row.getString("id"), row.getString("title"), row.getString("workspace"), row.optString("client", "codex"),
            bridgePort = termux.currentPort, remoteTarget = target, remoteId = row.getString("remote_id"),
            effortOptions = effortOptions ?: ReasoningEffort.options(row.optString("client"), "", ""),
            conversationOpen = readOnly && row.optString("client") == "codex" && remoteWorkbench?.capabilities?.contains("conversation") == true)
        main.post {
            if (!foreground || epoch != remoteConnectionEpoch) return@post
            val old = sessions.firstOrNull { it.remoteTarget == target && it.remoteId == session.remoteId }
            val previous = old?.input ?: session.input
            val input = if (readOnly) TerminalInputState(RemoteControlState.ReadOnly, epoch = previous.epoch + 1, observing = true)
                .snapshot(false, row.optString("control_state")) else previous.claimed()
            sessions = if (old == null) sessions + session.copy(input = input) else sessions.map {
                if (it.id == old.id) it.copy(id = session.id, bridgePort = session.bridgePort, input = input) else it
            }
            showRemoteTab(session.id)
            saveSessions()
            notice = (if (readOnly) "只读查看" else resultMessage) + " · ${session.workspace}"
        }
    }

    fun terminateRemote(id: String) {
        val session = sessions.firstOrNull { it.id == id && it.remoteTarget.isNotEmpty() && it.canWrite } ?: return
        worker.execute {
            try { termux.request("/sessions/$id/terminate", "POST", JSONObject(), 70000, session.bridgePort); main.post { close(id); refreshRemote() } }
            catch (cause: Exception) { main.post { error = safeError(cause) } }
        }
    }

    fun uploadRemoteAttachment(id: String, uri: android.net.Uri) {
        val session = sessions.firstOrNull { it.id == id && it.remoteTarget.isNotEmpty() && it.canWrite } ?: return
        if (selectedSession != id || busy) return
        val uploadId = java.util.UUID.randomUUID().toString()
        busy = true; error = ""; notice = "正在传输附件到电脑"
        worker.execute {
            var pasted = false
            try {
                val resolver = getApplication<Application>().contentResolver
                val name = resolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) it.getString(0) else "attachment"
                } ?: "attachment"
                val bytes = resolver.openInputStream(uri)?.use { input ->
                    val output = java.io.ByteArrayOutputStream()
                    val buffer = ByteArray(65536)
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        require(output.size() + count <= 20 * 1024 * 1024) { "附件不能超过 20 MB" }
                        output.write(buffer, 0, count)
                    }
                    output.toByteArray()
                } ?: throw IllegalStateException("无法读取所选文件")
                require(bytes.isNotEmpty()) { "附件为空" }
                var offset = 0
                while (offset < bytes.size) {
                    check(selectedSession == id && sessions.any { it.id == id && it.canWrite }) { "目标会话或输入控制权已切换，取消插入附件" }
                    val end = minOf(offset + 131072, bytes.size)
                    val result = remoteRequest(session.remoteTarget, JSONObject().put("op", "attachment").put("session_id", session.remoteId)
                        .put("upload_id", uploadId).put("name", name).put("size", bytes.size).put("offset", offset)
                        .put("data", Base64.encodeToString(bytes.copyOfRange(offset, end), Base64.NO_WRAP)))
                    check(result.getInt("received") == end) { "电脑接收的附件长度不一致" }
                    offset = end
                }
                check(selectedSession == id && sessions.any { it.id == id && it.canWrite }) { "目标会话或输入控制权已切换，取消插入附件" }
                remoteRequest(session.remoteTarget, JSONObject().put("op", "attachment-paste").put("session_id", session.remoteId).put("upload_id", uploadId))
                pasted = true
                main.post { notice = "附件已传到电脑并插入当前会话，未自动发送消息" }
            } catch (cause: Exception) { main.post { error = safeError(cause) } }
            finally {
                main.post { busy = false }
                if (!pasted) runCatching { remoteRequest(session.remoteTarget, JSONObject().put("op", "attachment-cancel").put("session_id", session.remoteId).put("upload_id", uploadId)) }
            }
        }
    }
    private val store = ProfileStore(application)
    internal var appearanceMode by mutableStateOf(store.appearance()); private set
    internal fun setAppearance(value: AppearanceMode) {
        runCatching { store.saveAppearance(value) }.onSuccess { appearanceMode = value }.onFailure { error = "无法保存外观设置" }
    }
    val termux = TermuxConnection(application, store)
    private val worker = Executors.newFixedThreadPool(3)
    private val inputWorker = Executors.newSingleThreadExecutor()
    private val timer = Executors.newSingleThreadScheduledExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val computerDiscovery = ComputerDiscovery(application)
    private val connectivity = application.getSystemService(ConnectivityManager::class.java)
    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) { main.post {
            val addresses = properties.linkAddresses.mapNotNull { it.address.hostAddress }
                .filter(ComputerDiscoveryPolicy::isLanAddress).sorted()
            if (addresses.isEmpty()) return@post
            val signature = "${network.networkHandle}:${addresses.joinToString(",")}"
            if (networkSignature.isNotEmpty() && networkSignature != signature) {
                invalidateRemote()
                computerDiscovery.cancel()
                forceRemoteReconnect = true
                remoteRetryAt = 0L
            }
            networkSignature = signature
        } }
        override fun onLost(network: Network) { main.post {
            if (networkSignature.startsWith("${network.networkHandle}:")) {
                invalidateRemote(); computerDiscovery.cancel(); forceRemoteReconnect = true
            }
        } }
    }
    private var polling = false
    @Volatile private var foreground = false
    private var connectionGeneration = 0
    private var pollTask: ScheduledFuture<*>? = null
    private var needsProbe = true
    private var probeAt = 0L
    private var probeFailures = 0
    private var autoBootstrapAttempted = false
    private var bridgeIssue = ""
    private val terminalBridgeRetryAt = mutableMapOf<Int, Long>()
    var profiles by mutableStateOf(store.profiles()); private set
    var vaultSyncStatus by mutableStateOf(buildVaultSyncStatus()); private set
    var vaultSyncBusy by mutableStateOf(false); private set
    var sshTargets by mutableStateOf(store.sshTargets()); private set
    var options by mutableStateOf(store.options()); private set
    var showAgentPermissions by mutableStateOf(false)
    var showTools by mutableStateOf(false)
    var toolsBusy by mutableStateOf(false); private set
    var toolsMessage by mutableStateOf(""); private set

    fun manageTools(client: String, environment: String, payload: JSONObject?, completed: (JSONObject) -> Unit) {
        if (!connected || toolsBusy) { toolsMessage = "请先连接 Termux，或等待当前工具操作完成"; return }
        toolsBusy = true
        toolsMessage = "正在读取所选环境；虚拟机未运行时需要启动"
        val requestPayload = payload?.let { JSONObject(it.toString()).put("client", client).put("environment", environment) }
        fun performRequest(allowRecovery: Boolean) { worker.execute {
            try {
                if (!termux.supportsRuntime()) {
                    check(allowRecovery) { "桥接升级后仍不兼容，请重新连接 Termux" }
                    main.post { connectInternal(false, onFailed = { reason -> toolsBusy = false; toolsMessage = reason }) { performRequest(false) } }
                    return@execute
                }
                val body = requestPayload
                val path = if (body == null) "/tools?client=$client&environment=$environment" else "/tools"
                val result = termux.request(path, if (body == null) "GET" else "POST", body, 60000)
                main.post { toolsBusy = false; toolsMessage = if (body == null) "配置已载入；连接和模型能力尚未验证" else "已保存到私有目录；只影响后续会话"; completed(result) }
            } catch (failure: Exception) { main.post { toolsBusy = false; toolsMessage = failure.message ?: "工具操作失败" } }
        } }
        performRequest(true)
    }

    private val agyProtocols = mutableStateMapOf<String, String>()
    val agyProtocol get() = agyProtocols[options.profileId] ?: store.agyProtocol(options.profileId)
    fun chooseAgyProtocol(value: String) {
        store.saveAgyProtocol(options.profileId, value)
        agyProtocols[options.profileId] = value
    }
    var installClients by mutableStateOf(setOf("codex", "claude"))
    fun saveAgentPermissions(codex: String, claude: String, agy: String = options.agyPermission) {
        require(codex in listOf("restricted", "standard", "full", "dangerous") && claude in listOf("standard", "full", "dangerous"))
        updateOptions(options.copy(codexPermission = codex, claudePermission = claude, agyPermission = agy, permissionsReviewed = true))
        showAgentPermissions = false
        notice = "已保存权限设置；之后新建、恢复和分支的本地会话使用此设置"
    }
    var history by mutableStateOf(emptyList<LocalConversation>()); private set
    var historyProjects by mutableStateOf(emptyList<HistoryProject>()); private set
    private var reasoningPreferences by mutableStateOf(store.loadReasoningPreferences())
    private fun scopeEfforts(routes: Map<String, Pair<String, String>>) {
        val next = ReasoningEffort.scoped(reasoningPreferences, routes)
        if (next == reasoningPreferences) return
        reasoningPreferences = next
        runCatching { store.saveReasoningPreferences(next) }.onFailure { error = "无法保存思考强度设置" }
    }
    private fun savedEffort(client: String, profile: String, model: String, gateway: String, protocol: String = "openai") =
        reasoningPreferences[ReasoningEffort.key(client, profile, model, gateway, protocol)]
    private fun remoteKey(client: String, id: String, model: String): String {
        val config = remoteConfig(id)
        return ReasoningEffort.key(client, "ssh:${sshTarget?.id}:$id", model, config?.gateway.orEmpty(), config?.protocol ?: "openai")
    }
    private fun remoteSavedEffort(client: String, id: String, model: String) = reasoningPreferences[remoteKey(client, id, model)]
    private fun remoteOptions(client: String, id: String, model: String): EffortOptions {
        val config = remoteConfig(id)
        val levels = remoteCatalog?.takeIf { it.first == config }?.second?.efforts?.get(model)
        return ReasoningEffort.options(client, config?.gateway.orEmpty(), model, levels)
    }
    val startupEffortOptions get() = ReasoningEffort.options(options.client, profile?.gateway.orEmpty(), options.model, profile?.effortLevels?.get(options.model))
    val remoteEffortOptions get() = remoteOptions(remoteClient, remoteProfile, remoteModel)
    val startupReasoningEffort get() = savedEffort(options.client, options.profileId, options.model, profile?.gateway.orEmpty(), agyProtocol) ?: "default"
    val remoteStartupReasoningEffort get() = remoteSavedEffort(remoteClient, remoteProfile, remoteModel) ?: "default"
    fun setStartupReasoningEffort(value: String) = saveReasoning(ReasoningEffort.key(options.client, options.profileId, options.model, profile?.gateway.orEmpty(), agyProtocol), startupEffortOptions, value)
    fun setRemoteStartupReasoningEffort(value: String) = saveReasoning(remoteKey(remoteClient, remoteProfile, remoteModel), remoteEffortOptions, value)
    private fun saveReasoning(key: String, options: EffortOptions, value: String) {
        if (value !in options.levels) return
        val next = reasoningPreferences + (key to value)
        runCatching { store.saveReasoningPreferences(next) }.onSuccess { reasoningPreferences = next }.onFailure { error = "无法保存思考强度设置" }
    }
    fun insertReasoningCommand(id: String, value: String): Boolean {
        val session = sessions.firstOrNull { it.id == id } ?: return false
        val command = ReasoningEffort.command(session.client, value)
        if(selectedSession != id || !session.canWrite || session.exitCode != null || command == null || value !in session.effortOptions.levels) {
            error = "目标终端已切换、结束或没有输入控制权"; return false
        }
        send(id, "\u001b[200~$command\u001b[201~")
        notice = "已填入 $command；确认输入框内容后按回车，生效情况由 CLI 确认"
        return true
    }
    var historyLoading by mutableStateOf(false); private set
    var historyError by mutableStateOf(""); private set
    var historyArchiving by mutableStateOf(""); private set
    var historyMutating by mutableStateOf(""); private set
    val canArchiveHistory get() = localExecution || remoteWorkbench?.capabilities?.contains("history-archive") == true
    val canArchiveHistoryProjects get() = localExecution || remoteWorkbench?.capabilities?.contains("history-project-archive") == true
    val canManageHistoryProjects get() = localExecution || remoteWorkbench?.capabilities?.contains("history-projects") == true
    var selectedHistory by mutableStateOf<LocalConversation?>(null); private set
    var sessions by mutableStateOf(emptyList<TerminalSession>()); private set
    private var activeTabId by mutableStateOf("")
    var selectedSession: String
        get() = activeTabId
        set(value) {
            activeTabId = value
            store.activeTab = value
        }
    var busy by mutableStateOf(false); private set
    var loadingModels by mutableStateOf(false); private set
    var connected by mutableStateOf(false); private set
    var bridgeReconnecting by mutableStateOf(false); private set
    var notice by mutableStateOf(""); private set
    var error by mutableStateOf(""); private set
    var usage by mutableStateOf(UsageSummary()); private set
    var usageLoading by mutableStateOf(false); private set
    var usageError by mutableStateOf(""); private set
    var environmentRevision by mutableStateOf(0); private set
    var runtimeStage by mutableStateOf("尚未检查本地 Agent 环境"); private set
    var runtimeLog by mutableStateOf(""); private set
    var runtimeClientSteps by mutableStateOf<Map<String, String>>(emptyMap()); private set
    var runtimeInstallEnvironment by mutableStateOf(""); private set
    var runtimeState by mutableStateOf("idle"); private set
    var runtimeEnvironment by mutableStateOf(store.runtimeEnvironment()); private set
    var runtimeEnvironmentsKnown by mutableStateOf(false); private set
    var debianInstalled by mutableStateOf(false); private set
    var localAgentSupported by mutableStateOf(true); private set
    var deviceArchitecture by mutableStateOf(""); private set
    var vmInstalled by mutableStateOf(false); private set
    var vmSupported by mutableStateOf(true); private set
    var vmArchitecture by mutableStateOf(""); private set
    var vmAcceleration by mutableStateOf("tcg"); private set
    var vmState by mutableStateOf("stopped"); private set
    var vmBusy by mutableStateOf(false); private set
    private var runtimePollAt = 0L
    private var usagePollAt = 0L
    private var runtimePolling = false
    val runtimeInstalling get() = runtimeState == "running"
    val profile get() = profiles.firstOrNull { it.id == options.profileId }
    val sshTarget get() = sshTargets.firstOrNull { it.id == options.executionId }
    val localExecution get() = options.executionId == "local"
    val executionName get() = if (localExecution) {
        if (!localAgentSupported) "手机本地 · Shell" else "手机本地 · " + if (runtimeEnvironment == "vm") "Linux VM" else "Debian"
    } else sshTarget?.label ?: "请选择电脑"

    init {
        scopeEfforts(profiles.associate { it.id to (it.gateway to store.agyProtocol(it.id)) })
        sessions = store.sessionRows().let { rows -> (0 until rows.length()).mapNotNull { index ->
            runCatching { rows.getJSONObject(index).let { TerminalSession(it.getString("id"), it.getString("title"), it.getString("workspace"), it.getString("client"), bridgePort = it.optInt("bridge_port", termux.currentPort), restoredOutputPending = true,
                isChat = it.optBoolean("chat"), localConversation = it.optBoolean("conversation"),
                localEnvironment = it.optString("local_environment"),
                remoteTarget = it.optString("remote_target"), remoteId = it.optString("remote_id"), sshTargetId = it.optString("ssh_target_id"),
                input = if (it.optString("remote_target").isEmpty()) TerminalInputState() else TerminalInputState().locked()) } }.getOrNull()
        } }
        selectedSession = restoredTab(sessions.map { it.id }, store.activeTab)
        if (!localExecution && sessions.any { it.client == "ssh-login" }) remoteWantedId = options.executionId
        runCatching { connectivity?.registerDefaultNetworkCallback(networkCallback) }
    }

    fun setForeground(value: Boolean) {
        if (foreground == value) return
        foreground = value
        if (!value) {
            sessions.filter { it.isChat && it.remoteTarget.isEmpty() }.forEach { chats[it.id] = chat(it.id).disconnected("") }
            lockRemoteInput()
            computerDiscovery.cancel(); remoteConnectionEpoch++
        }
        if (value) autoBootstrapAttempted = false
        connectionGeneration++
        needsProbe = true
        probeAt = 0L
        bridgeReconnecting = value && termux.configured
        pollTask?.cancel(false)
        pollTask = if (value) timer.scheduleWithFixedDelay({ main.post { poll() } }, 0, 250, TimeUnit.MILLISECONDS) else null
    }

    private fun bridgeRecovered() {
        val wasRecovering = bridgeReconnecting || !connected
        connected = true
        bridgeReconnecting = false
        needsProbe = false
        probeFailures = 0
        probeAt = 0L
        if (error == bridgeIssue || error.startsWith("终端输入未送达：")) error = ""
        bridgeIssue = ""
        if (wasRecovering) notice = if (sessions.isEmpty()) "本地桥接已连接" else "已恢复原终端连接"
        if (wasRecovering) refreshUsage()
    }

    private fun bridgeUnavailable() {
        if (connected) invalidateRemote()
        connected = false
        needsProbe = true
        bridgeReconnecting = true
        probeFailures++
        probeAt = SystemClock.elapsedRealtime() + when (probeFailures) { 1 -> 1000L; 2 -> 2000L; 3 -> 4000L; else -> 8000L }
        if (probeFailures >= 3) {
            bridgeIssue = "暂时无法连接 Termux 桥接，正在自动重试；原终端标签已保留。若 Termux 已被系统终止，任务无法自动恢复。"
            if (error.isBlank() || error == bridgeIssue) error = bridgeIssue
            // After a reboot the saved endpoint may be gone. Start the bridge
            // once per foreground visit; never replace a task or kill Termux.
            if (!autoBootstrapAttempted && !busy && termux.permitted() && termux.version() != null) {
                autoBootstrapAttempted = true
                connectInternal(false)
            }
        }
    }

    fun message(value: String) { notice = value; error = "" }
    fun environmentChanged() { environmentRevision++ }
    fun updateOptions(value: TaskOptions) {
        val workspaceChanged = value.workspace != options.workspace
        val next = if (value.mode == "resume" && (value.executionId != "local"
                || (runtimeEnvironment != "vm" && (value.client != selectedHistory?.client || workspaceChanged))))
            value.copy(mode = "new") else value
        if (next.mode != "resume") selectedHistory = null
        if (workspaceChanged) history = emptyList()
        options = next
        store.saveOptions(if (next.mode == "resume") next.copy(mode = "new") else next)
    }

    private fun readHistory(directory: String?, client: String? = null, includeArchived: Boolean = false): List<LocalConversation> {
        val query = if (directory == null) "scope=all" else
            "workspace=" + java.net.URLEncoder.encode(directory, Charsets.UTF_8.name())
        val rows = termux.request("/history?$query" + (client?.let { "&client=$it" } ?: "") + (if(includeArchived) "&archive=all" else ""), timeout = 15000)
            .getJSONArray("sessions")
        return (0 until rows.length()).map { index ->
            val row = rows.getJSONObject(index)
            LocalConversation(row.getString("id"), row.getString("history_ref"), row.getString("client"),
                row.getString("title"), row.getString("workspace"), row.getString("model"),
                row.getString("profile_id"), row.getLong("updated_at"), row.optString("preview"),
                row.optString("configured_model", row.getString("model")), row.optString("gateway"), row.optBoolean("archived"),
                row.optString("project_id").takeUnless { row.isNull("project_id") || it.isBlank() }, row.optString("project_path"), row.optBoolean("custom_title"))
        }
    }

    fun refreshHistory(allProjects: Boolean = false) {
        if (historyLoading) return
        historyLoading = true
        history = emptyList()
        historyError = ""
        val remote = sshTarget?.id
        val directory = if (allProjects) null else historyWorkspace
        worker.execute {
            val result = runCatching { if (remote == null) readHistory(directory, includeArchived = true) else {
                val value = remoteRequest(remote, JSONObject().put("op", "history").put("workspace", directory ?: "").put("include_archived", true))
                val rows = value.getJSONArray("sessions")
                (0 until rows.length()).map { index -> val row = rows.getJSONObject(index)
                    LocalConversation(row.getString("id"), row.getString("history_ref"), row.getString("client"), row.getString("title"),
                        row.getString("workspace"), row.getString("model"), row.getString("profile_id"), row.getLong("updated_at"),
                        row.optString("preview"), row.optString("configured_model", row.getString("model")), row.optString("gateway"), row.optBoolean("archived"),
                        row.optString("project_id").takeUnless { row.isNull("project_id") || it.isBlank() }, row.optString("project_path"), row.optBoolean("custom_title"))
                }
            } }
            main.post {
                result.onSuccess { rows -> if (sshTarget?.id == remote && (directory == null || historyWorkspace == directory)) history = rows }
                    .onFailure { historyError = if (remote == null) "无法读取本地历史，请在运行环境页重新连接 Termux" else it.message ?: "无法读取电脑历史" }
                historyLoading = false
            }
        }
    }

    private fun parseHistoryProjects(value: JSONObject): List<HistoryProject> {
        val rows = value.optJSONArray("projects") ?: JSONArray()
        return (0 until rows.length()).mapNotNull { index ->
            rows.optJSONObject(index)?.let { row ->
                val id = row.optString("id")
                val name = row.optString("name")
                if (id.isBlank() || name.isBlank()) null else HistoryProject(id, name, row.optString("parent_id").takeUnless { row.isNull("parent_id") || it.isBlank() },
                    row.optBoolean("archived"), row.optBoolean("parent_archived"))
            }
        }
    }

    fun refreshHistoryProjects() {
        if (!canManageHistoryProjects) return
        val remote = sshTarget?.id
        worker.execute {
            val result = runCatching {
                if (remote == null) parseHistoryProjects(termux.request("/history/projects?archive=all"))
                else parseHistoryProjects(remoteRequest(remote, JSONObject().put("op", "history-projects").put("include_archived", true)))
            }
            main.post {
                if (sshTarget?.id == remote) result.onSuccess { historyProjects = it }
                    .onFailure { historyError = it.message ?: "无法读取历史项目" }
            }
        }
    }

    private fun projectPath(projectId: String?): String {
        if (projectId == null) return ""
        val projects = historyProjects.associateBy { it.id }
        val names = mutableListOf<String>()
        val seen = mutableSetOf<String>()
        var current = projectId
        while (current != null && seen.add(current)) {
            val project = projects[current] ?: break
            names += project.name
            current = project.parentId
        }
        return names.asReversed().joinToString(" / ")
    }

    fun renameHistory(entry: LocalConversation, title: String) {
        val clean = title.trim()
        if (clean.isBlank()) { historyError = "会话名称不能为空"; return }
        if (historyMutating.isNotEmpty()) return
        historyMutating = entry.reference
        worker.execute {
            val result = runCatching {
                val payload = JSONObject().put("history_ref", entry.reference).put("title", clean)
                if (sshTarget?.id == null) termux.request("/history/rename", "POST", payload)
                else remoteRequest(sshTarget!!.id, payload.put("op", "history-rename"))
            }
            main.post {
                result.onSuccess {
                    history = history.map { if (it.reference == entry.reference) it.copy(title = clean, customTitle = true) else it }
                    notice = "已重命名会话"
                }.onFailure { historyError = it.message ?: "会话重命名失败" }
                historyMutating = ""
            }
        }
    }

    fun assignHistoryProject(entry: LocalConversation, projectId: String?) {
        if (!canManageHistoryProjects || historyMutating.isNotEmpty()) return
        historyMutating = entry.reference
        worker.execute {
            val result = runCatching {
                val payload = JSONObject().put("history_ref", entry.reference)
                    .put("project_id", projectId ?: JSONObject.NULL)
                if (sshTarget?.id == null) termux.request("/history/project", "POST", payload.put("action", "assign"))
                else remoteRequest(sshTarget!!.id, payload.put("op", "history-project-assign"))
            }
            main.post {
                result.onSuccess {
                    history = history.map { if (it.reference == entry.reference) it.copy(projectId = projectId, projectPath = projectPath(projectId)) else it }
                    notice = if (projectId == null) "已移出项目" else "已归类到项目"
                }.onFailure { historyError = it.message ?: "会话归类失败" }
                historyMutating = ""
            }
        }
    }

    fun createHistoryProject(name: String, parentId: String? = null) {
        val clean = name.trim()
        if (clean.isBlank()) { historyError = "项目名称不能为空"; return }
        if (!canManageHistoryProjects || historyMutating.isNotEmpty()) return
        historyMutating = "project-create"
        worker.execute {
            val result = runCatching {
                val payload = JSONObject().put("name", clean).put("parent_id", parentId ?: JSONObject.NULL)
                val value = if (sshTarget?.id == null) termux.request("/history/project", "POST", payload.put("action", "create"))
                    else remoteRequest(sshTarget!!.id, payload.put("op", "history-project-create"))
                val project = value.optJSONObject("project") ?: value
                HistoryProject(project.getString("id"), project.getString("name"), project.optString("parent_id").takeUnless { project.isNull("parent_id") || it.isBlank() })
            }
            main.post {
                result.onSuccess { historyProjects = historyProjects + it; notice = "已创建项目" }
                    .onFailure { historyError = it.message ?: "创建项目失败" }
                historyMutating = ""
            }
        }
    }

    fun renameHistoryProject(project: HistoryProject, name: String) {
        val clean = name.trim()
        if (clean.isBlank()) { historyError = "项目名称不能为空"; return }
        if (!canManageHistoryProjects || historyMutating.isNotEmpty()) return
        historyMutating = project.id
        worker.execute {
            val result = runCatching {
                val payload = JSONObject().put("project_id", project.id).put("name", clean)
                if (sshTarget?.id == null) termux.request("/history/project", "POST", payload.put("action", "rename"))
                    else remoteRequest(sshTarget!!.id, payload.put("op", "history-project-rename"))
                project.copy(name = clean)
            }
            main.post {
                result.onSuccess { updated ->
                    historyProjects = historyProjects.map { if (it.id == updated.id) updated else it }
                    history = history.map { if (it.projectId == updated.id) it.copy(projectPath = projectPath(updated.id)) else it }
                    notice = "已重命名项目"
                }.onFailure { historyError = it.message ?: "项目重命名失败" }
                historyMutating = ""
            }
        }
    }

    fun setProjectArchived(project: HistoryProject, archived: Boolean) {
        if (!canArchiveHistoryProjects || historyMutating.isNotEmpty()) return
        val remote = sshTarget?.id
        historyMutating = project.id
        historyError = ""
        worker.execute {
            val result = runCatching {
                val payload = JSONObject().put("project_id", project.id).put("archived", archived)
                if (remote == null) termux.request("/history/project", "POST", payload.put("action", "archive"))
                else remoteRequest(remote, payload.put("op", "history-project-archive"))
            }
            main.post {
                historyMutating = ""
                if (sshTarget?.id == remote) result.onSuccess { refreshHistoryProjects() }
                    .onFailure { historyError = it.message ?: "更新项目归档失败" }
            }
        }
    }

    fun deleteHistoryProject(project: HistoryProject) {
        if (!canManageHistoryProjects || historyMutating.isNotEmpty()) return
        historyMutating = project.id
        worker.execute {
            val result = runCatching {
                val payload = JSONObject().put("project_id", project.id)
                if (sshTarget?.id == null) termux.request("/history/project", "POST", payload.put("action", "delete"))
                else remoteRequest(sshTarget!!.id, payload.put("op", "history-project-delete"))
            }
            main.post {
                result.onSuccess {
                    historyProjects = historyProjects.filterNot { it.id == project.id }
                    history = history.map { if (it.projectId == project.id) it.copy(projectId = null, projectPath = "") else it }
                    notice = "已删除项目"
                }.onFailure { historyError = it.message ?: "删除项目失败" }
                historyMutating = ""
            }
        }
    }

    fun archiveHistory(entry: LocalConversation) {
        if(historyArchiving.isNotEmpty() || historyLoading || !canArchiveHistory) return
        historyArchiving = entry.reference
        historyError = ""
        val remote = sshTarget?.id
        val archived = !entry.archived
        worker.execute {
            val result = runCatching {
                val payload = JSONObject().put("history_ref", entry.reference).put("history_id", entry.id)
                    .put("client", entry.client).put("archived", archived)
                if(remote == null) termux.request("/history/archive", "POST", payload)
                else remoteRequest(remote, payload.put("op", "history-archive"))
            }
            main.post {
                if(sshTarget?.id == remote) result.onSuccess {
                    history = history.map { if(it.reference == entry.reference) it.copy(archived = archived) else it }
                    notice = if(archived) "已归档；可在“已归档”中查找和取消归档" else "已取消归档"
                }.onFailure { historyError = it.message ?: "归档失败，请确认已更新运行环境与电脑工作台" }
                historyArchiving = ""
            }
        }
    }

    fun restoreRecentInProject() {
        if (!connected || busy || !localExecution || runtimeEnvironment != "debian") return
        val snapshot = options
        if (snapshot.workspace.isBlank()) { error = "请先选择项目目录"; return }
        busy = true
        worker.execute {
            val result = runCatching { readHistory(snapshot.workspace, snapshot.client).firstOrNull() }
            main.post {
                busy = false
                if (!localExecution || runtimeEnvironment != "debian" || options.workspace != snapshot.workspace || options.client != snapshot.client) return@post
                result.onSuccess { entry ->
                    if (entry == null) error = "当前项目暂无该客户端的对话可恢复"
                    else restoreOriginal(entry)
                }.onFailure { error = safeError(it as? Exception ?: Exception()) }
            }
        }
    }

    fun restoreOriginal(entry: LocalConversation) {
        if (localExecution) launch(original = entry) else launchRemote("original", entry)
    }

    fun chooseHistory(entry: LocalConversation) {
        selectedHistory = entry
        if (!localExecution) { remoteClient = entry.client; return }
        updateOptions(options.copy(executionId = "local", client = entry.client, mode = "resume"))
    }
    fun saveSshTarget(name: String, host: String, user: String, port: String, done: () -> Unit) {
        runCatching { saveComputer(SshTargetPolicy.validate(name, host, user, port), done) }
            .onFailure { error = it.message ?: "无法保存电脑" }
    }

    fun importSshConnection(code: String, remember: Boolean, jump: String, done: () -> Unit) {
        runCatching { saveComputer(SshTargetPolicy.connectionCode(code, remember, jump), done) }
            .onFailure { error = it.message ?: "无法读取连接码" }
    }

    private fun saveComputer(info: SshTarget, done: () -> Unit) {
        val existing = sshTargets.firstOrNull { SshTargetPolicy.sameComputer(it, info) }
        val target = if (existing == null) info else info.copy(id = existing.id)
        val next = sshTargets.filterNot { it.id == target.id } + target
        store.saveSshTargets(next)
        sshTargets = next
        if (existing != null && existing.route != info.route) forceRemoteReconnect = true
        selectExecutionLocation(target.id)
        message(if (target.platform.isEmpty()) "电脑已保存，首次连接请核对主机指纹" else "电脑已添加，可回工作区连接")
        done()
    }
    fun removeSshTarget(id: String) {
        val target = sshTargets.firstOrNull { it.id == id } ?: return
        if (busy) return
        if (target.platform.isNotEmpty()) {
            busy = true
            error = ""
            worker.execute {
                try {
                    if (!termux.supportsRuntime()) {
                        main.post { busy = false; connectInternal(false) { removeSshTarget(id) } }
                        return@execute
                    }
                    termux.request("/ssh-pairing/$id", "DELETE")
                    main.post { busy = false; removeComputer(id) }
                } catch (failure: Exception) {
                    main.post { busy = false; error = failure.message ?: "无法删除手机配对" }
                }
            }
        } else {
            removeComputer(id)
        }
    }

    private fun removeComputer(id: String) {
        runCatching {
            val next = sshTargets.filterNot { it.id == id }
            store.saveSshTargets(next); sshTargets = next
            if (options.executionId == id) updateOptions(options.copy(executionId = "local"))
            message("电脑已移除")
        }.onFailure { error = "电脑配置删除失败" }
    }
    fun chooseProfile(id: String) {
        if (id == options.profileId) return
        val next = profiles.firstOrNull { it.id == id } ?: return
        updateOptions(options.copy(profileId = id, model = next.models.firstOrNull { it == options.model } ?: next.models.firstOrNull().orEmpty()))
    }

    fun saveProfile(name: String, address: String, key: String, validate: Boolean, allowInsecureLan: Boolean, modelCatalogUrl: String = "", done: () -> Unit) {
        if (busy) return
        busy = true; error = ""
        worker.execute {
            try {
                require(name.isNotBlank() && name.length <= 80 && key.isNotBlank() && key.length <= 4096 && key.trim().none { it.isWhitespace() || it.isISOControl() }) { "请填写名称和完整调用 Key" }
                val gateway = GatewayPolicy.normalize(address, allowInsecureLan)
                val catalogUrl = GatewayPolicy.normalizeCatalogUrl(modelCatalogUrl, allowInsecureLan)
                var catalogNotice = if (validate) "" else "已跳过模型列表读取；Key 和模型尚未验证，请手动填写模型 ID"
                val catalog = if (validate) try { GatewayClient.catalog(gateway, key.trim(), catalogUrl, allowInsecureLan) }
                    catch (cause: ModelCatalogUnavailable) { catalogNotice = cause.message.orEmpty(); ModelCatalog() } else ModelCatalog()
                val models = catalog.models
                val created = KeyProfile(name = name.trim(), gateway = gateway, models = models, allowInsecureLan = allowInsecureLan, modelCatalogUrl = catalogUrl, effortLevels = catalog.efforts)
                store.saveSecret(created.id, key.trim())
                main.post {
                    try {
                        val next = profiles + created
                        store.saveProfiles(next); profiles = next
                        runCatching { store.noteProfileSyncChanged(created.id) }
                        updateOptions(options.copy(profileId = created.id, model = models.firstOrNull().orEmpty()))
                        notice = "配置已保存；" + (catalogNotice.ifBlank { if (models.isEmpty()) "模型列表为空，请手动填写模型 ID" else "读取到 ${models.size} 个模型" })
                        done()
                    } catch (_: Exception) { store.removeSecret(created.id); error = "配置写入失败，未添加调用配置" }
                    busy = false
                }
            } catch (cause: Exception) { main.post { busy = false; error = safeError(cause) } }
        }
    }

    fun replaceProfileKey(profile: KeyProfile, key: String, done: () -> Unit) {
        if (busy) return
        error = ""
        val value = key.trim()
        if (value.isEmpty() || value.length > 4096 || value.any { it.isWhitespace() || it.isISOControl() }) {
            error = "请填写完整调用 Key"; return
        }
        if (profiles.none { it.id == profile.id && it.gateway == profile.gateway }) {
            error = "配置已更改，请重新打开后保存"; return
        }
        busy = true
        worker.execute {
            val saved = runCatching { store.saveSecret(profile.id, value) }.isSuccess
            main.post {
                busy = false
                if (saved) {
                    profiles = profiles.map { if (it.id == profile.id) it.copy(effortLevels = emptyMap()) else it }
                    runCatching { store.saveProfiles(profiles) }.onFailure { error = "请刷新模型列表以更新推理档位" }
                    runCatching { store.noteProfileSyncChanged(profile.id) }
                    notice = "调用 Key 已更换，已运行终端不受影响。"; done()
                }
                else error = "无法保存加密密钥"
            }
        }
    }

    fun updateProfileConnection(id: String, name: String, address: String, modelCatalogUrl: String, validate: Boolean, allowInsecureLan: Boolean, done: () -> Unit) {
        if(busy) return
        if (name.isBlank() || name.trim().length > 80) { error = "请填写有效的配置名称"; return }
        val previous = profiles.find { it.id == id } ?: return
        busy = true; error = ""
        worker.execute {
            try {
                val gateway = GatewayPolicy.normalize(address, allowInsecureLan)
                val catalogUrl = GatewayPolicy.normalizeCatalogUrl(modelCatalogUrl, allowInsecureLan)
                var catalogNotice = if(validate) "" else "已跳过模型列表读取；连接尚未验证"
                val catalog = if(validate) try { GatewayClient.catalog(gateway, store.secret(id), catalogUrl, allowInsecureLan) }
                    catch(cause: ModelCatalogUnavailable) { catalogNotice = cause.message.orEmpty(); ModelCatalog() } else ModelCatalog()
                main.post {
                    try {
                        val current = profiles.find { it.id == id } ?: throw IllegalStateException("调用配置已删除")
                        check(current.gateway == previous.gateway && current.modelCatalogUrl == previous.modelCatalogUrl) { "连接设置已更改，请重新打开后保存" }
                        val updated = current.copy(name = name.trim(), gateway = gateway, modelCatalogUrl = catalogUrl, models = catalog.models, allowInsecureLan = allowInsecureLan, effortLevels = catalog.efforts)
                        val next = profiles.map { if(it.id == id) updated else it }
                        store.saveProfiles(next); profiles = next
                        runCatching { store.noteProfileSyncChanged(id) }
                        notice = "连接设置已保存；已运行终端保留原配置。" + catalogNotice
                        done()
                    } catch(cause: Exception) { error = safeError(cause) }
                    busy = false
                }
            } catch(cause: Exception) { main.post { busy = false; error = safeError(cause) } }
        }
    }

    fun removeProfile(id: String) {
        val next = profiles.filterNot { it.id == id }
        runCatching { store.saveProfiles(next) }.onFailure { error = "无法删除调用配置"; return }
        profiles = next; store.removeSecret(id)
        runCatching { store.noteProfileSyncDeleted(id) }
        if (options.profileId == id) updateOptions(options.copy(profileId = next.firstOrNull()?.id.orEmpty(), model = ""))
    }

    private fun buildVaultSyncStatus(): VaultSyncStatus {
        val s = store.vaultSyncSettings()
        val connected = when (s.provider) {
            "github_gist" -> s.githubLogin.isNotBlank() && store.hasSecret(VAULT_SECRET_GITHUB_TOKEN)
            "webdav" -> s.webdavUrl.isNotBlank()
            else -> false
        }
        return VaultSyncStatus(
            connected = connected,
            provider = s.provider,
            githubLogin = s.githubLogin,
            gistId = s.gistId,
            webdavUrl = s.webdavUrl,
            webdavUser = s.webdavUser,
            allowInsecureLan = s.allowInsecureLan,
            hasPassphrase = store.hasSecret(VAULT_SECRET_PASSPHRASE),
            lastSyncedAt = s.lastSyncedAt,
            lastSyncSummary = s.lastSyncSummary,
            syncedRouteCount = store.syncedRoutes().size,
        )
    }

    private fun collectLocalVaultPayload(settings: VaultSyncSettings): VaultPayload {
        val now = System.currentTimeMillis() / 1000L
        val localProfiles = store.profiles().map { p ->
            SyncedProfile(
                id = p.id,
                name = p.name,
                gateway = p.gateway,
                modelCatalogUrl = p.modelCatalogUrl,
                apiKey = store.optionalSecret(p.id).orEmpty(),
                updatedAt = settings.profileTimestamps[p.id] ?: now,
            )
        }
        val localRoutes = store.syncedRoutes().map { r ->
            val copy = JSONObject(r.toString())
            val id = copy.optString("id")
            if (copy.optLong("updated_at", 0L) == 0L && id.isNotEmpty()) {
                copy.put("updated_at", settings.routeTimestamps[id] ?: now)
            }
            copy
        }
        return VaultPayload(
            schema = 1,
            updatedAt = now,
            profiles = localProfiles,
            routes = localRoutes,
            deletedProfiles = settings.deletedProfiles,
            deletedRoutes = settings.deletedRoutes,
        )
    }

    private fun applyMergedVaultPayload(merged: VaultPayload, settings: VaultSyncSettings): Pair<List<KeyProfile>, VaultSyncSettings> {
        val now = System.currentTimeMillis() / 1000L
        val existingById = store.profiles().associateBy { it.id }
        val nextProfiles = mutableListOf<KeyProfile>()
        val nextProfileTs = linkedMapOf<String, Long>()
        val keptIds = mutableSetOf<String>()

        for (sp in merged.profiles) {
            val cleanId = sp.id.trim()
            val cleanName = sp.name.trim()
            if (cleanId.isEmpty() || cleanName.isEmpty()) continue
            val allowLan = existingById[cleanId]?.allowInsecureLan ?: sp.gateway.startsWith("http://")
            val gateway = runCatching { GatewayPolicy.normalize(sp.gateway, allowLan) }.getOrNull() ?: continue
            val catalogUrl = runCatching { GatewayPolicy.normalizeCatalogUrl(sp.modelCatalogUrl, allowLan) }.getOrDefault("")
            if (sp.apiKey.trim().isNotEmpty()) {
                store.saveSecret(cleanId, sp.apiKey.trim())
            } else if (!store.hasSecret(cleanId)) {
                continue
            }
            val prev = existingById[cleanId]
            val kept = KeyProfile(
                id = cleanId,
                name = cleanName.take(80),
                gateway = gateway,
                models = if (prev != null && prev.gateway == gateway) prev.models else emptyList(),
                favorites = prev?.favorites ?: emptySet(),
                allowInsecureLan = allowLan,
                modelCatalogUrl = catalogUrl,
                effortLevels = if (prev != null && prev.gateway == gateway) prev.effortLevels else emptyMap(),
            )
            nextProfiles += kept
            nextProfileTs[cleanId] = if (sp.updatedAt > 0L) sp.updatedAt else now
            keptIds += cleanId
        }

        store.saveProfiles(nextProfiles)
        existingById.keys.filter { it !in keptIds }.forEach { store.removeSecret(it) }

        val nextRouteTs = linkedMapOf<String, Long>()
        merged.routes.forEach { r ->
            val id = r.optString("id").trim()
            if (id.isNotEmpty()) nextRouteTs[id] = r.optLong("updated_at", now).takeIf { it > 0L } ?: now
        }
        store.saveSyncedRoutes(merged.routes)

        val updatedSettings = settings.copy(
            profileTimestamps = nextProfileTs,
            routeTimestamps = nextRouteTs,
            deletedProfiles = merged.deletedProfiles,
            deletedRoutes = merged.deletedRoutes,
        )
        return nextProfiles to updatedSettings
    }

    private fun executeVaultSyncWorker(direction: VaultSyncDirection, passphraseOverride: String?): Pair<List<KeyProfile>, String> {
        var settings = store.vaultSyncSettings()
        val pass = passphraseOverride?.trim()?.takeIf(String::isNotEmpty)
            ?: store.optionalSecret(VAULT_SECRET_PASSPHRASE)
            ?: error("请先输入端到端同步口令")

        val local = collectLocalVaultPayload(settings)
        val remoteEnvelope = when (settings.provider) {
            "github_gist" -> {
                val token = store.optionalSecret(VAULT_SECRET_GITHUB_TOKEN)
                    ?: error("未找到 GitHub 登录凭据，请重新登录")
                val (discoveredId, env) = VaultTransport.githubPull(token, settings.gistId.takeIf(String::isNotBlank))
                if (!discoveredId.isNullOrBlank()) settings = settings.copy(gistId = discoveredId)
                env
            }
            "webdav" -> {
                val pwd = store.optionalSecret(VAULT_SECRET_WEBDAV_PASSWORD).orEmpty()
                VaultTransport.webdavPull(settings.webdavUrl, settings.webdavUser, pwd, settings.allowInsecureLan)
            }
            else -> error("尚未配置多端同步，请先扫码、登录 GitHub 或配置 WebDAV")
        }

        val remotePayload = when {
            remoteEnvelope != null -> VaultCrypto.decryptPayload(remoteEnvelope, pass)
            direction == VaultSyncDirection.PULL -> error("远端保险库为空，尚未推送过配置")
            else -> VaultPayload()
        }

        val (merged, summary) = VaultMerger.merge(local, remotePayload, direction)
        val (nextProfiles, nextSettings0) = applyMergedVaultPayload(merged, settings)
        var nextSettings = nextSettings0

        if (direction != VaultSyncDirection.PULL) {
            val deviceLabel = android.os.Build.MODEL?.takeIf(String::isNotBlank) ?: "Android"
            val encrypted = VaultCrypto.encryptPayload(merged, pass, deviceLabel)
            when (nextSettings.provider) {
                "github_gist" -> {
                    val token = store.optionalSecret(VAULT_SECRET_GITHUB_TOKEN) ?: error("未找到 GitHub 登录凭据")
                    val gistId = VaultTransport.githubPush(token, nextSettings.gistId.takeIf(String::isNotBlank), encrypted)
                    nextSettings = nextSettings.copy(gistId = gistId)
                }
                "webdav" -> {
                    val pwd = store.optionalSecret(VAULT_SECRET_WEBDAV_PASSWORD).orEmpty()
                    VaultTransport.webdavPush(nextSettings.webdavUrl, nextSettings.webdavUser, pwd, nextSettings.allowInsecureLan, encrypted)
                }
            }
        }

        val msg = summary.formatZh(direction)
        nextSettings = nextSettings.copy(
            lastSyncedAt = System.currentTimeMillis() / 1000L,
            lastSyncSummary = msg,
        )
        store.saveVaultSyncSettings(nextSettings)
        return nextProfiles to msg
    }

    fun connectVaultSyncGitHub(token: String, passphrase: String, gistId: String = "", onDone: (Result<String>) -> Unit) {
        if (vaultSyncBusy) return
        val cleanToken = token.trim()
        val cleanPass = passphrase.trim()
        if (cleanPass.length < 6) {
            onDone(Result.failure(IllegalArgumentException("端到端同步口令至少需要 6 位字符，用于本地加密 API Key")))
            return
        }
        vaultSyncBusy = true
        worker.execute {
            try {
                val login = VaultTransport.verifyGitHubToken(cleanToken)
                val nextSettings = store.vaultSyncSettings().copy(
                    provider = "github_gist",
                    githubLogin = login,
                    gistId = gistId.trim(),
                )
                store.saveSecret(VAULT_SECRET_GITHUB_TOKEN, cleanToken)
                store.saveSecret(VAULT_SECRET_PASSPHRASE, cleanPass)
                store.saveVaultSyncSettings(nextSettings)
                val (nextProfiles, msg) = executeVaultSyncWorker(VaultSyncDirection.MERGE, cleanPass)
                main.post {
                    profiles = nextProfiles
                    if (options.profileId.isBlank() || profiles.none { it.id == options.profileId }) {
                        updateOptions(options.copy(profileId = profiles.firstOrNull()?.id.orEmpty()))
                    }
                    vaultSyncStatus = buildVaultSyncStatus()
                    vaultSyncBusy = false
                    notice = msg
                    onDone(Result.success(msg))
                }
            } catch (cause: Exception) {
                main.post {
                    vaultSyncStatus = buildVaultSyncStatus()
                    vaultSyncBusy = false
                    onDone(Result.failure(IllegalStateException(safeError(cause))))
                }
            }
        }
    }

    fun connectVaultSyncWebDav(url: String, username: String, password: String, passphrase: String, allowInsecureLan: Boolean, onDone: (Result<String>) -> Unit) {
        if (vaultSyncBusy) return
        val cleanPass = passphrase.trim()
        if (cleanPass.length < 6) {
            onDone(Result.failure(IllegalArgumentException("端到端同步口令至少需要 6 位字符，用于本地加密 API Key")))
            return
        }
        vaultSyncBusy = true
        worker.execute {
            try {
                val validUrl = VaultTransport.validateWebDavUrl(url, allowInsecureLan)
                val nextSettings = store.vaultSyncSettings().copy(
                    provider = "webdav",
                    webdavUrl = validUrl,
                    webdavUser = username.trim(),
                    allowInsecureLan = allowInsecureLan,
                )
                if (password.trim().isNotEmpty()) store.saveSecret(VAULT_SECRET_WEBDAV_PASSWORD, password.trim())
                else store.removeSecret(VAULT_SECRET_WEBDAV_PASSWORD)
                store.saveSecret(VAULT_SECRET_PASSPHRASE, cleanPass)
                store.saveVaultSyncSettings(nextSettings)
                val (nextProfiles, msg) = executeVaultSyncWorker(VaultSyncDirection.MERGE, cleanPass)
                main.post {
                    profiles = nextProfiles
                    if (options.profileId.isBlank() || profiles.none { it.id == options.profileId }) {
                        updateOptions(options.copy(profileId = profiles.firstOrNull()?.id.orEmpty()))
                    }
                    vaultSyncStatus = buildVaultSyncStatus()
                    vaultSyncBusy = false
                    notice = msg
                    onDone(Result.success(msg))
                }
            } catch (cause: Exception) {
                main.post {
                    vaultSyncStatus = buildVaultSyncStatus()
                    vaultSyncBusy = false
                    onDone(Result.failure(IllegalStateException(safeError(cause))))
                }
            }
        }
    }

    fun applyVaultPairingCode(code: String, passphrase: String, onDone: (Result<String>) -> Unit) {
        val bundle = runCatching { VaultCrypto.decodePairingCode(code) }.getOrElse {
            onDone(Result.failure(IllegalArgumentException((it as? Exception)?.let(::safeError) ?: "同步码无效")))
            return
        }
        val effectivePass = passphrase.trim().ifEmpty { bundle.passphrase.trim() }
        if (effectivePass.length < 6) {
            onDone(Result.failure(IllegalArgumentException("该同步码未包含口令，请同时输入你的端到端同步口令")))
            return
        }
        when (bundle.provider) {
            "github_gist" -> connectVaultSyncGitHub(bundle.githubToken, effectivePass, bundle.gistId, onDone)
            "webdav" -> connectVaultSyncWebDav(bundle.webdavUrl, bundle.webdavUser, bundle.webdavPassword, effectivePass, bundle.allowInsecureLan, onDone)
            else -> onDone(Result.failure(IllegalArgumentException("不支持的同步后端")))
        }
    }

    fun runVaultSync(direction: VaultSyncDirection, onDone: (Result<String>) -> Unit) {
        if (vaultSyncBusy) return
        vaultSyncBusy = true
        worker.execute {
            try {
                val (nextProfiles, msg) = executeVaultSyncWorker(direction, null)
                main.post {
                    profiles = nextProfiles
                    if (options.profileId.isBlank() || profiles.none { it.id == options.profileId }) {
                        updateOptions(options.copy(profileId = profiles.firstOrNull()?.id.orEmpty()))
                    }
                    vaultSyncStatus = buildVaultSyncStatus()
                    vaultSyncBusy = false
                    notice = msg
                    onDone(Result.success(msg))
                }
            } catch (cause: Exception) {
                main.post {
                    vaultSyncBusy = false
                    onDone(Result.failure(IllegalStateException(safeError(cause))))
                }
            }
        }
    }

    fun disconnectVaultSync() {
        val next = store.vaultSyncSettings().copy(
            provider = "",
            githubLogin = "",
            gistId = "",
            webdavUrl = "",
            webdavUser = "",
            allowInsecureLan = false,
            lastSyncSummary = "已退出多端同步（本机配置与 Key 完整保留）",
        )
        store.removeSecret(VAULT_SECRET_GITHUB_TOKEN)
        store.removeSecret(VAULT_SECRET_WEBDAV_PASSWORD)
        store.removeSecret(VAULT_SECRET_PASSPHRASE)
        runCatching { store.saveVaultSyncSettings(next) }
        vaultSyncStatus = buildVaultSyncStatus()
        notice = next.lastSyncSummary
    }

    fun makeVaultPairingCode(includePassphrase: Boolean): Result<String> = runCatching {
        val s = store.vaultSyncSettings()
        val pass = if (includePassphrase) store.optionalSecret(VAULT_SECRET_PASSPHRASE).orEmpty() else ""
        val bundle = when (s.provider) {
            "github_gist" -> {
                val token = store.optionalSecret(VAULT_SECRET_GITHUB_TOKEN) ?: error("尚未登录 GitHub 同步")
                VaultPairingBundle(v = 1, provider = "github_gist", githubToken = token, gistId = s.gistId, passphrase = pass)
            }
            "webdav" -> VaultPairingBundle(
                v = 1,
                provider = "webdav",
                webdavUrl = s.webdavUrl,
                webdavUser = s.webdavUser,
                webdavPassword = store.optionalSecret(VAULT_SECRET_WEBDAV_PASSWORD).orEmpty(),
                allowInsecureLan = s.allowInsecureLan,
                passphrase = pass,
            )
            else -> error("尚未启用多端同步")
        }
        VaultCrypto.encodePairingCode(bundle)
    }

    fun favorite(model: String) {
        val selected = profile ?: return
        val next = selected.copy(favorites = if (model in selected.favorites) selected.favorites - model else selected.favorites + model)
        profiles = profiles.map { if (it.id == next.id) next else it }; store.saveProfiles(profiles)
    }

    fun refreshModels(profileId: String = options.profileId) {
        val selected = profiles.find { it.id == profileId } ?: return
        if (loadingModels) return
        loadingModels = true; error = ""
        worker.execute {
            try {
                val key = store.secret(selected.id)
                val catalog = GatewayClient.catalog(selected.gateway, key, selected.modelCatalogUrl, selected.allowInsecureLan)
                val models = catalog.models
                main.post {
                    val current = profiles.find { it.id == selected.id }
                    if(current == null || current.gateway != selected.gateway || current.modelCatalogUrl != selected.modelCatalogUrl) { loadingModels = false; return@post }
                    profiles = profiles.map { if (it.id == selected.id) it.copy(models = models, effortLevels = catalog.efforts) else it }; store.saveProfiles(profiles)
                    if (options.profileId == selected.id && options.model.isBlank() && models.isNotEmpty()) {
                        updateOptions(options.copy(model = models[0]))
                    }
                    notice = if (models.isEmpty()) "网关未返回模型；已保留手动填写的模型" else "已刷新 ${models.size} 个模型"
                    loadingModels = false
                }
            } catch (cause: ModelCatalogUnavailable) { main.post {
                loadingModels = false; notice = cause.message.orEmpty() + "；保留已缓存列表和模型选择"
            } } catch (cause: Exception) { main.post { loadingModels = false; error = safeError(cause) + "；保留已缓存列表" } }
        }
    }

    fun refreshUsage() {
        if (!connected || usageLoading) return
        usageLoading = true
        worker.execute {
            val result = runCatching { termux.request("/usage", timeout = 8000) }
            main.post {
                result.onSuccess { data ->
                    usage = UsageSummary(
                        inputTokens = data.longOrNull("input_tokens"),
                        outputTokens = data.longOrNull("output_tokens"),
                        cachedInputTokens = data.longOrNull("cached_input_tokens"),
                        cacheCreationInputTokens = data.longOrNull("cache_creation_input_tokens"),
                        reasoningOutputTokens = data.longOrNull("reasoning_output_tokens"),
                        requests = data.optInt("requests", 0).coerceAtLeast(0),
                        estimatedCost = if (data.has("estimated_cost") && !data.isNull("estimated_cost")) data.optDouble("estimated_cost").takeIf { it >= 0 } else null,
                        pricingStatus = data.optString("pricing_status", "unavailable"),
                        note = data.optString("note", "网关/CLI 未返回费用；这里仅显示本地 Token 记录"),
                        sessions = parseUsageConversations(data).map { s -> s.copy(profileName = profiles.find { it.id == s.profileId }?.name ?: s.profileName, days = s.days.map { r -> r.copy(profileName = profiles.find { it.id == (r.profileId ?: s.profileId) }?.name ?: r.profileName) }) },
                        scopeNote = data.optString("scope_note"),
                    )
                    usageError = ""
                }
                result.onFailure { usageError = "用量读取失败，保留上次结果：" + safeError(it as? Exception ?: Exception("读取异常")) }
                usageLoading = false
            }
        }
    }

    fun connect() = connectInternal(false)
    fun installRuntime() = connectInternal(true)
    fun selectRuntimeEnvironment(value: String) {
        if (value !in listOf("debian", "vm")) return
        if (value == "debian" && !localAgentSupported) {
            runtimeEnvironment = value
            store.saveRuntimeEnvironment(value)
            return
        }
        if (value == "vm" && !vmSupported) {
            error = "此设备的 Termux 架构暂不支持完整 Linux VM；可使用 Debian Shell 或 SSH 电脑"
            return
        }
        if (runtimeEnvironment != value) {
            runtimeEnvironment = value
            updateOptions(options.copy(mode = "new"))
        }
        store.saveRuntimeEnvironment(value)
    }

    fun selectExecutionLocation(value: String) {
        if (remoteScope == "official") remoteScope = "workbench"
        remoteWantedId = ""; remoteAutoRetry = false; invalidateRemote(); computerDiscovery.cancel()
        remoteWorkbench = null; remoteMessage = ""; remoteCatalog = null; selectedHistory = null
        remoteConnecting = false; remoteLoginId = ""
        when (value) {
            "local-debian" -> { updateOptions(options.copy(executionId = "local")); selectRuntimeEnvironment("debian") }
            "local-shell" -> { updateOptions(options.copy(executionId = "local")); selectRuntimeEnvironment("debian") }
            "local-vm" -> if (vmSupported) {
                updateOptions(options.copy(executionId = "local")); selectRuntimeEnvironment("vm")
            } else error = "此设备的 Termux 架构暂不支持完整 Linux VM；可使用 Debian Shell 或 SSH 电脑"
            else -> updateOptions(options.copy(executionId = value))
        }
        if (sshTarget?.platform?.isNotEmpty() == true && !forceRemoteReconnect) refreshRemote()
    }

    fun controlVirtualMachine(action: String) {
        if (!connected || vmBusy || action !in listOf("start", "stop")) return
        if (action == "start" && !vmSupported) {
            error = "此设备的 Termux 架构暂不支持完整 Linux VM"
            return
        }
        vmBusy = true
        error = ""
        worker.execute {
            val result = runCatching { termux.request("/vm", "POST", JSONObject().put("action", action), 120000) }
            main.post {
                vmBusy = false
                result.onSuccess {
                    vmState = it.optString("state", "stopped")
                    vmAcceleration = it.optString("acceleration", "tcg")
                    notice = if (action == "start") "Linux 虚拟机进程已启动，可打开 Linux VM Shell 等待系统就绪" else "Linux 虚拟机已正常停止"
                }.onFailure { error = it.message ?: "Linux 虚拟机操作失败" }
            }
        }
    }

    private fun applyRuntime(data: JSONObject) {
        runtimeState = data.optString("state", "idle")
        runtimeStage = data.optString("stage")
        runtimeLog = data.optString("log")
        runtimeInstallEnvironment = data.optString("environment")
        val steps = data.optJSONObject("client_steps")
        runtimeClientSteps = agentClients.keys.mapNotNull { id ->
            val step = steps?.optString(id)?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
            val label = when (step) {
                "waiting" -> if (runtimeInstalling) "等待安装" else "未开始"
                "checking" -> if (runtimeInstalling) "检查已有版本" else "检查未完成"
                "installing" -> if (runtimeInstalling) "下载并安装" else "下载或安装未完成"
                "installed" -> if (runtimeInstalling) "等待验证" else "尚未验证"
                "validating" -> if (runtimeInstalling) "验证版本" else "版本验证未完成"
                "ready" -> "已就绪"
                else -> return@mapNotNull null
            }
            id to label
        }.toMap()
        debianInstalled = data.optBoolean("debian_installed")
        deviceArchitecture = data.optString("architecture")
        localAgentSupported = data.optBoolean("local_agent_supported")
        data.optJSONObject("vm")?.let {
            runtimeEnvironmentsKnown = true
            vmInstalled = it.optBoolean("installed")
            vmSupported = it.optBoolean("supported")
            vmArchitecture = it.optString("architecture")
            vmState = it.optString("state", "stopped")
            vmAcceleration = it.optString("acceleration", "tcg")
            if (!vmSupported && runtimeEnvironment == "vm") {
                runtimeEnvironment = "debian"
                store.saveRuntimeEnvironment("debian")
                error = "已切换到 Debian：当前 Termux 架构不支持完整 Linux VM；也可通过 SSH 使用电脑环境"
            }
        }
    }

    private fun connectInternal(install: Boolean, onFailed: ((String) -> Unit)? = null, onConnected: (() -> Unit)? = null) {
        if (busy) { onFailed?.invoke("正在执行其他连接操作，请完成后重试工具设置"); return }
        val selectedEnvironment = runtimeEnvironment
        val clients = installClients.toList()
        if (install) runtimeClientSteps = emptyMap()
        connectionGeneration++
        busy = true; error = ""; notice = "正在连接 Termux 本地桥接…"
        worker.execute {
            val alive = termux.ping()
            val compatible = alive && termux.supportsRuntime()
            if (compatible) {
                try {
                    val data = termux.request("/runtime", if (install) "POST" else "GET",
                        if (install) JSONObject().put("clients", JSONArray(clients)).put("environment", selectedEnvironment) else null, 5000)
                    main.post { applyRuntime(data); bridgeRecovered(); busy = false; notice = "本地桥接已连接"; onConnected?.invoke() }
                } catch (cause: Exception) { main.post { busy = false; error = safeError(cause); onFailed?.invoke(error) } }
                return@execute
            }
            main.post {
                try {
                    runtimeStage = "准备基础桥接、Git 与 SSH；首次可能需要下载依赖"
                    saveSessions()
                    termux.startHost(upgrade = alive)
                    worker.execute {
                        var ready = false
                        var failure = ""
                        for (attempt in 0 until 300) {
                            if (termux.ping()) { ready = true; break }
                            failure = termux.bootstrapError()
                            if (failure.isNotBlank()) break
                            Thread.sleep(1000)
                        }
                        val data = if (ready) runCatching {
                            termux.request("/runtime", if (install) "POST" else "GET",
                                if (install) JSONObject().put("clients", JSONArray(clients)).put("environment", selectedEnvironment) else null, 5000)
                        }.getOrNull() else null
                        main.post {
                            busy = false
                            if (ready) bridgeRecovered() else bridgeUnavailable()
                            if (data != null) applyRuntime(data)
                            if (!ready) error = failure.ifBlank { "准备仍未完成；请检查 Termux 网络与外部命令开关，再点重试。已有文件与任务已保留。" }
                            if (ready && data != null) onConnected?.invoke()
                            else onFailed?.invoke(error.ifBlank { "桥接未就绪，请重新连接后重试工具设置" })
                        }
                    }
                } catch (cause: Exception) { busy = false; error = safeError(cause); onFailed?.invoke(error) }
            }
        }
    }

    fun launch(shell: Boolean = false, shellKind: String = "termux", original: LocalConversation? = null, chat: Boolean = false,
               sshAgent: String? = null, sshProject: String = "~", onOpened: () -> Unit = {}) {
        if (sshAgent != null && (sshAgent !in agentClients || sshTarget?.platform != "" || shell || chat ||
                    !(sshProject == "~" || sshProject.startsWith("~/") || sshProject.startsWith("/")) ||
                    sshProject.length > 1024 || sshProject.any { it.isISOControl() })) {
            error = "请选择 SSH 服务器、客户端和远端目录（~、~/项目或绝对路径）"
            return
        }
        if (needsLocalAgentReview(localExecution, shell, options.permissionsReviewed)) { showAgentPermissions = true; return }
        if (!connected || busy) { error = "请先在环境页连接 Termux"; return }
        if (original != null && (!localExecution || runtimeEnvironment != "debian")) return
        val snapshot = if (original == null) options else options.copy(
            mode = "resume", workspace = original.workspace, model = original.configuredModel,
        )
        if (chat && (shell || !localExecution || original != null || !supportsChat(snapshot.client, snapshot.mode))) {
            error = "请选择支持图形对话的客户端并新建会话"
            return
        }
        val selectedEnvironment = runtimeEnvironment
        val vmEnvironment = localExecution && !shell && selectedEnvironment == "vm"
        val source = original ?: selectedHistory.takeIf { !shell && snapshot.mode == "resume" && localExecution && !vmEnvironment }
        val selected = if (original == null) profile else profiles.firstOrNull { it.id == original.profileId }
        if (original != null && (selected == null || original.configuredModel.isBlank()
                    || original.gateway != selected.gateway)) {
            error = "原调用配置、Key 或网关不可用，可从当前项目的历史创建分支"
            return
        }
        val vmShell = shell && shellKind == "vm"
        val remote = sshTarget.takeUnless { vmShell }
        if (!localExecution && !vmShell && remote == null) { error = "请先选择 SSH 电脑"; return }
        if (localExecution && !shell && (selected == null || snapshot.model.isBlank())) { error = "请先选择调用配置和模型"; return }
        if (localExecution && !shell && !localAgentSupported) { error = "本地 Agent 需要 64 位 ARM64 或 x86_64；请通过 SSH 电脑运行"; return }
        if (vmEnvironment && !vmSupported) { error = "此设备的 Termux 架构暂不支持完整 Linux VM；可使用 Debian 或 SSH"; return }
        if (vmEnvironment && !vmInstalled) { error = "请先在运行环境页安装 / 检查完整 Linux 虚拟机"; return }
        if (localExecution && !shell && !vmEnvironment && snapshot.mode == "resume" && source == null) { error = "请先选择要恢复的对话"; return }
        busy = true; error = ""
        worker.execute {
            try {
                // Recheck live tabs, including those restored after process death.
                // Reusing the original history must never create a second writer.
                if (original != null) {
                    val owner = localChatOwner(original, sessions) { tab ->
                        val known = chats[tab.id]?.snapshot
                        if (known?.closed == true || (known != null && known.threadId.isNotBlank()
                                && known.threadId != original.id)) null
                        else try {
                            ChatSnapshot.parse(chatRequest(tab, ChatAction.State), tab.id, remote = false)
                        } catch (e: GatewayHttpException) {
                            if (e.status == 404) null else throw e
                        }
                    }
                    if (owner != null) {
                        main.post {
                            busy = false
                            if (foreground && localExecution && sessions.any { it.id == owner.id }) showRemoteTab(owner.id)
                        }
                        return@execute
                    }
                }
                // Upgrade only the endpoint for new tasks. Existing terminals
                // retain their original bridge port and credential.
                if (!termux.supportsRuntime()) {
                    main.post {
                        busy = false
                        connectInternal(false) {
                            if (options.executionId == snapshot.executionId)
                                launch(shell, shellKind, original, chat, sshAgent, sshProject, onOpened)
                        }
                    }
                    return@execute
                }
                val client = if (remote != null) "ssh" else if (shell) {
                    when (shellKind) { "debian" -> "debian-shell"; "vm" -> "vm-shell"; else -> "shell" }
                } else source?.client ?: snapshot.client
                val effortOptions = ReasoningEffort.options(client, selected?.gateway.orEmpty(), snapshot.model, selected?.effortLevels?.get(snapshot.model))
                val body = JSONObject().put("client", client)
                    .put("mode", if (remote == null) snapshot.mode else "new").put("workspace", snapshot.workspace)
                    .put("codex_compatibility", snapshot.codexCompatibility)
                    .put("permission_mode", when (client) { "agy" -> snapshot.agyPermission; "claude" -> snapshot.claudePermission; else -> snapshot.codexPermission })
                    .put("environment", if (remote == null && !shell) selectedEnvironment else "debian")
                if (source != null) body.put("history_ref", source.reference).put("history_id", source.id)
                    .put("history_action", if (original == null) "fork" else "original")
                if (remote != null) {
                    body.put("ssh", sshBody(remote))
                    if (sshAgent != null) body.put("ssh_agent", sshAgent).put("ssh_project", sshProject)
                }
                else if (!shell && selected != null) body.put("profile_id", selected.id).put("model", snapshot.model)
                    .put("gateway", selected.gateway).put("key", store.secret(selected.id))
                    .put("agy_protocol", store.agyProtocol(selected.id))
                    .put("reasoning_effort", effortOptions.effective(savedEffort(client, selected.id, snapshot.model, selected.gateway, store.agyProtocol(selected.id)) ?: "default"))
                if (chat) body.put("chat", true)
                val result = termux.request("/sessions", "POST", body, if (source != null || chat) 15000 else 4000)
                if (chat) check(result.opt("chat") == true) { "桥接未确认图形会话，请在运行环境中重新连接" }
                val title = if (remote != null) "SSH · ${remote.name}" + (sshAgent?.let { " · ${clientLabel(it)}" } ?: "") else when (client) {
                    "debian-shell" -> "Debian Shell"
                    "vm-shell" -> "Linux VM Shell"
                    "shell" -> "Termux Shell"
                    else -> "${clientLabel(client)} · ${snapshot.model}" +
                        " · " + when {
                            client == "agy" -> when (snapshot.agyPermission) { "restricted" -> "终端沙箱"; "dangerous" -> "跳过审批 · 无沙箱"; else -> "原生审批" }
                            client == "claude" -> if (snapshot.claudePermission == "full") "跳过工具确认" else "标准审批"
                            vmEnvironment -> "VM 内完整访问"
                            snapshot.codexCompatibility || snapshot.codexPermission == "full" -> "完整访问 · 按需审批"
                            snapshot.codexPermission == "standard" -> "项目内写入 · 允许联网"
                            else -> "项目内写入 · 限制联网"
                        }
                }
                val terminal = TerminalSession(result.getString("id"), title,
                    if (sshAgent != null) "${remote?.destination} · $sshProject" else remote?.destination ?: snapshot.workspace,
                    client, bridgePort = termux.currentPort, isChat = chat, sshTargetId = remote?.id.orEmpty(),
                    effortOptions = effortOptions,
                    localEnvironment = if (remote == null && !shell) selectedEnvironment else "",
                    localConversation = !chat && remote == null && client == "codex" && result.optBoolean("conversation"))
                main.post {
                    if (original == null && source != null && selectedHistory == source) updateOptions(options.copy(mode = "new"))
                    sessions = sessions + terminal; selectedSession = terminal.id; saveSessions(); busy = false
                    notice = when {
                        chat -> ""
                        remote?.platform?.isNotEmpty() == true -> "正在打开 SSH。首次连接时请在终端登录电脑账号"
                        remote != null -> "正在打开 SSH，请在终端核对主机指纹并登录"
                        original != null -> "已用原配置恢复「${original.title}」"
                        source != null -> "已从「${source.title}」创建分支"
                        else -> "已创建独立终端；Ctrl+C 保留当前 Shell"
                    }
                    onOpened()
                }
            } catch (cause: Exception) { main.post { busy = false; error = safeError(cause) } }
        }
    }

    fun send(id: String, value: String) {
        sendBytes(id, value.toByteArray(Charsets.UTF_8))
    }
    private fun writeTerminal(session: TerminalSession, value: ByteArray) {
        if (session.remoteTarget.isNotEmpty()) {
            check(foreground && session.remoteTarget == sshTarget?.id && sessions.any {
                it.id == session.id && it.canWrite && it.input.epoch == session.input.epoch
            }) { "输入权已变化，消息未发送" }
        }
        termux.request("/sessions/${session.id}/input", "POST",
            JSONObject().put("data", Base64.encodeToString(value, Base64.NO_WRAP)), bridgePort = session.bridgePort)
    }
    fun sendBytes(id: String, value: ByteArray) {
        if (value.isEmpty()) return
        val session = sessions.firstOrNull { it.id == id } ?: return
        // Read-only is an expected state, not an application-wide error.
        if (!session.canWrite) return
        inputWorker.execute {
            try {
                writeTerminal(session, value)
                main.post { sessions = sessions.map { if (it.id == id && it.input.epoch == session.input.epoch) it.copy(input = it.input.copy(error = "")) else it } }
            } catch (cause: Exception) {
                main.post {
                    sessions = sessions.map { if (it.id == id) it.copy(input = it.input.failed(safeError(cause), session.input.epoch)) else it }
                }
            }
        }
    }
    fun resize(id: String, cols: Int, rows: Int) {
        val port = sessions.firstOrNull { it.id == id && it.canWrite }?.bridgePort ?: return
        worker.execute { runCatching { termux.request("/sessions/$id/resize", "POST", JSONObject().put("cols", cols).put("rows", rows), bridgePort = port) } }
    }
    fun moveSession(id: String, targetIndex: Int) {
        val from = sessions.indexOfFirst { it.id == id }
        if (from < 0 || sessions.isEmpty()) return
        val destination = targetIndex.coerceIn(0, sessions.lastIndex)
        if (from == destination) return
        val next = sessions.toMutableList()
        val item = next.removeAt(from)
        next.add(destination, item)
        sessions = next
        saveSessions()
    }
    fun moveSession(id: String, targetId: String, afterTarget: Boolean) {
        val reordered = reorderSessionIds(sessions.map { it.id }, id, targetId, afterTarget)
        if (reordered == sessions.map { it.id }) return
        sessions = reordered.mapNotNull { target -> sessions.firstOrNull { it.id == target } }
        saveSessions()
    }
    fun close(id: String) {
        val closingSession = sessions.firstOrNull { it.id == id } ?: return
        if (closingSession.isChat && chat(id).switching) { message("正在接续原会话，请稍后再关闭"); return }
        val release = closingSession.isChat && closingSession.remoteTarget.isNotEmpty()
        val owned = release && (chat(id).snapshot?.canWrite == true || chat(id).running == ChatAction.Claim)
        worker.execute {
            val failure = runCatching<Unit> {
                if (release) {
                    if (owned) chatRequest(closingSession, ChatAction.Release)
                } else termux.request("/sessions/$id", "DELETE", bridgePort = closingSession.bridgePort)
            }.exceptionOrNull()
            main.post {
                clearFiles(closingSession)
                chats.remove(id)?.queued?.forEach { item -> item.files.forEach { it.source.delete() } }
                sessions = sessions.filterNot { it.id == id }
                if (selectedSession == id) selectedSession = sessions.lastOrNull()?.id.orEmpty()
                if (closingSession.client == "ssh-login" && remoteLoginId == id) {
                    remoteWantedId = ""; remoteAutoRetry = false; invalidateRemote(); computerDiscovery.cancel()
                    remoteLoginId = ""; remoteConnecting = false; remoteWorkbench = null; remoteTarget = ""
                    remoteMessage = "已断开电脑登录；电脑上的任务继续运行"
                }
                saveSessions()
                if (failure != null) notice = if (release) "已移除对话标签，未确认释放电脑输入控制权"
                    else "已移除标签，后台进程未确认停止，请检查 Termux"
            }
        }
    }

    private fun saveSessions() {
        readingPositions.keys.retainAll(sessions.map { it.id }.toSet())
        store.saveSessions(JSONArray(sessions.map { JSONObject().put("id", it.id).put("title", it.title).put("workspace", it.workspace).put("client", it.client).put("bridge_port", it.bridgePort)
            .put("remote_target", it.remoteTarget).put("remote_id", it.remoteId).put("ssh_target_id", it.sshTargetId).put("local_environment", it.localEnvironment)
            .put("observing", it.input.observing).put("chat", it.isChat).put("conversation", it.localConversation) }))
    }
    private fun poll() {
        if (!foreground || polling || busy || !termux.configured) return
        if (!localExecution && connected && remoteWantedId == options.executionId &&
            (forceRemoteReconnect || (remoteAutoRetry && remoteWorkbench == null && !remoteConnecting)) &&
            SystemClock.elapsedRealtime() >= remoteRetryAt) { connectRemote(); return }
        if (sshTarget?.platform?.isNotEmpty() == true && !forceRemoteReconnect && connected && SystemClock.elapsedRealtime() >= remotePollAt) {
            remotePollAt = SystemClock.elapsedRealtime() + 2500; refreshRemote()
        }
        if (connected && !runtimePolling && SystemClock.elapsedRealtime() >= runtimePollAt) {
            runtimePollAt = SystemClock.elapsedRealtime() + 1500
            runtimePolling = true
            worker.execute {
                val data = runCatching { termux.request("/runtime") }.getOrNull()
                main.post { if (data != null) applyRuntime(data); runtimePolling = false }
            }
        }
        if (connected && SystemClock.elapsedRealtime() >= usagePollAt && !usageLoading) {
            usagePollAt = SystemClock.elapsedRealtime() + 5000
            refreshUsage()
        }
        val now = SystemClock.elapsedRealtime()
        if (now < probeAt) return
        val generation = connectionGeneration
        val checking = needsProbe || !connected
        val currentBridge = termux.currentPort
        val snapshot = if (checking) emptyList() else sessions.filter {
            !it.isChat && it.exitCode == null && it.error.isBlank() && now >= (terminalBridgeRetryAt[it.bridgePort] ?: 0L)
        }.sortedBy { it.bridgePort != currentBridge }
        if (!checking && snapshot.isEmpty()) return
        polling = true
        worker.execute {
            try {
                if (checking) {
                    val alive = termux.ping()
                    main.post {
                        if (foreground && generation == connectionGeneration) {
                            if (alive) bridgeRecovered() else bridgeUnavailable()
                        }
                    }
                } else {
                    val unavailablePorts = mutableSetOf<Int>()
                    for (session in snapshot) {
                        if (!foreground) break
                        if (session.bridgePort in unavailablePorts) continue
                        try {
                            val readOnly = if (session.remoteTarget.isNotEmpty() && !session.canWrite) "&read_only=1" else ""
                            val data = termux.request("/sessions/${session.id}?after=${session.after}$readOnly", bridgePort = session.bridgePort)
                            // Validate legacy replies on the worker so an incomplete poll goes
                            // through the normal retry path instead of crashing the UI thread.
                            val after = data.getLong("after")
                            val exitCode = if (data.isNull("exit_code")) null else data.getInt("exit_code")
                            main.post {
                                if (!foreground || generation != connectionGeneration) return@post
                                sessions = sessions.map { current ->
                                    if (current.id != session.id) current else {
                                        val encoded = data.optString("data")
                                        val next = if (encoded.isBlank()) current.output else (current.output + OutputChunk(after, encoded, current.restoredOutputPending || current.remoteTarget.isNotEmpty())).takeLast(80)
                                        current.copy(after = after, output = next, restoredOutputPending = false,
                                            error = if (current.client == "ssh-login") data.optString("error") else current.error,
                                            input = if (current.remoteTarget.isEmpty()) current.input.snapshot(
                                                data.optBoolean("can_write", true), data.optString("control_state"), session.input.epoch)
                                            else current.input.remoteSnapshot(data.opt("can_write") == true,
                                                data.optString("control_state"), session.input.epoch, System.currentTimeMillis()),
                                            exitCode = exitCode)
                                    }
                                }
                                if (exitCode != null) {
                                    if (session.client == "ssh-login") {
                                        // Retained old login tabs must not mark a new connection
                                        // failed or overwrite feedback in another terminal.
                                        if (session.id == remoteLoginId) remoteConnecting = false
                                    } else {
                                        sessions = sessions.filterNot { it.id == session.id }
                                        if (selectedSession == session.id) selectedSession = sessions.lastOrNull()?.id.orEmpty()
                                    }
                                    saveSessions()
                                }
                                probeFailures = 0
                            }
                        } catch (cause: Exception) {
                            val gone = cause.message?.contains("接口不存在") == true || cause.message?.contains("终端不存在") == true
                            if (!gone) unavailablePorts += session.bridgePort
                            main.post {
                                if (!foreground || generation != connectionGeneration) return@post
                                if (sessions.none { it.id == session.id }) return@post
                                if (gone) {
                                    sessions = sessions.filterNot { it.id == session.id }
                                    if (selectedSession == session.id) selectedSession = sessions.lastOrNull()?.id.orEmpty()
                                    saveSessions()
                                    notice = "原终端进程已不存在；已移除失效标签，可以重新启动 Agent。"
                                } else {
                                    sessions = sessions.map { if (it.id == session.id && it.remoteTarget.isNotEmpty() && it.input.epoch == session.input.epoch) it.copy(input = it.input.locked(RemoteControlState.Unavailable)) else it }
                                    // A legacy terminal can outlive its bridge. Keep other ports
                                    // polling and only let a failed health probe disconnect the app.
                                    terminalBridgeRetryAt[session.bridgePort] = SystemClock.elapsedRealtime() + 4000L
                                    if (session.bridgePort == termux.currentPort) needsProbe = true
                                    else if (session.id == selectedSession) notice = "此终端暂时无法连接，正在重试；其他终端可继续使用。"
                                }
                            }
                        }
                    }
                }
            } finally { main.post { polling = false } }
        }
    }
    override fun onCleared() {
        attachments.values.forEach { it.clear() }; attachments.clear()
        computerDiscovery.cancel()
        runCatching { connectivity?.unregisterNetworkCallback(networkCallback) }
        timer.shutdownNow(); worker.shutdownNow(); inputWorker.shutdownNow()
    }
    private fun safeError(cause: Exception): String = when (cause) {
        is java.net.SocketTimeoutException -> "连接超时，请检查网关或本地桥接"
        is java.net.ConnectException -> "无法连接服务，请确认地址与服务状态"
        is java.net.UnknownHostException -> "无法解析服务地址"
        is javax.net.ssl.SSLException -> "HTTPS 证书或连接校验失败"
        is IllegalArgumentException, is IllegalStateException, is SecurityException -> cause.message?.take(180) ?: "操作失败"
        else -> "操作未完成，请检查地址、权限与环境"
    }
}
