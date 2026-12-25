package com.cassette.workbench

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.text.style.TextOverflow
import org.json.JSONObject

data class RemoteProfile(val id: String, val name: String, val gateway: String = "", val catalogUrl: String = "", val protocol: String = "openai")
data class RemoteTask(
    val id: String, val title: String, val workspace: String, val running: Boolean, val client: String = "",
    val remoteControl: Boolean? = null, val lastActivity: Long? = null, val phase: String = "",
    val replyId: String = "", val chat: Boolean = false,
) {
    fun unread(lastRead: String?) = running && replyId.isNotBlank() && replyId != lastRead
    fun needsAttention(lastRead: String?) = running &&
        (unread(lastRead) || phase in listOf("failed", "approval", "awaitingReply", "awaiting_input", "awaiting_reply", "awaitingApproval", "awaiting_approval"))
    fun status(): String = listOfNotNull(
        remotePhaseLabel(phase),
        remoteControl?.let { if (it) "移动端控制" else "电脑控制" },
        lastActivity?.let { "最近活动 " + remoteTime(it) },
    ).joinToString(" · ")
}
data class RemoteWorkbench(
    val platform: String, val profiles: List<RemoteProfile>, val tasks: List<RemoteTask>,
    val workspace: String, val profile: String, val client: String, val model: String,
    val codexPermission: String, val claudePermission: String,
    val workspaces: List<String> = emptyList(),
    val capabilities: List<String> = emptyList(),
    val clients: List<String> = listOf("codex", "claude"),
    val agyPermission: String = "unreviewed",
    val phoneAuth: PhoneAuth? = null,
) {
    companion object {
        fun parse(value: JSONObject): RemoteWorkbench {
            require(value.getInt("schema") == 1) { "电脑工作台协议不兼容，请更新两端" }
            val profiles = value.getJSONArray("profiles")
            val sessions = value.getJSONArray("sessions")
            return RemoteWorkbench(value.getString("platform"), (0 until profiles.length()).map {
                val row = profiles.getJSONObject(it); RemoteProfile(row.getString("id"), row.getString("name"),
                    row.optString("gateway"), row.optString("model_catalog_url"),
                    value.optJSONObject("agy_protocols")?.optString(row.getString("id"))?.takeIf { it == "genai" } ?: "openai")
            }, (0 until sessions.length()).map {
                val row = sessions.getJSONObject(it)
                RemoteTask(row.getString("id"), row.getString("title"), row.getString("workspace"), row.optBoolean("running", true), row.optString("client"),
                    row.opt("remote_control") as? Boolean,
                    row.optDouble("last_activity").takeIf { it.isFinite() && it > 0 }?.let { (it * 1000).toLong() },
                    row.optString("phase"), (row.opt("reply_id") as? String).orEmpty(), row.opt("chat") == true)
            }, value.optString("workspace"), value.optString("profile_id"), value.optString("client", "codex"), value.optString("model"),
                value.optJSONObject("permissions")?.optString("codex", "unreviewed") ?: "unreviewed",
                value.optJSONObject("permissions")?.optString("claude", "unreviewed") ?: "unreviewed",
                value.optJSONArray("workspaces").strings(), value.optJSONArray("capabilities").strings(),
                value.optJSONArray("clients")?.strings()?.filter { it in agentClients } ?: listOf("codex", "claude"),
                value.optJSONObject("permissions")?.optString("agy", "unreviewed") ?: "unreviewed",
                PhoneAuth.parse(value.optJSONObject("phone_auth")))
        }
    }
}

@Composable internal fun RemoteWorkbenchPanel(model: WorkbenchModel, history: (Boolean) -> Unit) {
    val target = model.sshTarget ?: return
    if (target.platform.isEmpty()) {
        var project by remember(target.id) { mutableStateOf("~") }
        var client by remember(target.id) { mutableStateOf("codex") }
        Text("在 ${target.name} 上运行", style = MaterialTheme.typography.titleSmall)
        ClientSelector(client, agentClients.keys) { client = it }
        OutlinedTextField(project, { project = it }, label = { Text("远端目录，如 ~/projects/demo") },
            singleLine = true, modifier = Modifier.fillMaxWidth())
        Text("使用服务器上的系统 CLI、账号与权限，不传手机调用 Key。每次启动新进程，断开 SSH 可能结束任务。",
            style = MaterialTheme.typography.bodySmall)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = { model.launch(sshAgent = client, sshProject = project) },
                enabled = model.connected && !model.busy) { Text("连接并启动") }
            TextButton(onClick = { model.launch(shell = true) }, enabled = model.connected && !model.busy) { Text("普通 SSH") }
        }
        return
    }
    val remote = model.remoteWorkbench
    if (target.jump.isNotEmpty()) Text("经 ${target.jump} 接回 ${target.name}。请保持电脑的 SSH 中转运行。")
    if (remote == null) Text("使用电脑上的客户端、项目和对话历史。断开手机不结束电脑任务。", style = MaterialTheme.typography.bodySmall)
    if (remote == null) {
        Button(onClick = model::connectRemote, enabled = !model.busy, modifier = Modifier.fillMaxWidth()) {
            Text(if (model.remoteConnecting) "打开登录终端" else "连接电脑工作台")
        }
    } else Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
        Text("已连接 · ${target.name}", Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
        TextButton(onClick = { model.refreshRemote() }, enabled = !model.busy) { Text("刷新") }
    }
    TextButton(onClick = { model.launch(shell = true) }, enabled = model.connected && !model.busy) { Text("另开 SSH 终端") }
    if (model.remoteMessage.isNotBlank()) Text(model.remoteMessage, style = MaterialTheme.typography.bodySmall)
    if (remote == null) {
        Text("请先在电脑的「手机连接」中允许接续。若出现登录终端，按提示完成验证。", style = MaterialTheme.typography.bodySmall)
        return
    }
    var creating by rememberSaveable(target.id) { mutableStateOf(false) }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        FilterChip(selected = !creating, onClick = { creating = false }, label = { Text("已有会话") })
        FilterChip(selected = creating, onClick = { creating = true }, label = { Text("新建任务") })
    }
    if (!creating) {
        RemoteRunningTasks(model, remote)
        TextButton(onClick = { history(true) }, enabled = !model.busy) { Text("电脑全部项目历史") }
        return
    }
    val scopes = remoteLaunchScopes(model.remoteClient, remote.capabilities)
    ChoiceField("启动方式", scopes.firstOrNull { it.first == model.remoteScope }?.second ?: "请选择启动方式", Modifier.fillMaxWidth(),
        scopes, { model.remoteScope = it })
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
        if (model.remoteScope == "workbench") ChoiceField("电脑调用配置", remote.profiles.firstOrNull { it.id == model.remoteProfile }?.name ?: "选择电脑配置",
            Modifier.weight(1f), remote.profiles.map { it.id to it.name }, model::selectRemoteProfile)
        ClientSelector(model.remoteClient, remote.clients) {
            model.remoteClient = it
            if (it != "codex" && model.remoteScope == "official") model.remoteScope = "workbench"
        }
    }
    if (model.remoteScope == "official") Text("沿用电脑工作台已登录的 ChatGPT 账号。需要登录时请在电脑上完成。", style = MaterialTheme.typography.bodySmall)
    if (model.remoteScope == "workbench") {
        if(remote.capabilities.contains("reasoning-effort")) ReasoningEffortSlider(model.remoteStartupReasoningEffort, model::setRemoteStartupReasoningEffort, "电脑启动默认思考强度", model.remoteEffortOptions)
        OutlinedTextField(value = model.remoteModel, onValueChange = { model.remoteModel = it }, label = { Text("电脑模型 ID") },
            modifier = Modifier.fillMaxWidth().onFocusChanged { if (it.isFocused) model.terminalFocusChanged("", true) }, singleLine = true)
        Row {
            TextButton(onClick = model::loadRemoteModels, enabled = !model.busy) { Text("读取电脑模型") }
            if (model.remoteModels.isNotEmpty()) ChoiceField("模型", model.remoteModel, Modifier.weight(1f), model.remoteModels.map { it to it }, { model.remoteModel = it })
        }
        Text("权限沿用电脑已确认设置：" + when (model.remoteClient) { "agy" -> remote.agyPermission; "claude" -> remote.claudePermission; else -> remote.codexPermission }, style = MaterialTheme.typography.labelSmall)
    }
    OutlinedTextField(value = model.remoteWorkspace, onValueChange = { model.remoteWorkspace = it }, label = { Text("电脑项目目录") },
        modifier = Modifier.fillMaxWidth().onFocusChanged { if (it.isFocused) model.terminalFocusChanged("", true) }, singleLine = true)
    val directories = (remote.workspaces + remote.tasks.map { it.workspace } + remote.workspace).filter(String::isNotBlank).distinct()
    if (directories.isNotEmpty()) ChoiceField("选择电脑已有项目", model.remoteWorkspace, Modifier.fillMaxWidth(), directories.map { it to it }, { model.remoteWorkspace = it })
    val supportsNewChat = supportsChat(model.remoteClient, scope = model.remoteScope, host = remote.capabilities)
    if (supportsNewChat) ChatLaunchChoice(model.newRemoteChat) { model.newRemoteChat = it }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Button(onClick = { model.launchRemote(chat = supportsNewChat && model.newRemoteChat) }, enabled = !model.busy) {
            Text(if (supportsNewChat && model.newRemoteChat) "新建对话" else "新建会话")
        }
        TextButton(onClick = { model.launchRemote("recent") }, enabled = !model.busy) { Text("恢复最近对话") }
        if (model.remoteScope == "workbench") TextButton(onClick = { history(false) }, enabled = !model.busy) { Text("从历史创建分支") }
    }
    if (model.remoteScope == "workbench") model.selectedHistory?.let { row ->
        Text("分支来源：${row.title}", style = MaterialTheme.typography.bodySmall)
        TextButton(onClick = { model.launchRemote("fork", row) }, enabled = !model.busy) { Text("用当前配置创建分支") }
    }
}

@Composable private fun RemoteRunningTasks(model: WorkbenchModel, remote: RemoteWorkbench) {
    val target = model.sshTarget?.id ?: return
    var attentionOnly by remember(target) { mutableStateOf(false) }
    val running = remote.tasks.filter { it.running }.sortedByDescending { it.lastActivity }
    val pending = running.filter { it.needsAttention(model.readReply(target, it.id)) }
    Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
        Text("电脑会话 · ${running.size}", style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
        FilterChip(selected = attentionOnly, onClick = { attentionOnly = !attentionOnly },
            label = { Text("需我处理 · ${pending.size}") })
    }
    if (running.isEmpty() || (attentionOnly && pending.isEmpty())) {
        Text(if (running.isEmpty()) "电脑上暂无运行中的会话" else "暂无需要处理的会话", style = MaterialTheme.typography.bodySmall)
    }
    (if (attentionOnly) pending else running).forEach { task ->
        val tab = model.sessions.firstOrNull { it.remoteTarget == model.sshTarget?.id && it.remoteId == task.id }
        val action = RemoteTaskAction.forTask(tab != null, remote.capabilities)
        TextButton(onClick = {
            if (task.chat && tab == null) model.openRemoteChat(task)
            else when (action) {
                RemoteTaskAction.ShowTab -> tab?.let { model.showRemoteTab(it.id) }
                RemoteTaskAction.Observe -> model.attachRemote(task.id, observe = true)
                RemoteTaskAction.LegacyAttach -> model.attachRemote(task.id)
            }
        }, enabled = !model.busy && (!task.chat || "chat-v1" in remote.capabilities), modifier = Modifier.fillMaxWidth()) {
            if (task.client in agentClients) {
                ClientIcon(task.client, Modifier.size(20.dp))
                Spacer(Modifier.width(8.dp))
            }
            Column(Modifier.weight(1f)) {
                Text(task.title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(task.workspace, style = MaterialTheme.typography.labelSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (task.unread(model.readReply(target, task.id))) Text("新回复", style = MaterialTheme.typography.labelSmall)
                val status = task.status()
                if (status.isNotBlank()) Text(status, style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Text(if (task.chat && tab == null) "打开对话" else action.label)
        }
    }
}
