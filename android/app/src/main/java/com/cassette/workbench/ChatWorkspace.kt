package com.cassette.workbench

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.ArrowForward
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay

@Composable internal fun ChatLaunchChoice(chat: Boolean, select: (Boolean) -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Text("新会话", style = MaterialTheme.typography.labelMedium)
        FilterChip(selected = chat, onClick = { select(true) }, label = { Text("对话（实验）") })
        FilterChip(selected = !chat, onClick = { select(false) }, label = { Text("终端") })
    }
}

internal fun ChatTab.title(session: TerminalSession): String =
    snapshot?.messages?.firstOrNull { it.role == "user" }?.text?.trim()?.substringBefore('\n')
        ?.takeIf { it.isNotBlank() } ?: session.title

@Composable internal fun ChatWorkspace(
    model: WorkbenchModel, session: TerminalSession, modifier: Modifier, newTask: (TaskProject?) -> Unit, overview: () -> Unit,
) {
    BoxWithConstraints(modifier) {
        val wide = maxWidth >= 800.dp
        var switching by remember(session.id) { mutableStateOf(false) }
        val focus = LocalFocusManager.current
        val switchTasks = { focus.clearFocus(); switching = true }
        if (switching) TaskSheet(model, dismiss = { switching = false },
            select = { id -> if (model.sessions.any { it.id == id }) model.selectedSession = id }, prepare = newTask)
        var sidebar by rememberSaveable { mutableStateOf(true) }
        Row(Modifier.fillMaxSize()) {
            if (wide && sidebar) {
                Column(Modifier.width(248.dp).fillMaxHeight().background(MaterialTheme.colorScheme.surfaceVariant)
                    .padding(horizontal = 12.dp, vertical = 8.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        IconButton(onClick = overview) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "返回工作区") }
                        Text("Agent 工作台", fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                        IconButton(onClick = { sidebar = false }) { Icon(Icons.Outlined.Menu, "收起会话列表") }
                    }
                    TextButton(onClick = { newTask(null) }) {
                        Icon(Icons.Outlined.Add, null, Modifier.size(20.dp))
                        Spacer(Modifier.width(8.dp))
                        Text("新建任务")
                    }
                    Text("已打开", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp))
                    LazyColumn(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        items(model.sessions, key = { it.id }) { tab ->
                            val chosen = tab.id == session.id
                            Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp))
                                .then(if (chosen) Modifier.background(MaterialTheme.colorScheme.primaryContainer) else Modifier)
                                .clickable { model.selectedSession = tab.id }
                                .padding(horizontal = 12.dp, vertical = 8.dp),
                                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                if (tab.client in agentClients) ClientIcon(tab.client, Modifier.size(20.dp))
                                else Icon(painterResource(R.drawable.ic_keyboard), "终端", Modifier.size(20.dp))
                                Column(Modifier.weight(1f)) {
                                    Text(model.chat(tab.id).title(tab), maxLines = 1, overflow = TextOverflow.Ellipsis,
                                        style = MaterialTheme.typography.bodyMedium)
                                    Text(tab.workspace, maxLines = 1, overflow = TextOverflow.Ellipsis,
                                        style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                            }
                        }
                    }
                }
                VerticalDivider()
            }
            key(session.id) {
                Column(Modifier.weight(1f).fillMaxHeight(), horizontalAlignment = Alignment.CenterHorizontally) {
                    Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp).heightIn(min = 60.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        if (!wide || !sidebar) IconButton(onClick = { if (wide) sidebar = true else overview() }) {
                            Icon(if (wide) Icons.Outlined.Menu else Icons.AutoMirrored.Outlined.ArrowBack,
                                if (wide) "显示会话列表" else "返回工作区")
                        } else Spacer(Modifier.width(16.dp))
                        Column(Modifier.weight(1f)) {
                            Text(model.chat(session.id).title(session), style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            val host = model.sshTargets.firstOrNull { it.id == session.remoteTarget }?.name
                            Text(listOfNotNull(host, session.workspace).joinToString(" · "), maxLines = 1,
                                overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        ChatTerminalButton(model, session)
                        if (wide) ActionIcon(R.drawable.ic_tune, "工作区与标签", onClick = overview)
                        AppearanceMenu(model)
                    }
                    HorizontalDivider()
                    ChatPane(model, session, Modifier.weight(1f).widthIn(max = 800.dp).fillMaxWidth(), if (wide) null else switchTasks)
                }
            }
        }
    }
}

@Composable private fun ChatTerminalButton(model: WorkbenchModel, session: TerminalSession) {
    var showing by remember(session.id) { mutableStateOf(false) }
    val tab = model.chat(session.id)
    TextButton(onClick = { showing = true }, enabled = !tab.switching) {
        Text(if (tab.switching) "接续中" else "终端")
    }
    if (!showing) return
    val state = tab.snapshot
    val files = model.files(session)
    val action = tab.terminalAction()
    val unavailable = when {
        session.remoteTarget.isNotEmpty() -> "此对话由电脑托管。请在电脑端接续终端，再从手机打开对应任务。"
        !model.chatOnline(session) || !tab.synced || state == null -> "请先连接 Termux 并等待同步完成。"
        state.closed -> "此对话已结束，请从历史记录恢复。"
        state.terminalProfile.isEmpty() -> "完整 Linux VM 和旧版桥接无法核实原会话。可在新版 Debian 中使用终端接续。"
        !state.ready || tab.pending != null || tab.busy -> "请先完成本轮操作，确认没有待审批或待发送的消息。"
        state.lastInputId.isBlank() -> "请先完成一轮对话，生成可恢复的历史记录。"
        tab.draft.isNotEmpty() || !files.available || files.items.isNotEmpty() -> "请先处理输入框中的草稿和附件。"
        action == null -> "尚未确认原会话，请稍后再试。"
        else -> null
    }
    AlertDialog(onDismissRequest = { showing = false }, title = { Text("在终端接续对话") },
        text = { Text(unavailable ?: "将关闭图形进程，用原配置在同一标签恢复这条 Codex 对话。之后可在终端与对话视图间切换，审批由原生终端处理。") },
        confirmButton = {
            if (unavailable == null && action != null) Button(onClick = {
                showing = false
                model.actOnChat(session.id, action)
            }) { Text("接续到终端") }
        }, dismissButton = {
            TextButton(onClick = { showing = false }) { Text(if (unavailable == null) "取消" else "知道了") }
        })
}

@Composable private fun ChatPane(model: WorkbenchModel, session: TerminalSession, modifier: Modifier, switchTasks: (() -> Unit)?) {
    val tab = model.chat(session.id)
    val state = tab.snapshot
    val remote = session.remoteTarget.isNotEmpty()
    val online = model.chatOnline(session)
    var atEnd by remember { mutableStateOf(false) }
    var jump by remember { mutableIntStateOf(0) }
    val focus = LocalFocusManager.current
    val act: (ChatAction) -> Unit = { model.actOnChat(session.id, it) }

    LaunchedEffect(session.id, online, state?.closed) {
        if (!online || state?.closed == true) return@LaunchedEffect
        while (true) {
            model.actOnChat(session.id, ChatAction.State)
            val current = model.chat(session.id)
            delay(when {
                current.error.isNotBlank() -> 3200L
                remote -> 800L
                current.snapshot?.active == true || current.pending != null -> 200L
                else -> 500L
            })
        }
    }
    val reply = if (remote) model.remoteWorkbench?.tasks?.firstOrNull { it.id == session.remoteId }?.replyId else null
    LaunchedEffect(reply, atEnd, tab.synced, state?.phase, online) {
        if (online && atEnd && tab.synced && state?.phase == "idle" && !reply.isNullOrBlank() &&
            state.messages.lastOrNull()?.role == "assistant") model.markRemoteRead(session, reply)
    }
    LaunchedEffect(state?.approval?.id) {
        if (state?.approval != null) focus.clearFocus()
    }

    Column(modifier.padding(horizontal = 12.dp, vertical = 8.dp)) {
        if (remote && online && state?.closed == false) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(if (state.canWrite) "本机控制输入" else "正在查看电脑对话", Modifier.weight(1f),
                    style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                TextButton(onClick = { act(if (state.canWrite) ChatAction.Release else ChatAction.Claim) },
                    enabled = tab.synced && !tab.busy) {
                    Text(if (state.canWrite) "交还控制" else "接管输入")
                }
            }
        }
        val messages = state?.messages.orEmpty()
        ChatTranscript(model, session, state?.threadId.orEmpty(), messages, messages.size == 64, jump, { atEnd = it },
            Modifier.weight(1f).fillMaxWidth())
        if (state != null && (state.diff.isNotBlank() || state.activities.isNotEmpty())) {
            key(state.lastInputId) {
                Column(Modifier.fillMaxWidth().heightIn(max = 168.dp).verticalScroll(rememberScrollState())
                    .padding(bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    if (state.activities.isNotEmpty()) ChatActivities(state.activities)
                    if (state.diff.isNotBlank()) ChatChanges(state.diff)
                }
            }
        }
        val error = when {
            !online -> if (remote) "同步已暂停，请返回工作区连接对应电脑" else "同步已暂停，请返回工作区连接 Termux"
            remote && model.error.isNotBlank() -> model.error
            tab.error.isNotBlank() -> tab.error
            else -> state?.error.orEmpty()
        }
        if (error.isNotBlank()) SelectionContainer {
            Text(error, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall,
                modifier = Modifier.heightIn(max = 96.dp).verticalScroll(rememberScrollState()).padding(8.dp))
        }
        if (state?.approval != null && state.phase == "approval") {
            ChatConfirmation(state.approval, online && tab.writable, act)
        }
        if (tab.pending != null && !tab.busy) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("发送结果未确认，未自动重发。请先核对对话。", Modifier.weight(1f),
                    style = MaterialTheme.typography.bodySmall)
                TextButton(onClick = { model.unlockDraft(session.id) }, enabled = online && tab.synced) { Text("继续编辑") }
            }
        }
        ChatComposer(model, session, tab, online, switchTasks, { model.editChat(session.id, it) }) { action ->
            act(action)
            if (action is ChatAction.Send) jump++
        }
    }
}

@Composable private fun ChatConfirmation(approval: ChatApproval, enabled: Boolean, act: (ChatAction) -> Unit) {
    Column(Modifier.fillMaxWidth().padding(bottom = 8.dp)
        .background(MaterialTheme.colorScheme.surfaceVariant, RoundedCornerShape(16.dp)).padding(12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Icon(painterResource(R.drawable.ic_permission), null, Modifier.size(20.dp))
            Text("允许这次操作？", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
        }
        key(approval.id) {
            SelectionContainer {
                Column(Modifier.heightIn(max = 136.dp).verticalScroll(rememberScrollState()).padding(vertical = 8.dp)) {
                    if (approval.reason.isNotBlank()) Text(approval.reason, style = MaterialTheme.typography.bodyMedium)
                    if (approval.command.isNotBlank()) Text(approval.command, fontFamily = FontFamily.Monospace,
                        style = MaterialTheme.typography.bodySmall, modifier = Modifier.fillMaxWidth()
                            .background(MaterialTheme.colorScheme.surface, RoundedCornerShape(8.dp)).padding(8.dp))
                }
            }
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            TextButton(onClick = { act(ChatAction.Decision(approval.id, false)) }, enabled = enabled) { Text("拒绝") }
            Button(onClick = { act(ChatAction.Decision(approval.id, true)) }, enabled = enabled, shape = RoundedCornerShape(8.dp)) {
                Text("允许一次")
            }
        }
    }
}

@Composable private fun ChatComposer(
    model: WorkbenchModel, session: TerminalSession, tab: ChatTab, online: Boolean,
    switchTasks: (() -> Unit)?, edit: (String) -> Unit, act: (ChatAction) -> Unit,
) {
    val client = session.client
    val files = model.files(session)
    val supported = model.supportsFiles(session)
    val state = tab.snapshot
    val active = state?.active == true
    val status = when {
        state?.closed == true -> "会话已结束"
        !online -> "已离线"
        tab.pending != null -> if (tab.busy && files.items.isNotEmpty()) "传输中" else "等待确认"
        !tab.synced -> "同步中"
        state?.phase == "starting" -> "启动中"
        state?.phase == "approval" -> "等待审批"
        state?.phase == "working" -> "处理中"
        state?.phase == "interrupted" -> "已停止"
        state?.phase == "failed" -> "本轮失败"
        else -> ""
    }
    val border = MaterialTheme.colorScheme.outline.copy(alpha = .56f)
    Column(Modifier.fillMaxWidth().border(1.dp, border, RoundedCornerShape(20.dp))
        .padding(start = 16.dp, end = 8.dp, top = 12.dp, bottom = 4.dp)) {
        if (tab.queued.isNotEmpty()) {
            Column(Modifier.fillMaxWidth().heightIn(max = 144.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(if (tab.queuePaused) "队列暂停 · ${tab.queued.size}/10" else "排队中 · ${tab.queued.size}/10",
                        Modifier.weight(1f), style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    if (tab.queuePaused) TextButton(onClick = { model.retryQueuedChat(session.id) },
                        enabled = online && tab.writable && tab.pending == null) { Text("核对后继续") }
                }
                tab.queued.forEach { queued ->
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(queued.text.ifBlank { "附件 · ${queued.files.size}" }, Modifier.weight(1f),
                            maxLines = 1, overflow = TextOverflow.Ellipsis,
                            style = MaterialTheme.typography.bodySmall)
                        TextButton(onClick = { model.removeQueuedChat(session.id, queued.id) },
                            enabled = !tab.busy && tab.pending?.id != queued.id) { Text("移除") }
                    }
                }
            }
        }
        ChatAttachmentStrip(model, session, tab.pending == null)
        if (!supported && files.items.isNotEmpty())
            Text("当前会话无法发送附件，草稿已保留", style = MaterialTheme.typography.bodySmall)
        BasicTextField(tab.draft, onValueChange = edit, maxLines = 5,
            readOnly = tab.switching || tab.pending != null || state?.closed == true,
            modifier = Modifier.fillMaxWidth().padding(end = 8.dp).heightIn(min = 32.dp)
                .semantics { contentDescription = "对话输入" },
            textStyle = MaterialTheme.typography.bodyLarge.copy(color = MaterialTheme.colorScheme.onSurface),
            cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
            decorationBox = { field ->
                if (tab.draft.isEmpty()) Text(when {
                    state?.closed == true -> "对话已结束"
                    active -> "可以先写下一条消息…"
                    state?.messages.isNullOrEmpty() -> "想让 ${clientLabel(client)} 做什么？"
                    else -> "继续对话…"
                }, color = MaterialTheme.colorScheme.onSurfaceVariant)
                field()
            })
        if (tab.draft.isNotBlank() && !validChatText(tab.draft))
            Text("消息不能含空字符，最多 16 KiB", color = MaterialTheme.colorScheme.error,
                style = MaterialTheme.typography.labelSmall)
        if (online && tab.canQueue(files.items) && files.available && (supported || files.items.isEmpty())) {
            Row(horizontalArrangement = Arrangement.End, modifier = Modifier.fillMaxWidth()) {
                TextButton(onClick = { model.enqueueChatDraft(session.id) }) { Text("排队发送") }
                Button(onClick = { model.enqueueChatDraft(session.id, interrupt = true) },
                    shape = RoundedCornerShape(8.dp)) { Text("停止并发送") }
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (supported) ChatAttachmentPicker(model, session, online && tab.writable && !files.loading && tab.pending == null)
            if (switchTasks != null) IconButton(onClick = switchTasks) {
                Icon(Icons.Outlined.Menu, "切换任务或新建")
            } else ClientIcon(client, Modifier.size(20.dp))
            Text(state?.model?.ifBlank { clientLabel(client) } ?: clientLabel(client), modifier = Modifier.weight(1f),
                maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelMedium)
            if (status.isNotBlank()) Text(status, style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            FilledIconButton(
                onClick = { act(if (state?.active == true) ChatAction.Stop(state.turnId) else ChatAction.Send(tab.draft, files = files.items)) },
                enabled = online && (if (active) tab.writable else files.available &&
                    (supported || files.items.isEmpty()) && tab.canSendWith(files.items)),
                colors = IconButtonDefaults.filledIconButtonColors(containerColor = MaterialTheme.colorScheme.onSurface,
                    contentColor = MaterialTheme.colorScheme.surface),
            ) {
                if (active) Box(Modifier.size(12.dp).background(LocalContentColor.current, RoundedCornerShape(2.dp))
                    .semantics { contentDescription = "停止本轮" })
                else Icon(Icons.AutoMirrored.Outlined.ArrowForward, "发送消息", Modifier.size(20.dp).rotate(-90f))
            }
        }
    }
}

@Composable internal fun ChatMessage(client: String, message: RemoteMessage) {
    if (message.role == "user") {
        Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
            SelectionContainer {
                Text(message.text, lineHeight = 26.sp, modifier = Modifier.padding(start = 32.dp)
                    .background(MaterialTheme.colorScheme.surfaceVariant, RoundedCornerShape(20.dp, 20.dp, 4.dp, 20.dp))
                    .padding(horizontal = 16.dp, vertical = 12.dp))
            }
        }
    } else {
        val clipboard = LocalClipboardManager.current
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            ClientIcon(client, Modifier.size(20.dp))
            Text(clientLabel(client), style = MaterialTheme.typography.titleSmall)
        }
        SelectionContainer { ChatMarkdown(message.text) }
        IconButton(onClick = { clipboard.setText(AnnotatedString(message.text)) }) {
            Icon(painterResource(R.drawable.ic_copy), "复制回复", Modifier.size(16.dp),
                tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}
