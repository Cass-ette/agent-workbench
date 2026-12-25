package com.cassette.workbench

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

internal fun taskStatus(tab: TerminalSession, chat: ChatTab, online: Boolean, attention: Boolean): String = when {
    tab.exitCode != null || chat.snapshot?.closed == true -> "已结束"
    !online -> "未连接"
    chat.synced && chat.snapshot?.approval != null -> "待审批"
    chat.pending != null && !chat.busy -> "发送待确认"
    attention -> "需我处理"
    chat.draft.isNotBlank() || tab.conversationDraft.isNotBlank() -> "有草稿"
    chat.synced && chat.snapshot?.active == true -> "处理中"
    tab.isChat -> "对话"
    else -> "终端"
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable internal fun TaskSheet(
    model: WorkbenchModel, dismiss: () -> Unit, select: (String) -> Unit, prepare: (TaskProject?) -> Unit,
) {
    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().fillMaxHeight(.78f).navigationBarsPadding()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("切换任务", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                IconButton(onClick = dismiss) { Icon(Icons.Outlined.Close, "收起任务列表") }
            }
            TaskList(model, Modifier.weight(1f), select = { dismiss(); select(it) }, prepare = { dismiss(); prepare(it) })
            FilledTonalButton(onClick = { dismiss(); prepare(null) }, modifier = Modifier.fillMaxWidth().padding(12.dp)) {
                Text("新建任务 · ${model.executionName}", maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable internal fun TaskList(
    model: WorkbenchModel, modifier: Modifier, select: (String) -> Unit, prepare: (TaskProject) -> Unit,
    close: ((TerminalSession) -> Unit)? = null,
) {
    var query by remember { mutableStateOf("") }
    val needle = query.trim()
    val sessions = model.sessions
    val hosts = model.sshTargets.associate { it.id to it.label }
    fun location(project: TaskProject) = when (project.environment) {
        "remote" -> hosts[project.host] ?: "远端 · ${project.host.take(8)}"
        "vm" -> "手机 · Linux VM"
        "debian" -> "手机 · Debian"
        "termux" -> "手机 · Termux"
        else -> "手机 · 原环境未知"
    }
    val groups = sessions.filter { tab ->
        needle.isEmpty() || listOf(tab.workspace, tab.title, clientLabel(tab.client), location(tab.projectKey()),
            model.chat(tab.id).title(tab)).any { it.contains(needle, ignoreCase = true) }
    }.groupBy { it.projectKey() }
    Column(modifier.fillMaxWidth().padding(horizontal = 12.dp)) {
        if (sessions.size > 3 || query.isNotEmpty()) OutlinedTextField(query, { query = it }, singleLine = true,
            modifier = Modifier.fillMaxWidth(), placeholder = { Text("搜索项目、会话或电脑") },
            trailingIcon = { if (query.isNotEmpty()) IconButton(onClick = { query = "" }) { Icon(Icons.Outlined.Close, "清空搜索") } })
        LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (groups.isEmpty()) item { Text(if (sessions.isEmpty()) "没有打开的任务" else "没有匹配的任务", Modifier.padding(16.dp)) }
            groups.forEach { (project, tabs) ->
                item {
                    Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(location(project), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.primary)
                            Text(project.path.ifBlank { "未指定目录" }, style = MaterialTheme.typography.titleSmall)
                        }
                        if (project.canPrepare(model.localExecution, model.runtimeEnvironment)) {
                            TextButton(onClick = { prepare(project) }) { Text("在此新建") }
                        }
                    }
                }
                items(tabs, key = { it.id }) { tab ->
                    val chat = model.chat(tab.id)
                    val selected = tab.id == model.selectedSession
                    val remote = tab.remoteTarget.isNotBlank()
                    val task = if (remote && tab.remoteTarget == model.sshTarget?.id)
                        model.remoteWorkbench?.tasks?.find { it.id == tab.remoteId } else null
                    val online = if (tab.isChat) model.chatOnline(tab) else model.connected && (!remote || task != null)
                    val status = taskStatus(tab, chat, online, task?.needsAttention(model.readReply(tab.remoteTarget, tab.remoteId)) == true)
                    Surface(onClick = { select(tab.id) }, shape = MaterialTheme.shapes.medium,
                        color = if (selected) MaterialTheme.colorScheme.secondaryContainer else MaterialTheme.colorScheme.surfaceVariant) {
                        Row(Modifier.fillMaxWidth().heightIn(min = 60.dp).padding(start = 12.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f).padding(vertical = 8.dp)) {
                                Text(chat.title(tab), maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyMedium)
                                Text(listOfNotNull(if (selected) "当前" else null, clientLabel(tab.client), status).joinToString(" · "),
                                    style = MaterialTheme.typography.labelMedium)
                            }
                            if (close != null) IconButton(onClick = { close(tab) }) { Icon(Icons.Outlined.Close, "关闭 ${tab.title}") }
                        }
                    }
                }
            }
        }
    }
}
