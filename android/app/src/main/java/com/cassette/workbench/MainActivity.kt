@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)

package com.cassette.workbench

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.graphics.Color as AndroidColor
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import android.util.Base64
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.AccountCircle
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.MoreVert
import androidx.compose.material.icons.outlined.Home
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.Star
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.ViewModelProvider
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.google.zxing.client.android.Intents
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.util.Locale

class MainActivity : ComponentActivity() {
    private val verification = DeviceVerification(this)
    private lateinit var model: WorkbenchModel
    private lateinit var updates: WorkbenchUpdates
    private var immersiveFullscreen = false
    fun setImmersiveFullscreen(enabled: Boolean) {
        immersiveFullscreen = enabled
        window.attributes = window.attributes.apply {
            layoutInDisplayCutoutMode = if (enabled) WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                else WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_DEFAULT
        }
        WindowCompat.getInsetsController(window, window.decorView).apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            if (enabled) hide(WindowInsetsCompat.Type.systemBars()) else show(WindowInsetsCompat.Type.systemBars())
        }
    }
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && immersiveFullscreen) setImmersiveFullscreen(true)
    }
    private val termuxPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (::model.isInitialized) {
            model.environmentChanged()
            if (granted) model.connect()
        }
    }
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        model = ViewModelProvider(this)[WorkbenchModel::class.java]
        updates = ViewModelProvider(this)[WorkbenchUpdates::class.java]
        setContent { WorkbenchApp(model, updates) { termuxPermission.launch(TERMUX_PERMISSION) } }
    }
    override fun onResume() { super.onResume(); if (::model.isInitialized) model.environmentChanged() }
    override fun onStart() { super.onStart(); model.verification = verification; model.setForeground(true); updates.setForeground(true) }
    override fun onPostResume() { super.onPostResume(); verification.resume() }
    override fun onPause() { verification.pause(); super.onPause() }
    override fun onStop() {
        if (model.verification === verification) model.verification = null
        updates.setForeground(false); model.setForeground(false); super.onStop()
    }
    override fun onDestroy() { verification.close(); super.onDestroy() }
}

@Composable
fun WorkbenchApp(model: WorkbenchModel, updates: WorkbenchUpdates, requestTermuxPermission: () -> Unit) {
    val palette = model.appearanceMode.palette(isSystemInDarkTheme())
    CompositionLocalProvider(LocalWorkbenchPalette provides palette) {
    MaterialTheme(colorScheme = palette.scheme()) {
        var remoteSetup by rememberSaveable { mutableStateOf(!model.localExecution) }
        var page by rememberSaveable { mutableIntStateOf(0) }
        var fullscreen by rememberSaveable { mutableStateOf(false) }
        var chatOverview by rememberSaveable(model.selectedSession, model.terminalRevealVersion) { mutableStateOf(false) }
        val taskEditor = rememberSaveable(model.selectedSession, model.terminalRevealVersion) { mutableStateOf(false) }
        fun prepareTask(project: TaskProject?) {
            if (project != null && !project.canPrepare(model.localExecution, model.runtimeEnvironment)) return
            if (model.localExecution) model.updateOptions(model.options.copy(
                workspace = project?.path ?: model.options.workspace, mode = "new"))
            fullscreen = false
            chatOverview = true
            taskEditor.value = true
        }
        val selectedChat = model.sessions.firstOrNull { it.id == model.selectedSession && it.isChat }
        val focusedChat = selectedChat.takeIf { page == 0 && !chatOverview }
        val activity = LocalContext.current as? MainActivity
        SideEffect {
            activity?.let {
                WindowCompat.getInsetsController(it.window, it.window.decorView).apply {
                    isAppearanceLightStatusBars = palette == WorkbenchPalette.light
                    isAppearanceLightNavigationBars = palette == WorkbenchPalette.light
                }
            }
        }
        DisposableEffect(fullscreen, page, activity) {
            activity?.setImmersiveFullscreen(fullscreen && page == 0)
            onDispose { activity?.setImmersiveFullscreen(false) }
        }
        val terminalInput = page == 0 && model.terminalInputSession.isNotBlank() &&
            WindowInsets.ime.getBottom(LocalDensity.current) > 0
        BackHandler(page != 0) { page = 0 }
        BackHandler(fullscreen) { fullscreen = false }
        BackHandler(focusedChat != null) { fullscreen = false; chatOverview = true }
        Scaffold(
            modifier = Modifier.fillMaxSize().imePadding(),
            contentWindowInsets = if (fullscreen && page == 0) WindowInsets(0, 0, 0, 0) else ScaffoldDefaults.contentWindowInsets,
            topBar = { if (!fullscreen && !terminalInput && focusedChat == null) TopAppBar(title = { Column {
                Text("Agent 工作台", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val connection = if (model.bridgeReconnecting) "正在重连" else if (model.connected) "本地已连接" else "环境未连接"
                Text(if (BuildConfig.DEBUG) "开发预览 · $connection" else connection,
                    style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            } }, actions = {
                AppearanceMenu(model)
                ActionIcon(R.drawable.ic_permission, "本地权限", model.localExecution) { model.showAgentPermissions = true }
                ActionIcon(R.drawable.ic_tools, "本地工具", model.localExecution) { model.showTools = true }
                ActionIcon(R.drawable.ic_update, updates.nextVersion?.let { "可更新至 $it" } ?: "检查更新",
                    hasUpdate = updates.nextVersion != null, onClick = updates::open)
            }) },
            bottomBar = { if (!fullscreen && !terminalInput && focusedChat == null) NavigationBar {
                listOf("工作区", "调用配置", "运行环境").forEachIndexed { index, label ->
                    NavigationBarItem(selected = page == index, onClick = { if (index == 2 && page != 2) remoteSetup = !model.localExecution; page = index }, label = { Text(label) }, icon = {
                        Icon(when (index) { 0 -> Icons.Outlined.Home; 1 -> Icons.Outlined.AccountCircle; else -> Icons.Outlined.Settings }, label)
                    })
                }
            } },
        ) { padding ->
            Column(Modifier.fillMaxSize().padding(padding)) {
                if (page == 0 && !fullscreen && !terminalInput) PhoneAuthenticatorEntry(model)
                if (focusedChat != null) {
                    ChatWorkspace(model, focusedChat, Modifier.fillMaxSize(), ::prepareTask) {
                        fullscreen = false
                        chatOverview = true
                    }
                } else {
                    if (model.error.isNotBlank()) Notice(model.error, true)
                    else if (model.notice.isNotBlank() && !fullscreen && !terminalInput) Notice(model.notice, false)
                    when (page) {
                        0 -> WorkspaceScreen(model, fullscreen, terminalInput, taskEditor, ::prepareTask,
                            { fullscreen = !fullscreen }, { destination ->
                                fullscreen = false
                                remoteSetup = destination == 3 || !model.localExecution
                                page = if (destination == 3) 2 else destination
                            }, { chatOverview = false })
                        1 -> ProfilesScreen(model)
                        else -> EnvironmentScreen(model, requestTermuxPermission, remoteSetup, { remoteSetup = it },
                            openTarget = { prepareTask(null); page = 0 },
                            changeToWorkspace = { chatOverview = true; page = 0 })
                    }
                }
            }
        }
        WorkbenchUpdateDialog(updates, model.sessions.count { it.exitCode == null }, model.busy || model.runtimeInstalling || model.vmBusy)
        if (model.showAgentPermissions) AgentPermissionsDialog(model)
        if (model.showTools) ToolBridgeDialog(model)
    }
    }
}

@Composable private fun Notice(text: String, error: Boolean) {
    Text(text, style = MaterialTheme.typography.bodySmall,
        color = if (error) MaterialTheme.colorScheme.onErrorContainer else MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.fillMaxWidth().background(if (error) MaterialTheme.colorScheme.errorContainer else MaterialTheme.colorScheme.surfaceVariant)
            .padding(horizontal = 18.dp, vertical = 9.dp))
}

@Composable private fun FirstRunChoice(remote: Boolean, modifier: Modifier, changePage: (Int) -> Unit) {
    OutlinedCard(onClick = { changePage(if (remote) 3 else 2) }, modifier = modifier) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(if (remote) "连接电脑或服务器" else "在手机上运行", style = MaterialTheme.typography.titleMedium)
            Text(if (remote) "扫码接续电脑任务，或添加 SSH 服务器。手机无需安装 Agent。"
                else "用 Termux 在手机上运行项目，无需电脑。")
        }
    }
}

@Composable private fun WorkspaceScreen(model: WorkbenchModel, fullscreen: Boolean, terminalInput: Boolean,
    taskEditor: MutableState<Boolean>, prepareTask: (TaskProject?) -> Unit, toggleFullscreen: () -> Unit, changePage: (Int) -> Unit, showChat: () -> Unit) {
    // TabRow subcomposes its contents later. Capture one immutable list so
    // removing the selected last tab cannot mix its old index with new tabs.
    val sessions = model.sessions
    val selectedSession = sessions.firstOrNull { it.id == model.selectedSession } ?: sessions.firstOrNull()
    var expanded by taskEditor
    var selectModel by remember { mutableStateOf(false) }
    var confirmResume by remember { mutableStateOf(false) }
    var showHistory by remember { mutableStateOf(false) }
    var projectsOpen by remember { mutableStateOf(false) }
    var allHistoryProjects by remember { mutableStateOf(false) }
    var confirmCompatibility by remember { mutableStateOf(false) }
    var closeTabPending by remember { mutableStateOf<TerminalSession?>(null) }
    var newTerminalMenu by rememberSaveable { mutableStateOf(false) }
    var splitEnabled by rememberSaveable { mutableStateOf(false) }
    var splitOtherSessionId by rememberSaveable { mutableStateOf("") }
    fun switchTask(id: String) {
        val target = model.sessions.firstOrNull { it.id == id } ?: return
        val previous = model.selectedSession
        if (splitEnabled && splitOtherSessionId == id) splitOtherSessionId = previous
        expanded = false
        model.selectedSession = target.id
        if (target.isChat) showChat()
    }
    val screen = LocalConfiguration.current
    val tablet = screen.smallestScreenWidthDp >= 600
    val phoneOverview = !tablet && selectedSession?.isChat == true && !fullscreen && !terminalInput
    val configHeight = minOf(480.dp, screen.screenHeightDp.dp / 2)
    val taskScroll = rememberScrollState()
    val empty = sessions.isEmpty()
    val firstRun = empty && model.localExecution && !model.connected && !model.termux.configured && model.sshTargets.isEmpty()
    val overviewScroll = rememberScrollState()
    var advanced by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(expanded) { if (expanded) taskScroll.scrollTo(0) }
    BackHandler(expanded && !fullscreen && !terminalInput) { expanded = false }
    LaunchedEffect(sessions.map { it.id }, model.selectedSession) {
        val available = sessions.filterNot { it.isChat }.map { it.id }.filter { it != model.selectedSession }
        if (splitOtherSessionId !in available) splitOtherSessionId = available.firstOrNull().orEmpty()
        if (available.isEmpty()) splitEnabled = false
    }
    Column(Modifier.fillMaxSize().then(if (empty) Modifier.verticalScroll(overviewScroll) else Modifier)) {
        if (!fullscreen && !terminalInput) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(if (firstRun) "在哪里工作？" else if (empty || expanded) "新建任务" else if (phoneOverview) "已打开的任务" else selectedSession?.title.orEmpty(), fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(if (firstRun) "之后可以随时切换" else if (empty || expanded) model.executionName else if (phoneOverview) "${sessions.size} 个任务 · 点按切换" else selectedSession?.workspace.orEmpty(),
                        style = MaterialTheme.typography.labelSmall, maxLines = 1, overflow = TextOverflow.Ellipsis, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (!empty && !phoneOverview) TextButton(onClick = { projectsOpen = true }) { Text("任务") }
                if (!firstRun && ((model.localExecution && model.runtimeEnvironment == "debian") || model.remoteWorkbench != null)) ActionIcon(R.drawable.ic_history, "恢复最近对话", model.connected && !model.busy) {
                    allHistoryProjects = true
                    showHistory = true
                }
                if (!empty) TextButton(onClick = { if (expanded) expanded = false else prepareTask(null) }) { Text(if (!expanded) "新建任务" else if (phoneOverview) "返回列表" else "收起") }
            }
            if (firstRun) {
                BoxWithConstraints(Modifier.fillMaxWidth().padding(16.dp)) {
                    if (maxWidth >= 568.dp) {
                        Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min), horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                            FirstRunChoice(false, Modifier.weight(1f).fillMaxHeight(), changePage)
                            FirstRunChoice(true, Modifier.weight(1f).fillMaxHeight(), changePage)
                        }
                    } else {
                        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            FirstRunChoice(false, Modifier.fillMaxWidth(), changePage)
                            FirstRunChoice(true, Modifier.fillMaxWidth(), changePage)
                        }
                    }
                }
            } else if (empty || expanded) Column(Modifier.fillMaxWidth()
                .then(when {
                    empty -> Modifier
                    phoneOverview -> Modifier.weight(1f).verticalScroll(taskScroll)
                    else -> Modifier.heightIn(max = configHeight).verticalScroll(taskScroll)
                })
                .padding(horizontal = 18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                ChoiceField("执行位置", model.executionName, Modifier.fillMaxWidth(),
                    (if (model.localAgentSupported) listOf("local-debian" to "手机本地 · Debian") else listOf("local-shell" to "手机本地 · Shell")) +
                        (if (model.vmSupported) listOf("local-vm" to "手机本地 · Linux VM") else emptyList()) +
                        model.sshTargets.map { it.id to it.label },
                    model::selectExecutionLocation)
                if (!model.localExecution) {
                    Spacer(Modifier.height(8.dp))
                    if (!model.connected) {
                        Text("先连接手机上的 Termux，远程使用不需要安装 Debian 或虚拟机。")
                        Button(onClick = { changePage(3) }, modifier = Modifier.fillMaxWidth()) { Text("准备远程连接") }
                    } else RemoteWorkbenchPanel(model) { all ->
                        allHistoryProjects = all; showHistory = true
                    }
                } else {
                    if (!model.localAgentSupported) Text("Termux 架构 ${model.deviceArchitecture} 没有可用的本地 Agent CLI；工作台仍可运行 Shell，并通过 SSH 连接电脑执行 Agent。",
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                    OutlinedTextField(value = model.options.workspace, onValueChange = { model.updateOptions(model.options.copy(workspace = it)) }, label = { Text("手机项目目录") }, singleLine = true,
                        modifier = Modifier.fillMaxWidth().onFocusChanged { if (it.isFocused) model.terminalFocusChanged("", true) })
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("客户端 · ${clientLabel(model.options.client)}", Modifier.weight(1f), style = MaterialTheme.typography.labelLarge)
                        ClientSelector(model.options.client, agentClients.keys) { model.updateOptions(model.options.copy(client = it)) }
                    }
                    ChoiceField("调用配置", model.profile?.name ?: "添加调用配置", Modifier.fillMaxWidth(), model.profiles.map { it.id to it.name }, model::chooseProfile) { changePage(1) }
                    OutlinedButton(onClick = { if (model.profile == null) changePage(1) else selectModel = true }, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(10.dp)) {
                        Text(model.options.model.ifBlank { "选择模型或手动填写 ID" }, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                        Text("⌄")
                    }
                    if (model.options.client == "agy" && model.profile != null) {
                        val protocols = listOf("openai" to "OpenAI Chat Completions", "genai" to "Gemini GenerateContent")
                        ChoiceField("网关协议", protocols.first { it.first == model.agyProtocol }.second,
                            Modifier.fillMaxWidth(), protocols, model::chooseAgyProtocol)
                    }
                    val supportsNewChat = supportsChat(model.options.client, model.options.mode)
                    if (supportsNewChat) ChatLaunchChoice(model.newLocalChat) { model.newLocalChat = it }
                    val inVm = model.runtimeEnvironment == "vm"
                    if (inVm) {
                        val modes = listOf("new" to "新会话", "continue" to "恢复 VM 最近对话", "resume" to "在 VM 终端选择对话")
                        ChoiceField("会话", modes.firstOrNull { it.first == model.options.mode }?.second ?: "新会话", Modifier.fillMaxWidth(), modes,
                            { model.updateOptions(model.options.copy(mode = it)) })
                    } else if (model.options.mode == "resume") {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text("分支 · ${model.selectedHistory?.title.orEmpty()}", Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                            TextButton(onClick = { model.updateOptions(model.options.copy(mode = "new")) }) { Text("取消分支") }
                        }
                    }
                    val ready = model.connected && model.localAgentSupported && (if (inVm) model.vmInstalled else model.debianInstalled)
                    val action = localTaskAction(ready, model.profile != null, model.options)
                    Button(onClick = {
                        when (action) {
                            TaskAction.Environment -> changePage(2)
                            TaskAction.Profile -> changePage(1)
                            TaskAction.Model -> selectModel = true
                            TaskAction.Directory -> Unit
                            TaskAction.Confirm -> confirmResume = true
                            TaskAction.Start -> model.launch(chat = supportsNewChat && model.newLocalChat)
                        }
                    }, enabled = !model.busy && action != TaskAction.Directory,
                        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                        Text(when (action) {
                            TaskAction.Environment -> "设置运行环境"
                            TaskAction.Profile -> "选择调用配置"
                            TaskAction.Model -> "选择模型"
                            TaskAction.Directory -> "请填写项目目录"
                            TaskAction.Confirm -> if (inVm) "恢复 VM 对话" else "启动分支"
                            TaskAction.Start -> if (supportsNewChat && model.newLocalChat) "新建对话" else "启动 ${clientLabel(model.options.client)} 终端"
                        })
                    }
                    if (!inVm && model.options.mode == "new") Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        val canResume = ready && !model.busy && model.options.workspace.isNotBlank()
                        OutlinedButton(onClick = model::restoreRecentInProject, enabled = canResume, modifier = Modifier.weight(1f)) { Text("继续最近") }
                        OutlinedButton(onClick = { allHistoryProjects = false; showHistory = true }, enabled = canResume, modifier = Modifier.weight(1f)) { Text("创建分支") }
                    }
                    TextButton(onClick = { advanced = !advanced }) { Text(if (advanced) "收起高级设置" else "高级设置 · 思考强度与兼容性") }
                    if (advanced) {
                        ReasoningEffortSlider(model.startupReasoningEffort, model::setStartupReasoningEffort, "启动默认思考强度", model.startupEffortOptions)
                        Text("按客户端、调用配置和模型分别保存；当前会话使用终端旁的入口调整。", style = MaterialTheme.typography.labelSmall)
                        if (model.options.client == "codex" && model.runtimeEnvironment == "debian") Row(verticalAlignment = Alignment.CenterVertically) {
                            Checkbox(checked = model.options.codexCompatibility, onCheckedChange = { enabled ->
                                if (enabled) confirmCompatibility = true else model.updateOptions(model.options.copy(codexCompatibility = false))
                            })
                            Text("Codex 命令兼容模式（关闭 Linux 沙箱，保留按需审批）", style = MaterialTheme.typography.labelSmall)
                        }
                        Text(if (model.runtimeEnvironment == "vm") "Agent 在完整 Linux VM 中执行，模型请求发往所选网关；VM 内可运行 Docker 和系统级任务。首次启动可能需要等待虚拟机就绪。"
                            else "Agent 在手机 Debian 中执行，模型请求发往所选网关。首次启动可能需要选择主题并确认 API Key。",
                            style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(vertical = 9.dp))
                    }
                }
            }
        }
        if (sessions.isEmpty()) {
            if (model.localExecution && model.connected) {
                Text("打开本地终端", Modifier.padding(horizontal = 18.dp), style = MaterialTheme.typography.titleMedium)
                    Row(Modifier.padding(horizontal = 16.dp).horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (model.connected && model.debianInstalled) {
                            Button(onClick = { model.launch(shell = true, shellKind = "debian") }) { Text("打开 Debian Shell") }
                        }
                        if (model.connected && model.vmInstalled && model.vmSupported) {
                            OutlinedButton(onClick = { model.launch(shell = true, shellKind = "vm") }) { Text("打开 Linux VM Shell") }
                        }
                        if (model.connected) TextButton(onClick = { model.launch(shell = true, shellKind = "termux") }) { Text("Termux Shell") }
                    }
            }
        } else {
            if (phoneOverview) {
                if (!expanded) TaskList(model, Modifier.weight(1f), ::switchTask, prepareTask, close = { closeTabPending = it })
            } else BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
                // IME height changes must not tear down the second terminal.
                val canSplit = tablet && maxWidth >= 760.dp && sessions.count { !it.isChat } >= 2 && selectedSession?.isChat != true
                Column(Modifier.fillMaxSize()) {
                    Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(if (selectedSession?.isChat == true) "会话" else "终端", style = MaterialTheme.typography.labelLarge, modifier = Modifier.weight(1f))
                        Text(if (model.localExecution) usageCompact(model.usage) else "电脑用量见桌面工作台", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                        if (model.localExecution) {
                            Box {
                                TextButton(onClick = { newTerminalMenu = true }, enabled = model.connected && !model.busy) { Text("＋ Shell") }
                                DropdownMenu(expanded = newTerminalMenu, onDismissRequest = { newTerminalMenu = false }) {
                                    DropdownMenuItem(text = { Text("Debian Shell") }, onClick = {
                                        newTerminalMenu = false
                                        if (model.debianInstalled) model.launch(shell = true, shellKind = "debian")
                                        else { model.selectRuntimeEnvironment("debian"); changePage(2) }
                                    })
                                    DropdownMenuItem(text = { Text("Termux Shell") }, onClick = {
                                        newTerminalMenu = false
                                        model.launch(shell = true, shellKind = "termux")
                                    })
                                    if (model.vmSupported) DropdownMenuItem(text = { Text(if (model.vmInstalled) "Linux VM Shell · 支持 Docker" else "安装完整 Linux 虚拟机…") }, onClick = {
                                        newTerminalMenu = false
                                        if (model.vmInstalled) model.launch(shell = true, shellKind = "vm")
                                        else { model.selectRuntimeEnvironment("vm"); changePage(2) }
                                    })
                                }
                            }
                        } else {
                            val attention = model.remoteWorkbench?.tasks?.count {
                                it.needsAttention(model.readReply(model.sshTarget?.id.orEmpty(), it.id))
                            } ?: 0
                            val scope = rememberCoroutineScope()
                            TextButton(onClick = {
                                expanded = true
                                scope.launch { taskScroll.scrollTo(0) }
                            }, enabled = model.connected && !model.busy) {
                                Text(if (attention == 0) "电脑会话" else "需我处理 · $attention")
                            }
                        }
                        if (canSplit) TextButton(onClick = {
                            if (!splitEnabled && splitOtherSessionId.isBlank()) {
                                splitOtherSessionId = sessions.firstOrNull { !it.isChat && it.id != model.selectedSession }?.id.orEmpty()
                            }
                            splitEnabled = !splitEnabled
                        }) { Text(if (splitEnabled) "退出分屏" else "分屏") }
                        ActionIcon(if (fullscreen) R.drawable.ic_collapse else R.drawable.ic_fullscreen,
                            if (fullscreen) "退出全屏" else "全屏", onClick = toggleFullscreen)
                    }
                    if (splitEnabled && canSplit) {
                        var otherMenu by rememberSaveable { mutableStateOf(false) }
                        Row(Modifier.fillMaxWidth().padding(start = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text("左侧", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            Spacer(Modifier.weight(1f))
                            Box {
                                TextButton(onClick = { otherMenu = true }) {
                                    Text("右侧：${sessions.firstOrNull { it.id == splitOtherSessionId }?.title ?: "选择终端"}", maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                                DropdownMenu(expanded = otherMenu, onDismissRequest = { otherMenu = false }) {
                                    sessions.filter { !it.isChat && it.id != model.selectedSession }.forEach { candidate ->
                                        DropdownMenuItem(text = { Text(candidate.title, maxLines = 1, overflow = TextOverflow.Ellipsis) }, onClick = {
                                            splitOtherSessionId = candidate.id
                                            otherMenu = false
                                        })
                                    }
                                }
                            }
                        }
                    }
                    TerminalSessionTabs(sessions, selectedSession?.id.orEmpty(), onSelect = ::switchTask,
                        onClose = { closeTabPending = it }, onMove = model::moveSession)
                    val primary = selectedSession ?: sessions.first()
                    val secondary = sessions.firstOrNull { !it.isChat && it.id == splitOtherSessionId && it.id != primary.id }
                    if (primary.isChat) {
                        Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                            OutlinedButton(onClick = showChat) {
                                ClientIcon(primary.client, Modifier.size(20.dp))
                                Spacer(Modifier.width(8.dp))
                                Text("返回对话")
                            }
                        }
                    } else if (splitEnabled && canSplit && secondary != null) {
                        Row(Modifier.weight(1f).fillMaxWidth()) {
                            key(primary.id) {
                                TerminalPanel(model, primary, Modifier.weight(1f), showTitle = true)
                            }
                            Box(Modifier.width(1.dp).fillMaxHeight().background(MaterialTheme.colorScheme.outlineVariant))
                            key(secondary.id) {
                                TerminalPanel(model, secondary, Modifier.weight(1f), showTitle = true)
                            }
                        }
                    } else {
                        key(primary.id) { TerminalPanel(model, primary, Modifier.weight(1f)) }
                    }
                }
            }
        }
    }
    closeTabPending?.let { session ->
        val login = session.client == "ssh-login"
        AlertDialog(
            onDismissRequest = { closeTabPending = null },
            title = { Text(if (login) "断开这台电脑？" else if (session.remoteTarget.isNotEmpty()) "断开此会话？" else if (session.isChat) "关闭此对话？" else "关闭此终端？") },
            text = { Text(when {
                login -> "将关闭平板上的电脑登录通道和此标签；电脑上运行中的任务会继续。"
                session.remoteTarget.isNotEmpty() -> "将移除平板上的会话标签；电脑上的任务会继续运行。"
                session.isChat -> "将停止本地 Agent，未发送的草稿不会保留。"
                else -> "该标签中的 Agent 与 Shell 将停止。"
            }) },
            confirmButton = { TextButton(onClick = { closeTabPending = null; model.close(session.id) }) { Text(if (login || session.remoteTarget.isNotEmpty()) "断开" else if (session.isChat) "关闭对话" else "关闭终端") } },
            dismissButton = { TextButton(onClick = { closeTabPending = null }) { Text("取消") } },
        )
    }
    if (selectModel) ModelPicker(model, onDismiss = { selectModel = false })
    if (projectsOpen) TaskSheet(model, dismiss = { projectsOpen = false }, select = ::switchTask, prepare = prepareTask)
    if (showHistory) HistoryPicker(model, allHistoryProjects, onDismiss = { showHistory = false }, onSelect = {
        showHistory = false
        if (allHistoryProjects) model.restoreOriginal(it)
        else {
            model.chooseHistory(it)
            expanded = true
        }
    })
    if (confirmCompatibility) AlertDialog(onDismissRequest = { confirmCompatibility = false },
        title = { Text("启用 Codex 命令兼容模式？") },
        text = { Text("部分安卓设备的 Debian/PRoot 无法运行 Codex Linux 沙箱，表现为能聊天但命令执行失败。启用后，Codex 将不使用这层文件与网络沙箱，并保留按需审批：是否请求确认由 Codex 决定，普通命令可以直接执行，并非逐条确认。它仍受 Android 的应用隔离限制，但可访问 Termux 及绑定给 Debian 的文件，范围不限于当前项目。仅用于你信任的任务。已运行终端保持原权限，之后新建 Codex 使用此选择，可随时关闭。") },
        confirmButton = { TextButton(onClick = { model.updateOptions(model.options.copy(codexCompatibility = true)); confirmCompatibility = false }) { Text("启用并记住") } },
        dismissButton = { TextButton(onClick = { confirmCompatibility = false }) { Text("保留沙箱") } })
    if (confirmResume) {
        val inVm = model.runtimeEnvironment == "vm"
        AlertDialog(onDismissRequest = { confirmResume = false },
            title = { Text(if (inVm) "从 Linux VM 历史恢复？" else "从历史创建分支？") },
            text = { Text(if (inVm) {
                "在 Linux VM 内查找当前项目和调用配置的会话。历史上下文会发往当前网关，可能产生费用。"
            } else model.selectedHistory?.let {
                "${it.title}\n调用配置：${model.profile?.name.orEmpty()}\n网关：${model.profile?.gateway.orEmpty()}\n模型：${model.options.model}\n\n新分支使用这套配置，保留原对话。"
            }.orEmpty()) },
            confirmButton = { TextButton(onClick = { confirmResume = false; model.launch() }) { Text(if (inVm) "打开 VM 终端" else "创建分支并启动") } },
            dismissButton = { TextButton(onClick = { confirmResume = false }) { Text("取消") } })
    }
}

@Composable private fun HistoryPicker(model: WorkbenchModel, allProjects: Boolean, onDismiss: () -> Unit, onSelect: (LocalConversation) -> Unit) {
    var query by remember { mutableStateOf("") }
    var showArchived by remember { mutableStateOf(false) }
    var historyView by remember { mutableStateOf(if (allProjects) "recent" else "directory") }
    var directory by remember { mutableStateOf<List<String>?>(if (allProjects) null else emptyList()) }
    var archivedProjects by remember { mutableStateOf(false) }
    var selectedProjectId by remember { mutableStateOf<String?>(null) }
    var renameEntry by remember { mutableStateOf<LocalConversation?>(null) }
    var renameText by remember { mutableStateOf("") }
    var projectMenuEntry by remember { mutableStateOf<String?>(null) }
    var createProjectOpen by remember { mutableStateOf(false) }
    var createProjectParent by remember { mutableStateOf<String?>(null) }
    var createProjectName by remember { mutableStateOf("") }
    var renameProject by remember { mutableStateOf<HistoryProject?>(null) }
    var renameProjectText by remember { mutableStateOf("") }
    var deleteProject by remember { mutableStateOf<HistoryProject?>(null) }
    LaunchedEffect(Unit) {
        model.refreshHistory(allProjects)
        model.refreshHistoryProjects()
    }
    fun parts(row: LocalConversation) = row.workspace.replace('\\', '/').split('/').filter(String::isNotBlank)
    val matches = model.history.filter { row ->
        row.archived == showArchived && listOf(row.displayTitle, row.preview, row.workspace, row.model, row.client, clientLabel(row.client), row.projectPath)
            .any { it.contains(query.trim(), ignoreCase = true) }
    }
    val prefix = directory
    val rows = when (historyView) {
        "directory" -> if (prefix == null) matches else matches.filter { parts(it) == prefix }
        "project" -> if (selectedProjectId == null && archivedProjects) emptyList() else matches.filter { it.projectId == selectedProjectId }
        else -> matches
    }
    val folders = if (historyView != "directory" || prefix == null) emptyList() else matches.mapNotNull { row ->
        val path = parts(row)
        if (path.take(prefix.size) == prefix) path.getOrNull(prefix.size) else null
    }.distinct().sorted()
    val flatProjects = remember(model.historyProjects) {
        val result = mutableListOf<Pair<HistoryProject, Int>>()
        fun append(parent: String?, depth: Int) {
            model.historyProjects.filter { it.parentId == parent }.sortedBy { it.name }.forEach {
                result += it to depth
                append(it.id, depth + 1)
            }
        }
        append(null, 0)
        result
    }
    LaunchedEffect(model.historyProjects, archivedProjects) {
        if (model.historyProjects.none { it.id == selectedProjectId && it.archived == archivedProjects }) selectedProjectId = null
    }
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(shape = RoundedCornerShape(20.dp), tonalElevation = 6.dp,
            modifier = Modifier.widthIn(max = 960.dp).fillMaxWidth(0.94f).fillMaxHeight(0.9f)) {
        Column(Modifier.fillMaxSize().padding(20.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(if (allProjects) "恢复最近对话" else "从当前项目的历史创建分支", style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
                if (model.canManageHistoryProjects) TextButton(onClick = { createProjectParent = null; createProjectName = ""; createProjectOpen = true }) { Text("新建项目") }
                ActionIcon(R.drawable.ic_refresh, "刷新", !model.historyLoading && model.historyMutating.isEmpty()) { model.refreshHistory(allProjects); model.refreshHistoryProjects() }
                ActionIcon(R.drawable.ic_close, "关闭", onClick = onDismiss)
            }
            Text((if (model.localExecution) "手机本地" else "电脑 · ${model.executionName}") + " · " +
                if (allProjects) "选择对话后用原配置恢复" else "${model.historyWorkspace}\n分支使用当前选择的配置和模型",
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            if(model.canArchiveHistory) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(selected = !showArchived, onClick = { showArchived = false }, label = { Text("未归档") })
                FilterChip(selected = showArchived, onClick = { showArchived = true }, label = { Text("已归档") })
            } else Text("对话归档需要更新电脑工作台", style = MaterialTheme.typography.labelSmall)
            if (allProjects || model.canManageHistoryProjects) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (allProjects) FilterChip(selected = historyView == "recent", onClick = { historyView = "recent"; directory = null }, label = { Text("最近") })
                if (allProjects) FilterChip(selected = historyView == "directory", onClick = { historyView = "directory"; directory = emptyList() }, label = { Text("按目录") })
                FilterChip(selected = historyView == "project", onClick = { historyView = "project"; selectedProjectId = null; directory = null }, label = { Text("按项目") })
            }
            OutlinedTextField(query, { query = it; if (historyView == "directory" && prefix != null) directory = emptyList() },
                label = { Text("搜索对话、客户端或模型") }, singleLine = true,
                modifier = Modifier.fillMaxWidth().onFocusChanged { if (it.isFocused) model.terminalFocusChanged("", true) })
            if (historyView == "directory" && prefix != null && prefix.isNotEmpty()) {
                TextButton(onClick = { directory = prefix.dropLast(1) }) { Text("‹ 上一级") }
                Text(prefix.joinToString("/", prefix = "/"), maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelSmall)
            }
            if (historyView == "project") {
                if (model.canArchiveHistoryProjects) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilterChip(selected = !archivedProjects, onClick = { archivedProjects = false }, label = { Text("活跃项目") })
                    FilterChip(selected = archivedProjects, onClick = { archivedProjects = true }, label = { Text("已归档项目") })
                } else if (!model.localExecution) Text("项目归档需要更新电脑工作台", style = MaterialTheme.typography.labelSmall)
                if (archivedProjects && flatProjects.none { it.first.archived }) Text("没有已归档项目")
                else if (model.historyProjects.isEmpty()) Text("还没有项目；可以从上方新建项目。", style = MaterialTheme.typography.bodySmall)
                else {
                    Text("项目树", style = MaterialTheme.typography.titleSmall)
                    LazyColumn(Modifier.fillMaxWidth().heightIn(max = 180.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        if (!archivedProjects) item {
                            TextButton(onClick = { selectedProjectId = null }, modifier = Modifier.fillMaxWidth()) {
                                Text("未分类", modifier = Modifier.weight(1f), color = if (selectedProjectId == null) MaterialTheme.colorScheme.primary else LocalContentColor.current)
                                Text("${matches.count { it.projectId == null }} 条")
                            }
                        }
                        items(flatProjects.filter { it.first.archived == archivedProjects }, key = { "project:${it.first.id}" }) { (project, depth) ->
                            Row(Modifier.fillMaxWidth().padding(start = (depth * 16).dp), verticalAlignment = Alignment.CenterVertically) {
                                TextButton(onClick = { selectedProjectId = project.id }, modifier = Modifier.weight(1f)) {
                                    Text(project.name, maxLines = 1, overflow = TextOverflow.Ellipsis,
                                        color = if (selectedProjectId == project.id) MaterialTheme.colorScheme.primary else LocalContentColor.current)
                                    Spacer(Modifier.width(6.dp)); Text("${matches.count { it.projectId == project.id }} 条", style = MaterialTheme.typography.labelSmall)
                                }
                                if (model.canManageHistoryProjects) {
                                    var actionsOpen by remember { mutableStateOf(false) }
                                    Box {
                                        TextButton(onClick = { actionsOpen = true }, enabled = model.historyMutating.isEmpty()) { Text("管理") }
                                        DropdownMenu(expanded = actionsOpen, onDismissRequest = { actionsOpen = false }) {
                                            if (!project.archived) {
                                                DropdownMenuItem(text = { Text("新建子项目") }, onClick = { actionsOpen = false; createProjectParent = project.id; createProjectName = ""; createProjectOpen = true })
                                                DropdownMenuItem(text = { Text("改名") }, onClick = { actionsOpen = false; renameProject = project; renameProjectText = project.name })
                                            }
                                            if (model.canArchiveHistoryProjects) {
                                                DropdownMenuItem(text = { Text(when {
                                                    project.parentArchived -> "随父项目归档"
                                                    project.archived -> "取消项目归档"
                                                    else -> "归档项目"
                                                }) }, enabled = !project.parentArchived, onClick = { actionsOpen = false; model.setProjectArchived(project, !project.archived) })
                                            }
                                            if ((project.archived || !model.canArchiveHistoryProjects) && !project.parentArchived && model.historyProjects.none { it.parentId == project.id }) {
                                                DropdownMenuItem(text = { Text("删除分类", color = MaterialTheme.colorScheme.error) }, onClick = { actionsOpen = false; deleteProject = project })
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            when {
                model.historyLoading -> LinearProgressIndicator(Modifier.fillMaxWidth().padding(top = 10.dp))
                model.historyError.isNotEmpty() -> Text(model.historyError, Modifier.padding(top = 10.dp), color = MaterialTheme.colorScheme.error)
                rows.isEmpty() && folders.isEmpty() -> Text(if (model.localExecution) "暂无匹配的本地对话" else "暂无匹配的电脑对话", Modifier.padding(top = 10.dp))
                else -> LazyColumn(Modifier.fillMaxWidth().weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (historyView == "directory" && prefix != null) items(folders, key = { "folder:$it" }) { folder ->
                        TextButton(onClick = { directory = prefix + folder }, modifier = Modifier.fillMaxWidth()) {
                            Text(folder, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis); Text("›")
                        }
                    }
                    items(rows, key = { it.reference }) { row ->
                        val profile = if (model.localExecution) model.profiles.firstOrNull { it.id == row.profileId }?.name ?: "来源配置未知"
                            else when (row.profileId) {
                                "global" -> "系统 CLI"
                                "official-codex" -> "Codex 官方账号"
                                else -> model.remoteWorkbench?.profiles?.firstOrNull { it.id == row.profileId }?.name ?: "电脑原配置"
                            }
                        var actionsOpen by remember { mutableStateOf(false) }
                        var projectsOpen by remember { mutableStateOf(false) }
                        Column(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surfaceVariant, RoundedCornerShape(10.dp)).padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                TextButton(onClick = { onSelect(row) }, modifier = Modifier.weight(1f), contentPadding = PaddingValues(0.dp)) {
                                    ClientIcon(row.client, Modifier.size(20.dp))
                                    Spacer(Modifier.width(8.dp))
                                    Text(row.displayTitle, modifier = Modifier.weight(1f), maxLines = 2, overflow = TextOverflow.Ellipsis, fontWeight = FontWeight.Medium)
                                }
                                Box {
                                    IconButton(onClick = { actionsOpen = true }) { Icon(Icons.Outlined.MoreVert, "对话操作") }
                                    DropdownMenu(expanded = actionsOpen, onDismissRequest = { actionsOpen = false }) {
                                        DropdownMenuItem(text = { Text("重命名") }, enabled = model.historyMutating.isEmpty(), onClick = {
                                            actionsOpen = false; renameEntry = row; renameText = row.displayTitle
                                        })
                                        if (model.canManageHistoryProjects) DropdownMenuItem(text = { Text("归类") }, enabled = model.historyMutating.isEmpty(), onClick = {
                                            actionsOpen = false; projectsOpen = true
                                        })
                                        if (model.canArchiveHistory) DropdownMenuItem(text = { Text(if (row.archived) "取消归档" else "归档") },
                                            enabled = model.historyArchiving.isEmpty(), onClick = { actionsOpen = false; model.archiveHistory(row) })
                                    }
                                    DropdownMenu(expanded = projectsOpen, onDismissRequest = { projectsOpen = false }) {
                                        DropdownMenuItem(text = { Text("未分类") }, onClick = { projectsOpen = false; model.assignHistoryProject(row, null) })
                                        model.historyProjects.filterNot { it.archived }.forEach { project ->
                                            DropdownMenuItem(text = { Text(project.name) }, onClick = { projectsOpen = false; model.assignHistoryProject(row, project.id) })
                                        }
                                    }
                                }
                            }
                            if (row.preview.isNotBlank() && row.preview != row.displayTitle) Text(row.preview, maxLines = 3, overflow = TextOverflow.Ellipsis,
                                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            Text("${row.model.ifBlank { "模型未知" }} · $profile",
                                style = MaterialTheme.typography.labelSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(row.workspace, style = MaterialTheme.typography.bodySmall, maxLines = 2, overflow = TextOverflow.Ellipsis)
                            if (row.projectPath.isNotBlank()) Text("项目：${row.projectPath}", style = MaterialTheme.typography.labelSmall)
                            Text(java.text.DateFormat.getDateTimeInstance().format(java.util.Date(row.updatedAt * 1000)), style = MaterialTheme.typography.labelSmall)

                        }
                    }
                }
            }
        }
        }
    }
    renameEntry?.let { entry ->
        AlertDialog(onDismissRequest = { renameEntry = null }, title = { Text("重命名会话") },
            text = { OutlinedTextField(renameText, { renameText = it }, label = { Text("会话名称") }, singleLine = true) },
            confirmButton = { TextButton(onClick = { model.renameHistory(entry, renameText); renameEntry = null }) { Text("保存") } },
            dismissButton = { TextButton(onClick = { renameEntry = null }) { Text("取消") } })
    }
    if (createProjectOpen) AlertDialog(onDismissRequest = { createProjectOpen = false }, title = { Text(if (createProjectParent == null) "新建项目" else "新建子项目") },
        text = { OutlinedTextField(createProjectName, { createProjectName = it }, label = { Text("项目名称") }, singleLine = true) },
        confirmButton = { TextButton(onClick = { model.createHistoryProject(createProjectName, createProjectParent); createProjectOpen = false }) { Text("创建") } },
        dismissButton = { TextButton(onClick = { createProjectOpen = false }) { Text("取消") } })
    renameProject?.let { project -> AlertDialog(onDismissRequest = { renameProject = null }, title = { Text("重命名项目") },
        text = { OutlinedTextField(renameProjectText, { renameProjectText = it }, label = { Text("项目名称") }, singleLine = true) },
        confirmButton = { TextButton(onClick = { model.renameHistoryProject(project, renameProjectText); renameProject = null }) { Text("保存") } },
        dismissButton = { TextButton(onClick = { renameProject = null }) { Text("取消") } }) }
    deleteProject?.let { project -> AlertDialog(onDismissRequest = { deleteProject = null }, title = { Text("删除项目？") },
        text = { Text("“${project.name}”中的对话将转入「未分类」，仍可从历史列表恢复。") },
        confirmButton = { TextButton(onClick = { model.deleteHistoryProject(project); deleteProject = null }) { Text("删除", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { deleteProject = null }) { Text("取消") } }) }
}

@Composable internal fun ChoiceField(label: String, value: String, modifier: Modifier = Modifier, choices: List<Pair<String, String>>, choose: (String) -> Unit, empty: () -> Unit = {}) {
    var menu by remember { mutableStateOf(false) }
    Box(modifier) {
        OutlinedButton(onClick = { if (choices.isEmpty()) empty() else menu = true }, modifier = Modifier.fillMaxWidth().heightIn(min = 54.dp), shape = RoundedCornerShape(10.dp), contentPadding = PaddingValues(horizontal = 10.dp, vertical = 5.dp)) {
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.Start) {
                Text(label, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Text(value, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) { choices.forEach { (id, text) -> DropdownMenuItem(text = { Text(text) }, onClick = { menu = false; choose(id) }) } }
    }
}

@Composable private fun ModelPicker(model: WorkbenchModel, onDismiss: () -> Unit) {
    var query by remember { mutableStateOf("") }
    var favoritesOnly by remember { mutableStateOf(false) }
    val profile = model.profile
    val values = profile?.models.orEmpty().filter { it.contains(query, ignoreCase = true) && (!favoritesOnly || it in profile!!.favorites) }
        .sortedWith(compareByDescending<String> { it in profile!!.favorites }.thenBy { it })
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp).navigationBarsPadding()) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("选择模型", style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
                IconButton(onClick = { model.refreshModels() }, enabled = !model.loadingModels) { Icon(Icons.Outlined.Refresh, "刷新模型") }
            }
            OutlinedTextField(query, { query = it }, singleLine = true, label = { Text("搜索模型或输入模型 ID") }, modifier = Modifier.fillMaxWidth())
            Row(verticalAlignment = Alignment.CenterVertically) {
                FilterChip(selected = favoritesOnly, onClick = { favoritesOnly = !favoritesOnly }, label = { Text("收藏") })
                Text("${values.size} 个模型", style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(start = 12.dp))
                Spacer(Modifier.weight(1f))
                if (query.isNotBlank()) TextButton(onClick = { model.updateOptions(model.options.copy(model = query.trim())); onDismiss() }) { Text("使用此 ID") }
            }
            LazyColumn(Modifier.fillMaxWidth().heightIn(max = 420.dp)) {
                if (values.isEmpty()) item { Text(if (model.loadingModels) "正在读取模型…" else "暂无匹配；可刷新列表或手动填写模型 ID", modifier = Modifier.padding(vertical = 20.dp), color = MaterialTheme.colorScheme.onSurfaceVariant) }
                items(values, key = { it }) { value ->
                    Row(Modifier.fillMaxWidth().clickable { model.updateOptions(model.options.copy(model = value)); onDismiss() }.padding(vertical = 3.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(value, modifier = Modifier.weight(1f), maxLines = 2, fontSize = 14.sp)
                        IconButton(onClick = { model.favorite(value) }) { Icon(Icons.Outlined.Star, if (value in profile!!.favorites) "取消收藏 $value" else "收藏 $value", tint = if (value in profile!!.favorites) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant) }
                    }
                }
            }
            Spacer(Modifier.height(12.dp))
        }
    }
}

@Composable private fun ProfilesScreen(model: WorkbenchModel) {
    var adding by remember { mutableStateOf(false) }
    var syncOpen by remember { mutableStateOf(false) }
    var rotating by remember { mutableStateOf<KeyProfile?>(null) }
    var editingConnection by remember { mutableStateOf<KeyProfile?>(null) }
    var removing by remember { mutableStateOf<KeyProfile?>(null) }
    Column(Modifier.fillMaxSize().padding(horizontal = 20.dp)) {
        Row(Modifier.fillMaxWidth().padding(vertical = 14.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("手机本地调用配置", style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
            OutlinedButton(onClick = { syncOpen = true }, contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp)) {
                Text(if (model.vaultSyncStatus.connected) (if (model.vaultSyncStatus.provider == "github_gist") "@${model.vaultSyncStatus.githubLogin}" else "已同步") else "多端同步", maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            FilledTonalButton(onClick = { adding = true }) { Icon(Icons.Outlined.Add, null); Text("添加") }
        }
        Text("每把 Key 记住自己的网关和模型。密钥由 Android Keystore 加密保存在这部手机。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (model.vaultSyncStatus.connected) {
            Spacer(Modifier.height(10.dp))
            OutlinedCard(onClick = { syncOpen = true }, modifier = Modifier.fillMaxWidth()) {
                Row(Modifier.padding(12.dp).fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(
                            if (model.vaultSyncStatus.provider == "github_gist") "已登录 GitHub 同步 · @${model.vaultSyncStatus.githubLogin}" else "已连接 WebDAV 多端同步",
                            style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        )
                        if (model.vaultSyncStatus.lastSyncSummary.isNotBlank()) {
                            Text(model.vaultSyncStatus.lastSyncSummary, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        }
                    }
                    FilledTonalButton(enabled = !model.vaultSyncBusy, onClick = { model.runVaultSync(VaultSyncDirection.MERGE) {} }) {
                        Text(if (model.vaultSyncBusy) "同步中…" else "同步")
                    }
                }
            }
        }
        Spacer(Modifier.height(14.dp))
        LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            if (model.profiles.isEmpty()) item { OutlinedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(20.dp)) { Text("还没有调用配置", fontWeight = FontWeight.Medium); Text("也可以先在工作区打开本地 Shell。", style = MaterialTheme.typography.bodySmall) } } }
            items(model.profiles, key = { it.id }) { profile ->
                Card(onClick = { model.chooseProfile(profile.id) }, colors = CardDefaults.cardColors(containerColor = if (model.options.profileId == profile.id) MaterialTheme.colorScheme.secondaryContainer else MaterialTheme.colorScheme.surfaceVariant)) {
                    Column(Modifier.padding(16.dp).fillMaxWidth()) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(profile.name, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                            if (model.options.profileId == profile.id) Text("当前", style = MaterialTheme.typography.labelMedium)
                        }
                        Text(profile.gateway, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        if(profile.modelCatalogUrl.isNotBlank()) Text("模型目录：" + profile.modelCatalogUrl, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Text("${profile.models.size} 个缓存模型 · ${profile.favorites.size} 个收藏", style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(top = 8.dp))
                        Row(Modifier.horizontalScroll(rememberScrollState())) {
                            TextButton(onClick = { model.refreshModels(profile.id) }, enabled = !model.loadingModels) { Text("刷新模型") }
                            TextButton(onClick = { editingConnection = profile }, enabled = !model.busy) { Text("连接设置") }
                            TextButton(onClick = { rotating = profile }, enabled = !model.busy) { Text("更换 Key") }
                            TextButton(onClick = { removing = profile }) { Text("删除", color = MaterialTheme.colorScheme.error) }
                        }
                    }
                }
            }
            item { UsagePanel(model) }
            item { Spacer(Modifier.height(16.dp)) }
        }
    }
    rotating?.let { profile ->
        var replacement by remember(profile.id) { mutableStateOf("") }
        AlertDialog(onDismissRequest = { if (!model.busy) rotating = null }, title = { Text("更换 Key · ${profile.name}") }, text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(profile.gateway)
                Text("只替换本机加密凭据，不更改网关或发起请求。已运行终端继续使用原配置。")
                OutlinedTextField(replacement, { replacement = it }, label = { Text("新调用 Key") }, singleLine = true, visualTransformation = PasswordVisualTransformation())
                if (model.error.isNotBlank()) Text(model.error, color = MaterialTheme.colorScheme.error)
            }
        }, confirmButton = { TextButton(enabled = !model.busy && replacement.isNotBlank(), onClick = {
            model.replaceProfileKey(profile, replacement) { replacement = ""; rotating = null }
        }) { Text("确认更换") } }, dismissButton = { TextButton(enabled = !model.busy, onClick = { rotating = null }) { Text("取消") } })
    }
    if (adding) AddProfileDialog(model) { adding = false }
    if (syncOpen) VaultSyncDialog(model) { syncOpen = false }
    editingConnection?.let { profile -> AddProfileDialog(model, profile) { editingConnection = null } }
    removing?.let { profile -> AlertDialog(onDismissRequest = { removing = null }, title = { Text("删除调用配置？") }, text = { Text("将删除本机保存的“${profile.name}”及加密 Key。已启动的终端继续使用启动时的配置。") },
        confirmButton = { TextButton(onClick = { model.removeProfile(profile.id); removing = null }) { Text("删除") } }, dismissButton = { TextButton(onClick = { removing = null }) { Text("取消") } }) }
}

@Composable private fun VaultSyncDialog(model: WorkbenchModel, dismiss: () -> Unit) {
    val context = LocalContext.current
    val clipboard = LocalClipboardManager.current
    var tab by rememberSaveable { mutableIntStateOf(0) } // 0: pairing/QR, 1: GitHub, 2: WebDAV
    var pairingCode by rememberSaveable { mutableStateOf("") }
    var pairingPass by remember { mutableStateOf("") }
    var ghToken by remember { mutableStateOf("") }
    var passphrase by remember { mutableStateOf("") }
    var davUrl by rememberSaveable { mutableStateOf("") }
    var davUser by rememberSaveable { mutableStateOf("") }
    var davPass by remember { mutableStateOf("") }
    var allowLan by rememberSaveable { mutableStateOf(false) }
    var includePassInExport by rememberSaveable { mutableStateOf(true) }
    var exportedCode by remember { mutableStateOf("") }
    var errorMsg by remember { mutableStateOf("") }
    var feedbackMsg by remember { mutableStateOf("") }
    var confirmOverwrite by remember { mutableStateOf<VaultSyncDirection?>(null) }

    val scanner = rememberLauncherForActivityResult(ScanContract()) { result ->
        val raw = result.contents?.trim().orEmpty()
        if (raw.isEmpty()) return@rememberLauncherForActivityResult
        if (raw.startsWith(VAULT_PAIRING_PREFIX)) {
            pairingCode = raw
            errorMsg = ""
            feedbackMsg = "已扫描到多端同步码，点击下方「接入并同步」即可完成。"
        } else {
            errorMsg = "扫描结果不是有效的多端同步码（应以 awb-sync://v1/ 开头）。"
        }
    }

    val status = model.vaultSyncStatus
    val busy = model.vaultSyncBusy

    EditorDialog(
        onDismissRequest = { if (!busy) dismiss() },
        title = "多端加密同步",
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text(
                    "跨 Mac / Windows / Android 同步 API 配置、Key 与路由编排。本地 AES-256-GCM 加密，远端仅存密文。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )

                if (status.connected) {
                    Surface(
                        color = MaterialTheme.colorScheme.surfaceVariant,
                        shape = RoundedCornerShape(12.dp),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            Text(
                                if (status.provider == "github_gist") "@${status.githubLogin} · GitHub 私有 Gist"
                                else "WebDAV · ${status.webdavUrl}",
                                fontWeight = FontWeight.SemiBold,
                            )
                            Text(
                                "本机 ${model.profiles.size} 个配置 · 保留 ${status.syncedRouteCount} 个路由方案",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                            if (status.lastSyncSummary.isNotBlank()) {
                                Text(status.lastSyncSummary, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                    }

                    Button(
                        enabled = !busy,
                        modifier = Modifier.fillMaxWidth(),
                        onClick = {
                            errorMsg = ""; feedbackMsg = ""
                            model.runVaultSync(VaultSyncDirection.MERGE) { res ->
                                res.onSuccess { feedbackMsg = it }.onFailure { errorMsg = it.message.orEmpty() }
                            }
                        },
                    ) { Text(if (busy) "正在同步…" else "立即同步（智能合并）") }

                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(
                            enabled = !busy,
                            modifier = Modifier.weight(1f),
                            onClick = { confirmOverwrite = VaultSyncDirection.PUSH },
                        ) { Text("推送覆盖") }
                        OutlinedButton(
                            enabled = !busy,
                            modifier = Modifier.weight(1f),
                            onClick = { confirmOverwrite = VaultSyncDirection.PULL },
                        ) { Text("拉取覆盖") }
                    }

                    HorizontalDivider()
                    Text("同步到其他设备", style = MaterialTheme.typography.labelLarge)
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(includePassInExport, { includePassInExport = it; exportedCode = "" })
                        Text("同步码包含口令（免手动输入，请勿外泄）", style = MaterialTheme.typography.bodySmall)
                    }
                    OutlinedButton(
                        enabled = !busy,
                        modifier = Modifier.fillMaxWidth(),
                        onClick = {
                            errorMsg = ""
                            model.makeVaultPairingCode(includePassInExport)
                                .onSuccess { code ->
                                    exportedCode = code
                                    clipboard.setText(AnnotatedString(code))
                                    feedbackMsg = "已生成并复制同步码，可在 Mac / Windows 粘贴接入。"
                                }
                                .onFailure { errorMsg = it.message.orEmpty() }
                        },
                    ) { Text("生成并复制同步码") }
                    if (exportedCode.isNotEmpty()) {
                        Text(
                            exportedCode,
                            style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                            maxLines = 3,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    TextButton(
                        enabled = !busy,
                        onClick = {
                            model.disconnectVaultSync()
                            exportedCode = ""
                            errorMsg = ""
                            feedbackMsg = "已退出多端同步，本机配置与 Key 完整保留。"
                        },
                    ) { Text("退出多端同步", color = MaterialTheme.colorScheme.error) }
                } else {
                    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        FilterChip(selected = tab == 0, onClick = { tab = 0; errorMsg = "" }, label = { Text("扫码 / 同步码") })
                        FilterChip(selected = tab == 1, onClick = { tab = 1; errorMsg = "" }, label = { Text("GitHub 登录") })
                        FilterChip(selected = tab == 2, onClick = { tab = 2; errorMsg = "" }, label = { Text("WebDAV") })
                    }

                    when (tab) {
                        0 -> {
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                FilledTonalButton(
                                    enabled = !busy,
                                    modifier = Modifier.weight(1f),
                                    onClick = {
                                        val opts = ScanOptions().setDesiredBarcodeFormats(ScanOptions.QR_CODE)
                                            .setPrompt("扫描 Mac 或 Windows 多端同步二维码")
                                            .setBeepEnabled(false).setBarcodeImageEnabled(false)
                                        runCatching { scanner.launch(opts) }.onFailure { errorMsg = "无法打开相机，请粘贴同步码。" }
                                    },
                                ) { Text("扫描电脑二维码") }
                                OutlinedButton(
                                    enabled = !busy,
                                    onClick = {
                                        val pasted = clipboard.getText()?.text?.trim().orEmpty()
                                        if (pasted.startsWith(VAULT_PAIRING_PREFIX)) {
                                            pairingCode = pasted; errorMsg = ""
                                        } else {
                                            errorMsg = "剪贴板中没有有效的 awb-sync://v1/ 同步码。"
                                        }
                                    },
                                ) { Text("粘贴") }
                            }
                            OutlinedTextField(
                                pairingCode,
                                { pairingCode = it; errorMsg = "" },
                                modifier = Modifier.fillMaxWidth(),
                                label = { Text("同步码（awb-sync://v1/...）") },
                                maxLines = 3,
                            )
                            OutlinedTextField(
                                pairingPass,
                                { pairingPass = it },
                                modifier = Modifier.fillMaxWidth(),
                                label = { Text("同步口令（若同步码已包含可留空）") },
                                singleLine = true,
                                visualTransformation = PasswordVisualTransformation(),
                            )
                        }
                        1 -> {
                            OutlinedButton(
                                modifier = Modifier.fillMaxWidth(),
                                onClick = {
                                    val url = "https://github.com/settings/tokens/new?description=Agent%20Workbench%20Sync&scopes=gist"
                                    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                                        .onFailure { errorMsg = "无法打开浏览器，请手动访问 GitHub 创建 gist Token。" }
                                },
                            ) { Text("去 GitHub 创建 gist 专用 Token") }
                            OutlinedTextField(
                                ghToken,
                                { ghToken = it },
                                modifier = Modifier.fillMaxWidth(),
                                label = { Text("GitHub Token（仅需 gist 权限）") },
                                singleLine = true,
                                visualTransformation = PasswordVisualTransformation(),
                            )
                            OutlinedTextField(
                                passphrase,
                                { passphrase = it },
                                modifier = Modifier.fillMaxWidth(),
                                label = { Text("端到端同步口令（至少 6 位）") },
                                singleLine = true,
                                visualTransformation = PasswordVisualTransformation(),
                            )
                        }
                        else -> {
                            OutlinedTextField(
                                davUrl,
                                { davUrl = it },
                                modifier = Modifier.fillMaxWidth(),
                                label = { Text("WebDAV / HTTPS 文件地址") },
                                placeholder = { Text("https://.../agent-workbench-vault.json") },
                                singleLine = true,
                            )
                            OutlinedTextField(
                                davUser,
                                { davUser = it },
                                modifier = Modifier.fillMaxWidth(),
                                label = { Text("用户名（可选，留空用 Bearer）") },
                                singleLine = true,
                            )
                            OutlinedTextField(
                                davPass,
                                { davPass = it },
                                modifier = Modifier.fillMaxWidth(),
                                label = { Text("密码 / Bearer Token（可选）") },
                                singleLine = true,
                                visualTransformation = PasswordVisualTransformation(),
                            )
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Checkbox(allowLan, { allowLan = it })
                                Text("允许可信局域网 HTTP（数据仍端到端加密）", style = MaterialTheme.typography.bodySmall)
                            }
                            OutlinedTextField(
                                passphrase,
                                { passphrase = it },
                                modifier = Modifier.fillMaxWidth(),
                                label = { Text("端到端同步口令（至少 6 位）") },
                                singleLine = true,
                                visualTransformation = PasswordVisualTransformation(),
                            )
                        }
                    }
                }

                if (errorMsg.isNotEmpty()) Text(errorMsg, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
                if (feedbackMsg.isNotEmpty()) Text(feedbackMsg, color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.bodySmall)
            }
        },
        confirmButton = {
            if (!status.connected) {
                val canSubmit = !busy && when (tab) {
                    0 -> pairingCode.trim().isNotEmpty()
                    1 -> ghToken.trim().isNotEmpty() && passphrase.trim().length >= 6
                    else -> davUrl.trim().isNotEmpty() && passphrase.trim().length >= 6
                }
                TextButton(enabled = canSubmit, onClick = {
                    errorMsg = ""; feedbackMsg = ""
                    val handle: (Result<String>) -> Unit = { res ->
                        res.onSuccess { msg ->
                            feedbackMsg = msg
                            ghToken = ""; davPass = ""; passphrase = ""; pairingPass = ""; pairingCode = ""
                        }.onFailure { errorMsg = it.message.orEmpty() }
                    }
                    when (tab) {
                        0 -> model.applyVaultPairingCode(pairingCode, pairingPass, handle)
                        1 -> model.connectVaultSyncGitHub(ghToken, passphrase, "", handle)
                        else -> model.connectVaultSyncWebDav(davUrl, davUser, davPass, passphrase, allowLan, handle)
                    }
                }) { Text(if (busy) "正在同步…" else if (tab == 0) "接入并同步" else "登录并同步") }
            }
        },
        dismissButton = { TextButton(enabled = !busy, onClick = dismiss) { Text(if (status.connected) "完成" else "取消") } },
    )

    confirmOverwrite?.let { dir ->
        AlertDialog(
            onDismissRequest = { confirmOverwrite = null },
            title = { Text(if (dir == VaultSyncDirection.PULL) "确认拉取覆盖本机？" else "确认推送覆盖远端？") },
            text = {
                Text(
                    if (dir == VaultSyncDirection.PULL) "远端保险库将替换这部手机的调用配置与同步路由。"
                    else "这部手机的配置将直接覆盖远端加密保险库。"
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    confirmOverwrite = null; errorMsg = ""; feedbackMsg = ""
                    model.runVaultSync(dir) { res ->
                        res.onSuccess { feedbackMsg = it }.onFailure { errorMsg = it.message.orEmpty() }
                    }
                }) { Text("确认", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = { confirmOverwrite = null }) { Text("取消") } },
        )
    }
}

// Size the dialog against its own window's IME insets. Only the form scrolls.
@Composable private fun EditorDialog(
    onDismissRequest: () -> Unit, title: String, text: @Composable () -> Unit,
    confirmButton: @Composable () -> Unit, dismissButton: @Composable () -> Unit,
) {
    Dialog(onDismissRequest = onDismissRequest,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        Surface(
            modifier = Modifier.safeDrawingPadding().padding(horizontal = 12.dp, vertical = 8.dp)
                .widthIn(max = 480.dp).fillMaxWidth(),
            shape = MaterialTheme.shapes.extraLarge, tonalElevation = 6.dp,
        ) {
            Column(Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) {
                Text(title, style = MaterialTheme.typography.titleLarge, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(vertical = 8.dp))
                Box(Modifier.weight(1f, fill = false)) { text() }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                    dismissButton()
                    confirmButton()
                }
            }
        }
    }
}

@Composable private fun AddProfileDialog(model: WorkbenchModel, profile: KeyProfile? = null, dismiss: () -> Unit) {
    var name by remember { mutableStateOf(profile?.name.orEmpty()) }; var gateway by remember { mutableStateOf(profile?.gateway ?: "https://") }; var key by remember { mutableStateOf("") }
    var sharedCatalog by remember { mutableStateOf(profile?.modelCatalogUrl.isNullOrBlank()) }
    var catalogUrl by remember { mutableStateOf(profile?.modelCatalogUrl.orEmpty()) }
    var validate by remember { mutableStateOf(true) }
    var allowInsecureLan by remember { mutableStateOf(profile?.allowInsecureLan ?: false) }
    EditorDialog(onDismissRequest = { if (!model.busy) dismiss() }, title = if(profile == null) "添加调用配置" else "连接设置 · " + profile.name, text = {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(9.dp)) {
            OutlinedTextField(name, { name = it }, modifier = Modifier.fillMaxWidth(), label = { Text("配置名称") }, singleLine = true)
            OutlinedTextField(gateway, { gateway = it }, modifier = Modifier.fillMaxWidth(), label = { Text("调用 API 基础地址（可含路径）") }, singleLine = true)
            Row(verticalAlignment = Alignment.CenterVertically) { Checkbox(sharedCatalog, { sharedCatalog = it }); Text("模型目录与调用共用地址", style = MaterialTheme.typography.bodySmall) }
            if(!sharedCatalog) {
                OutlinedTextField(catalogUrl, { catalogUrl = it }, modifier = Modifier.fillMaxWidth(), label = { Text("模型目录完整 URL") }, placeholder = { Text("https://服务商/api/paas/v4/models") }, singleLine = true)
                Text("只向此地址读取模型列表，使用同一把调用 Key；请填写服务商可信地址。推理仍使用调用地址。", style = MaterialTheme.typography.labelSmall)
            }
            if(profile == null) OutlinedTextField(key, { key = it }, modifier = Modifier.fillMaxWidth(), label = { Text("网关签发的调用 Key") }, singleLine = true, visualTransformation = PasswordVisualTransformation())
            else Text("保留已有 Key、收藏与对话历史。已运行终端继续使用原配置。", style = MaterialTheme.typography.labelSmall)
            Text("127.0.0.1 指这部手机。电脑上的本机网关需要另外提供可访问地址或安全隧道。", style = MaterialTheme.typography.labelSmall)
            Row(verticalAlignment = Alignment.CenterVertically) { Checkbox(validate, { validate = it }); Text("保存时读取模型列表", style = MaterialTheme.typography.bodySmall) }
            Row(verticalAlignment = Alignment.CenterVertically) { Checkbox(allowInsecureLan, { allowInsecureLan = it }); Text("允许可信局域网 HTTP（Key 会在局域网明文传输）", style = MaterialTheme.typography.bodySmall) }
            Text("可填写 /proxy/v1 等 API 前缀。Antigravity 支持 Chat Completions 或 Gemini GenerateContent，Claude 需 Messages 接口，Codex 需 Responses 接口；仅支持 Chat Completions 的网关不能直接供 Codex 使用。读取列表只发送 GET，不调用模型。", style = MaterialTheme.typography.labelSmall)
            if (model.error.isNotBlank()) Text(model.error, color = MaterialTheme.colorScheme.error)
        }
    }, confirmButton = { TextButton(onClick = {
        val catalog = if(sharedCatalog) "" else catalogUrl
        if(profile == null) model.saveProfile(name, gateway, key, validate, allowInsecureLan, catalog) { key = ""; dismiss() }
        else model.updateProfileConnection(profile.id, name, gateway, catalog, validate, allowInsecureLan, dismiss)
    }, enabled = !model.busy && name.isNotBlank() && (profile != null || key.isNotBlank()) && (sharedCatalog || catalogUrl.isNotBlank())) { Text(if (model.busy) "保存中…" else "保存") } },
        dismissButton = { TextButton(onClick = { key = ""; dismiss() }, enabled = !model.busy) { Text("取消") } })
}

private val setupCommand = """
mkdir -p ~/.termux
grep -qxF 'allow-external-apps=true' ~/.termux/termux.properties 2>/dev/null || printf '\nallow-external-apps=true\n' >> ~/.termux/termux.properties
termux-reload-settings
""".trimIndent()

@Composable private fun EnvironmentScreen(model: WorkbenchModel, requestPermission: () -> Unit,
    remote: Boolean, selectRemote: (Boolean) -> Unit, openTarget: () -> Unit, changeToWorkspace: () -> Unit) {
    val context = LocalContext.current
    val clipboard = LocalClipboardManager.current
    val refreshed = model.environmentRevision
    val version = remember(refreshed) { model.termux.version() }
    val termuxApk = termuxApkUrl(Build.SUPPORTED_ABIS)
    var addingComputer by rememberSaveable { mutableStateOf(false) }
    var scanOnOpen by rememberSaveable { mutableStateOf(false) }
    var removingComputer by remember { mutableStateOf<SshTarget?>(null) }
    LaunchedEffect(model.connected) {
        if (model.connected && !model.runtimeEnvironmentsKnown && model.termux.permitted()) model.connect()
    }
    val stage = setupStage(version != null, model.termux.permitted(), model.connected)
    val scroll = rememberScrollState()
    LaunchedEffect(remote) { scroll.scrollTo(0) }
    Column(Modifier.fillMaxSize().verticalScroll(scroll).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            FilterChip(selected = !remote, onClick = { selectRemote(false) }, label = { Text("手机本地") })
            FilterChip(selected = remote, onClick = { selectRemote(true) }, label = { Text("电脑与服务器") })
        }
        if (remote) {
            Text("接续电脑或在服务器运行", style = MaterialTheme.typography.titleLarge)
            Text("可以先保存设备。连接时只需要 Termux，不需要安装手机端 Agent。", style = MaterialTheme.typography.bodySmall)
            Button(onClick = { scanOnOpen = true; addingComputer = true }, modifier = Modifier.fillMaxWidth()) { Text("扫码接续电脑") }
            OutlinedButton(onClick = { scanOnOpen = false; addingComputer = true }, modifier = Modifier.fillMaxWidth()) { Text("粘贴连接码 / 添加 SSH 服务器") }
        }
        if (stage == SetupStage.Install) {
            OutlinedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("1 · 安装并打开 Termux", fontWeight = FontWeight.SemiBold)
                Text(if (version == null) "尚未检测到 Termux" else "已安装：$version", style = MaterialTheme.typography.bodyMedium)
                Text("安装后先打开一次，等待初始化完成，再返回这里。", style = MaterialTheme.typography.bodySmall)
                Row {
                    TextButton(onClick = { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(termuxApk ?: TERMUX_RELEASE))) }) {
                        Text(if (termuxApk == null) "选择兼容版本" else "下载匹配版本")
                    }
                    TextButton(onClick = { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(TERMUX_RELEASE))) }) { Text("官方发布页") }
                }
            } }
        } else if (stage != SetupStage.Ready) {
            OutlinedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("连接 Termux", fontWeight = FontWeight.SemiBold)
                Text("首次使用：复制下面的命令，在 Termux 中粘贴并按回车，再回到这里。已设置过可直接连接。", style = MaterialTheme.typography.bodySmall)
                Text(setupCommand, fontFamily = FontFamily.Monospace, fontSize = 11.sp)
                OutlinedButton(onClick = {
                    clipboard.setText(AnnotatedString(setupCommand))
                    val intent = context.packageManager.getLaunchIntentForPackage("com.termux")
                    if (intent != null) context.startActivity(intent) else model.message("命令已复制，请手动打开 Termux")
                }) { Text("复制命令并打开 Termux") }
                Button(onClick = { if (stage == SetupStage.Permission) requestPermission() else model.connect() },
                    enabled = !model.busy, modifier = Modifier.fillMaxWidth()) {
                    Text(if (model.busy) "连接中…" else if (stage == SetupStage.Permission) "授权并连接" else "连接 Termux")
                }
            } }
        } else {
            Text("Termux 已连接", color = MaterialTheme.colorScheme.primary)
        }
        if (!remote && stage == SetupStage.Ready) {
            val vm = model.runtimeEnvironment == "vm"
            val available = if (vm) model.vmInstalled && model.vmSupported else model.debianInstalled && model.localAgentSupported
            if (available) {
                Button(onClick = {
                    if (!model.localExecution) model.selectExecutionLocation(if (vm) "local-vm" else "local-debian")
                    openTarget()
                }, enabled = !model.busy, modifier = Modifier.fillMaxWidth()) {
                    Text(if (vm) "使用 Linux VM 新建任务" else "使用 Debian 新建任务")
                }
            }
            OutlinedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("选择手机运行环境", fontWeight = FontWeight.SemiBold)
                Row(verticalAlignment = Alignment.Top) {
                    RadioButton(selected = model.runtimeEnvironment == "debian", onClick = { model.selectRuntimeEnvironment("debian") })
                    Column(Modifier.weight(1f).clickable { model.selectRuntimeEnvironment("debian") }.padding(top = 10.dp)) {
                        Text("Debian 轻量环境 · ${if (model.debianInstalled) "已安装" else "可选安装"}", fontWeight = FontWeight.Medium)
                        Text(if (model.localAgentSupported) "用于所选 Agent、Git、编译和普通测试。共享 Android 内核，开销较低；不能在其中启动 Docker，也不具备系统级 root 权限。"
                            else "Termux 架构 ${model.deviceArchitecture} 没有匹配的官方本地 Agent CLI；仍可打开 Shell，或通过 SSH 电脑运行 Agent。",
                            style = MaterialTheme.typography.bodySmall)
                    }
                }
                HorizontalDivider()
                Row(verticalAlignment = Alignment.Top) {
                    RadioButton(selected = model.runtimeEnvironment == "vm", onClick = { model.selectRuntimeEnvironment("vm") }, enabled = model.vmSupported)
                    Column(Modifier.weight(1f).then(if (model.vmSupported) Modifier.clickable { model.selectRuntimeEnvironment("vm") } else Modifier).padding(top = 10.dp)) {
                        Text("完整 Linux 虚拟机 · ${if (model.vmInstalled) "已安装" else "可选安装"}", fontWeight = FontWeight.Medium)
                        Text("Alpine + Docker，可选装 Agent，独立 Linux 内核与虚拟机内 root。VM 中 Codex 可在虚拟机内安装依赖、管理 Docker 和系统文件；这不会获得 Android root。适合容器、数据库和系统测试；可用时启用 KVM，否则软件模拟较慢。运行时分配 1.5 GB 内存，12 GB 磁盘按实际写入占用。", style = MaterialTheme.typography.bodySmall)
                        Text(if (model.vmSupported) "支持 64 位 ARM64 与 x86_64。安装和拉取容器镜像需联网，已下载的镜像可离线运行。虚拟机按需启动。"
                            else "当前 Termux ABI (${model.vmArchitecture}) 不支持完整 Linux VM。可继续使用 Termux Shell，或通过 SSH 连接电脑运行完整环境。",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                Text("要安装或检查的客户端", style = MaterialTheme.typography.titleSmall)
                Column {
                    agentClients.forEach { (id, label) ->
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Checkbox(checked = id in model.installClients, enabled = !model.runtimeInstalling && !model.busy,
                                onCheckedChange = { checked -> model.installClients = if (checked) model.installClients + id else model.installClients - id })
                            Text(label, Modifier.weight(1f))
                            if (model.runtimeInstallEnvironment == model.runtimeEnvironment) {
                                model.runtimeClientSteps[id]?.let { step ->
                                    Text(step, style = MaterialTheme.typography.labelMedium,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                            }
                        }
                    }
                }
                if (!vm && model.installClients.isEmpty()) Text("请至少选择一个客户端。")
                Button(onClick = model::installRuntime, enabled = version != null && model.termux.permitted() && !model.busy && !model.runtimeInstalling &&
                    (if (model.runtimeEnvironment == "vm") model.vmSupported else model.localAgentSupported && model.installClients.isNotEmpty())) {
                    Text(if (model.busy || model.runtimeInstalling) "准备中…" else if (model.runtimeEnvironment == "vm") "安装 / 检查 Linux VM" else "安装 / 检查 Debian")
                }
                Text(model.runtimeStage, style = MaterialTheme.typography.bodyMedium)
                if (model.busy || model.runtimeInstalling) LinearProgressIndicator(Modifier.fillMaxWidth())
                if (model.runtimeLog.isNotBlank()) {
                    var showLog by remember { mutableStateOf(false) }
                    TextButton(onClick = { showLog = !showLog }) { Text(if (showLog) "收起安装日志" else "查看安装日志") }
                    if (showLog) Text(model.runtimeLog.takeLast(7000), fontFamily = FontFamily.Monospace, fontSize = 11.sp,
                        modifier = Modifier.heightIn(max = 260.dp).verticalScroll(rememberScrollState()))
                }
                Text("仅处理所选环境，不删除另一套环境或现有项目，不调用模型。可按需安装 Codex、Claude 和 Antigravity；工作区可选择 Agent 在 Debian 或 Linux VM 中启动。已有终端保持原环境。", style = MaterialTheme.typography.bodySmall)
            } }
            if (model.vmInstalled) OutlinedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Linux 虚拟机 · ${when (model.vmState) { "running" -> "进程运行中"; "installing" -> "正在安装"; else -> "已停止" }}", fontWeight = FontWeight.SemiBold)
                Text(if (model.vmSupported) "Linux VM 可运行所选 Agent、Docker 和完整系统任务；${if (model.vmAcceleration == "kvm") "KVM 硬件加速可用" else "当前使用 QEMU 软件模拟"}。停止虚拟机会结束其中的 Agent、终端与容器进程，请先保存。"
                    else "此 VM 磁盘与当前 Termux 架构不匹配；可继续保留，停止操作仍可用。", style = MaterialTheme.typography.bodySmall)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (model.vmSupported) Button(onClick = { model.launch(shell = true, shellKind = "vm") { changeToWorkspace() } }, enabled = model.connected && !model.busy && !model.vmBusy && !model.runtimeInstalling) { Text("打开 Linux VM Shell") }
                    OutlinedButton(onClick = { model.controlVirtualMachine(if (model.vmState == "running") "stop" else "start") }, enabled = model.connected && !model.busy && !model.vmBusy && !model.runtimeInstalling && (model.vmSupported || model.vmState == "running")) {
                        Text(if (model.vmBusy) "处理中…" else if (model.vmState == "running") "停止虚拟机" else "启动虚拟机")
                    }
                }
                Text("Linux VM 中可用 /projects 访问手机项目目录；这里的 root 不会授予 Android 系统 root。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            } }
            Text("桥接仅监听手机回环地址，最多同时运行 8 个终端。切后台暂停读取，回前台自动恢复原终端；临时连接失败会自动重试。Termux 被系统终止时任务仍会中断。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (remote && model.sshTargets.isNotEmpty()) {
            Text("已保存的设备", style = MaterialTheme.typography.titleMedium)
            model.sshTargets.forEach { target ->
                OutlinedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(16.dp)) {
                    Text(target.label, fontWeight = FontWeight.Medium)
                    Text(target.destination, style = MaterialTheme.typography.bodySmall)
                    Row {
                        TextButton(enabled = !model.busy && stage == SetupStage.Ready, onClick = {
                            if (model.sshTarget?.id != target.id) model.selectExecutionLocation(target.id)
                            openTarget()
                        }) { Text(if (target.platform.isEmpty()) "配置任务" else "进入工作区") }
                        TextButton(enabled = !model.busy && stage == SetupStage.Ready, onClick = {
                            if (model.sshTarget?.id != target.id) model.selectExecutionLocation(target.id)
                            model.launch(shell = true, onOpened = changeToWorkspace)
                        }) { Text("普通 SSH") }
                        Spacer(Modifier.weight(1f))
                        TextButton(enabled = !model.busy, onClick = { removingComputer = target }) { Text("移除") }
                    }
                } }
            }
            Text("普通 SSH 会新开一个终端，不会接管电脑上的已有任务。", style = MaterialTheme.typography.bodySmall)
        }
        Text("Android ${BuildConfig.RELEASE_VERSION}", style = MaterialTheme.typography.labelSmall)
    }
    if (addingComputer) AddComputerDialog(model, scanOnOpen, openTarget) { addingComputer = false }
    removingComputer?.let { target ->
        AlertDialog(
            onDismissRequest = { removingComputer = null },
            title = { Text("移除「${target.name}」？") },
            text = { Text(if (target.platform.isNotEmpty()) "会清除本机的连接信息和配对密钥。若要在电脑上撤销授权，可删除 SSH 授权列表中标记为 AgentWorkbench-Android-${target.id} 的这一条。"
                else "会移除本机保存的连接信息。") },
            confirmButton = { TextButton(onClick = { removingComputer = null; model.removeSshTarget(target.id) }) { Text("移除") } },
            dismissButton = { TextButton(onClick = { removingComputer = null }) { Text("取消") } },
        )
    }
}

@Composable private fun AddComputerDialog(model: WorkbenchModel, scanOnOpen: Boolean, changeToWorkspace: () -> Unit, dismiss: () -> Unit) {
    val clipboard = LocalClipboardManager.current
    var manual by remember { mutableStateOf(false) }
    var connectionCode by remember { mutableStateOf("") }
    var rememberPhone by remember { mutableStateOf(true) }
    var name by remember { mutableStateOf("") }
    var host by remember { mutableStateOf("") }
    var user by remember { mutableStateOf("") }
    var port by remember { mutableStateOf("") }
    var jump by remember { mutableStateOf("") }
    var scanPending by rememberSaveable { mutableStateOf(scanOnOpen) }
    var scanNotice by remember { mutableStateOf("") }
    val preview = remember(connectionCode) { runCatching { SshTargetPolicy.previewCode(connectionCode) }.getOrNull() }
    val scanner = rememberLauncherForActivityResult(ScanContract()) { result ->
        val value = result.contents
        scanNotice = when {
            result.originalIntent?.getBooleanExtra(Intents.Scan.MISSING_CAMERA_PERMISSION, false) == true ->
                "相机权限未开启，可粘贴连接码。"
            value == null -> "未扫码，可重新扫描或粘贴连接码。"
            runCatching { SshTargetPolicy.previewCode(value) }.isFailure -> "不是有效的工作台 SSH 连接码，请检查电脑上的连接方式。"
            else -> { connectionCode = value.trim(); "" }
        }
    }
    LaunchedEffect(scanPending) {
        if (!scanPending) return@LaunchedEffect
        scanPending = false
        connectionCode = ""; jump = ""; scanNotice = ""
        val options = ScanOptions().setDesiredBarcodeFormats(ScanOptions.QR_CODE)
            .setPrompt("扫描电脑「手机连接」中的 SSH 二维码").setOrientationLocked(false)
            .setBeepEnabled(false).setBarcodeImageEnabled(false)
            .addExtra(Intents.Scan.SHOW_MISSING_CAMERA_PERMISSION_DIALOG, false)
        runCatching { scanner.launch(options) }.onFailure { scanNotice = "无法打开相机，请粘贴连接码。" }
    }
    val connectNow = !manual && model.termux.permitted() && model.termux.version() != null
    EditorDialog(onDismissRequest = dismiss, title = "添加电脑或服务器", text = {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(selected = !manual, onClick = { manual = false }, label = { Text("连接码") })
                FilterChip(selected = manual, onClick = { manual = true }, label = { Text("SSH 服务器") })
            }
            if (manual) {
                OutlinedTextField(name, { name = it }, modifier = Modifier.fillMaxWidth(), label = { Text("服务器名称") }, singleLine = true)
                OutlinedTextField(host, { host = it }, modifier = Modifier.fillMaxWidth(), label = { Text("IP、域名或 SSH 别名") }, singleLine = true)
                OutlinedTextField(user, { user = it }, modifier = Modifier.fillMaxWidth(), label = { Text("用户名（留空用 SSH 配置）") }, singleLine = true)
                OutlinedTextField(port, { port = it }, modifier = Modifier.fillMaxWidth(), label = { Text("端口（留空沿用 SSH 配置）") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number))
            } else {
                Text("在电脑「手机连接」选择局域网 SSH 或 SSH 中转。只扫描自己电脑上的二维码。")
                Row {
                    OutlinedButton(onClick = { scanPending = true }) { Text("扫码连接") }
                    TextButton(onClick = {
                        val pasted = clipboard.getText()?.text.orEmpty().trim()
                        connectionCode = pasted.takeIf { runCatching { SshTargetPolicy.previewCode(it) }.isSuccess }.orEmpty()
                        jump = ""
                        scanNotice = if (connectionCode.isEmpty()) "剪贴板中没有有效的 SSH 连接码。" else ""
                    }) { Text("粘贴连接码") }
                }
                if (scanNotice.isNotEmpty()) Text(scanNotice, style = MaterialTheme.typography.bodySmall)
                if (preview == null) {
                    OutlinedTextField(connectionCode, { connectionCode = it.take(2049); scanNotice = "" }, modifier = Modifier.fillMaxWidth(),
                        label = { Text("电脑连接码") }, maxLines = 3, isError = connectionCode.isNotEmpty())
                } else {
                    Text(preview.name, fontWeight = FontWeight.SemiBold)
                    Text(if (preview.route.isEmpty()) preview.destination else "SSH 中转 · 账号 ${preview.user}")
                    Text("核对电脑指纹：${ComputerDiscoveryPolicy.fingerprint(preview.hostKey)?.take(16)}",
                        fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
                    if (!connectNow) Text("可先保存电脑，再安装并授权 Termux 后连接。", style = MaterialTheme.typography.bodySmall)
                }
                if (preview != null && preview.route.isNotEmpty()) {
                    Text("请先在 Termux 确认中转服务器指纹并配置免交互登录。使用手机自己的别名，需连接到同一服务器账号。")
                    OutlinedTextField(jump, { jump = it }, modifier = Modifier.fillMaxWidth(), label = { Text("Termux 中转 SSH 别名，如 lab") }, singleLine = true)
                }
                if (preview?.remember == true) Row(verticalAlignment = Alignment.CenterVertically) {
                    Checkbox(checked = rememberPhone, onCheckedChange = { rememberPhone = it })
                    Text("账号支持时记住此手机")
                }
            }
            if (model.error.isNotBlank()) Text(model.error, color = MaterialTheme.colorScheme.error)
        }
    }, confirmButton = { TextButton(enabled = !model.busy && (manual || preview != null && (preview.route.isEmpty() || jump.isNotBlank())), onClick = {
        if (manual) model.saveSshTarget(name, host, user, port) {
            dismiss()
            if (model.connected) changeToWorkspace()
        }
        else model.importSshConnection(connectionCode, rememberPhone, jump) {
            dismiss()
            if (connectNow) { changeToWorkspace(); model.connectRemote() }
        }
    }) { Text(if (connectNow) "确认并连接" else "添加") } }, dismissButton = { TextButton(onClick = dismiss) { Text("取消") } })
}


private fun usageNumber(value: Long?): String = value?.toString() ?: "未提供"
private fun usageCompact(value: UsageSummary): String = if (value.inputTokens == null && value.outputTokens == null) "Token 未提供" else "Token ${usageNumber(value.inputTokens)} / ${usageNumber(value.outputTokens)}"

@Composable private fun TerminalPanel(model: WorkbenchModel, session: TerminalSession, modifier: Modifier = Modifier, showTitle: Boolean = false) {
    var reasoningOpen by remember(session.id) { mutableStateOf(false) }
    var effort by remember(session.id) { mutableStateOf("default") }
    var closing by remember { mutableStateOf(false) }
    var terminating by remember { mutableStateOf(false) }
    var attachmentTarget by remember { mutableStateOf("") }
    val attachmentPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) model.uploadRemoteAttachment(attachmentTarget, uri)
    }
    var fontDelta by remember { mutableIntStateOf(0) }
    var keyboardRequest by remember { mutableIntStateOf(0) }
    var scrollRequest by remember { mutableIntStateOf(0) }
    var bottomRequest by remember { mutableIntStateOf(0) }
    var copyRequest by remember { mutableIntStateOf(0) }
    var pasteRequest by remember { mutableIntStateOf(0) }
    var copyText by remember { mutableStateOf<TextFieldValue?>(null) }
    val currentRemote = session.remoteTarget.isNotBlank() && session.remoteTarget == model.sshTarget?.id
    val task = if (currentRemote) model.remoteWorkbench?.tasks?.firstOrNull { it.id == session.remoteId } else null
    val supportsConversation = session.localConversation || currentRemote && session.client == "codex" && (
        model.remoteWorkbench?.capabilities?.contains("conversation") ?: session.conversationOpen)
    val conversation = supportsConversation && session.conversationOpen
    var terminalExpanded by remember(session.id, conversation) { mutableStateOf(false) }
    fun expandTerminal(show: Boolean) {
        // A recreated WebView must never replay a paste or reopen the keyboard.
        pasteRequest = 0; copyRequest = 0; bottomRequest = 0; scrollRequest = 0; keyboardRequest = 0
        terminalExpanded = show
    }
    fun switchView(show: Boolean, reply: Boolean = false) {
        // Remounting the terminal must not repeat an earlier paste or shortcut.
        pasteRequest = 0; copyRequest = 0; bottomRequest = 0; scrollRequest = 0
        keyboardRequest = if (reply && session.canWrite) 1 else 0
        model.showConversation(session.id, show)
    }
    val clipboard = LocalClipboardManager.current
    if(reasoningOpen) AlertDialog(onDismissRequest = { reasoningOpen = false }, title = { Text("当前会话思考强度") }, text = {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            ReasoningEffortSlider(effort, { effort = it }, "选择思考强度", session.effortOptions)
            Text("明确档位只调整强度，保留模型；客户端默认会打开原生设置。填入后请在 CLI 输入框确认并按回车；由客户端确认生效。", style = MaterialTheme.typography.bodySmall)
            Text(ReasoningEffort.command(session.client, effort).orEmpty(), style = MaterialTheme.typography.labelMedium)
            if(session.client == "codex") Text("Codex 原生目录未收录的第三方模型可能拒绝 /model。若提示 Model unavailable，请设置启动默认强度，再自行结束并按原配置恢复对话；无需创建分支。", style = MaterialTheme.typography.bodySmall)
            if(session.client == "claude") Text("Claude 可能把 /effort 选择保存为其默认值；系统 CLI 会话也遵循客户端自身规则。", style = MaterialTheme.typography.bodySmall)
        }
    }, confirmButton = { TextButton(onClick = { if(model.insertReasoningCommand(session.id, effort)) { reasoningOpen = false; keyboardRequest++ } }) { Text("填入当前终端") } },
        dismissButton = { TextButton(onClick = { reasoningOpen = false }) { Text("取消") } })
    Column(modifier.fillMaxSize()) {
        if (session.remoteTarget.isNotEmpty()) Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(session.input.statusLabel, style = MaterialTheme.typography.labelSmall, modifier = Modifier.weight(1f))
            if (supportsConversation) TextButton(onClick = { switchView(!conversation) }, enabled = !session.transferringDraft) {
                Text(if (conversation) "终端" else if (task?.unread(model.readReply(session.remoteTarget, session.remoteId)) == true) "对话 · 新" else "对话")
            }
            if (!session.canWrite) {
                TextButton(onClick = { model.attachRemote(session.remoteId, session.remoteTarget) },
                    enabled = !model.busy && session.input.control !in listOf(RemoteControlState.Checking, RemoteControlState.Unavailable)) { Text("接管输入") }
            } else if (!conversation) Box {
                var menuOpen by remember { mutableStateOf(false) }
                IconButton(onClick = { menuOpen = true }) { Icon(Icons.Outlined.MoreVert, "电脑任务操作") }
                DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                    DropdownMenuItem(text = { Text("传文件/图片") }, enabled = !model.busy, onClick = {
                        menuOpen = false
                        attachmentTarget = session.id
                        attachmentPicker.launch(arrayOf("*/*"))
                    })
                    DropdownMenuItem(text = { Text("结束电脑任务") }, onClick = { menuOpen = false; terminating = true })
                }
            }
        }
        if (session.input.error.isNotBlank()) Notice(session.input.error, true)
        if (session.error.isNotBlank()) Notice(session.error, true)
        if (showTitle) {
            TextButton(onClick = {
                if (conversation) switchView(false, reply = true) else keyboardRequest++
            }, enabled = session.canWrite && !session.transferringDraft, modifier = Modifier.fillMaxWidth(), contentPadding = PaddingValues(horizontal = 10.dp, vertical = 2.dp)) {
                Column(Modifier.fillMaxWidth()) {
                    Text(session.title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(session.workspace, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelSmall)
                }
            }
        }
        if (conversation) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                if (session.localConversation) {
                    TextButton(onClick = { switchView(false) }, enabled = !session.transferringDraft) { Text("返回终端") }
                }
                Spacer(Modifier.weight(1f))
                TextButton(onClick = { expandTerminal(!terminalExpanded) },
                    enabled = !session.transferringDraft && session.exitCode == null) {
                    Text(if (terminalExpanded) "收起原终端" else "展开原终端")
                }
            }
            TerminalConversationPane(model, session, { switchView(false) }, terminalExpanded, { expandTerminal(true) },
                Modifier.weight(if (terminalExpanded) .7f else 1f).fillMaxWidth())
            if (!terminalExpanded) return@Column
            HorizontalDivider()
        }
        Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            if (!conversation && session.localConversation && session.exitCode == null) {
                TextButton(onClick = { switchView(true) }, modifier = Modifier.height(38.dp)) { Text("对话") }
            }
            if (!conversation && session.client in agentClients) ActionIcon(R.drawable.ic_tune, "思考强度", session.canWrite && session.exitCode == null) { model.selectedSession = session.id; reasoningOpen = true }
            if (!conversation) {
                ActionIcon(R.drawable.ic_copy, "复制文本") { copyRequest++ }
                ActionIcon(R.drawable.ic_paste, "粘贴", session.canWrite) { pasteRequest++ }
            }
            ActionIcon(R.drawable.ic_keyboard, "键盘", session.canWrite) { keyboardRequest++ }
            listOf("回车" to "\r", "↑" to "\u001b[A", "↓" to "\u001b[B", "Esc" to "\u001b", "←" to "\u001b[D", "→" to "\u001b[C", "Tab" to "\t", "Ctrl+C" to "\u0003").forEach { (title, value) ->
                TextButton(onClick = { model.send(session.id, value) }, enabled = session.canWrite, contentPadding = PaddingValues(horizontal = 7.dp), modifier = Modifier.height(38.dp).widthIn(min = 40.dp)) { Text(title, fontSize = 11.sp) }
            }
            TextButton(onClick = { scrollRequest-- }, contentPadding = PaddingValues(horizontal = 7.dp), modifier = Modifier.height(38.dp).widthIn(min = 40.dp)) { Text("上翻", fontSize = 11.sp) }
            TextButton(onClick = { scrollRequest++ }, contentPadding = PaddingValues(horizontal = 7.dp), modifier = Modifier.height(38.dp).widthIn(min = 40.dp)) { Text("下翻", fontSize = 11.sp) }
            TextButton(onClick = { bottomRequest++ }, contentPadding = PaddingValues(horizontal = 7.dp), modifier = Modifier.height(38.dp).widthIn(min = 48.dp)) { Text("底部", fontSize = 11.sp) }
            Spacer(Modifier.width(8.dp))
            TextButton(onClick = { fontDelta++ }, contentPadding = PaddingValues(3.dp), modifier = Modifier.width(30.dp)) { Text("A+") }
            TextButton(onClick = { fontDelta-- }, contentPadding = PaddingValues(3.dp), modifier = Modifier.width(30.dp)) { Text("A−") }
            IconButton(onClick = { closing = true }, modifier = Modifier.width(34.dp)) { Icon(Icons.Outlined.Close, "关闭此终端") }
        }
        Box(Modifier.weight(1f).fillMaxWidth()) {
            TerminalSurface(model, session, fontDelta, keyboardRequest, scrollRequest, bottomRequest,
                copyRequest, pasteRequest, { copyText = it }, Modifier.fillMaxSize())
        }
        if (session.exitCode != null) Text("终端已退出：${session.exitCode}", style = MaterialTheme.typography.labelSmall)
    }
    copyText?.let { initial ->
        var snapshot by remember(initial) { mutableStateOf(initial) }
        val focus = remember { FocusRequester() }
        AlertDialog(onDismissRequest = { copyText = null }, title = { Text("复制终端文本") },
            text = {
                Column {
                    Text("长按选字，拖动两端可跨行选择。", style = MaterialTheme.typography.bodySmall)
                    Spacer(Modifier.height(8.dp))
                    OutlinedTextField(
                        value = snapshot, onValueChange = { snapshot = it }, readOnly = true,
                        modifier = Modifier.fillMaxWidth().focusRequester(focus),
                        textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
                        placeholder = { Text("暂无可复制文本") }, minLines = 2, maxLines = 12,
                    )
                    LaunchedEffect(Unit) { focus.requestFocus() }
                }
            },
            confirmButton = { TextButton(enabled = !snapshot.selection.collapsed, onClick = {
                val selected = snapshot.text.substring(snapshot.selection.min, snapshot.selection.max)
                clipboard.setText(AnnotatedString(selected))
                model.message("已复制所选文本")
                copyText = null
            }) { Text("复制所选") } },
            dismissButton = { Row {
                TextButton(enabled = snapshot.text.isNotEmpty(), onClick = {
                    clipboard.setText(AnnotatedString(snapshot.text))
                    model.message("已复制此终端文本")
                    copyText = null
                }) { Text("复制全部") }
                if (session.canWrite) TextButton(onClick = { copyText = null; pasteRequest++ }) { Text("粘贴") }
                TextButton(onClick = { copyText = null }) { Text("关闭") }
            } })
    }
    if (closing) AlertDialog(onDismissRequest = { closing = false }, title = { Text(if (session.remoteTarget.isEmpty()) "关闭此终端？" else "断开此会话？") },
        text = { Text(if (session.remoteTarget.isEmpty()) "该标签中的 Agent 与 Shell 将停止。关闭电脑登录标签只会断开 SSH，电脑任务继续。" else "移除手机标签，电脑上的任务继续运行，可以再次接续。") },
        confirmButton = { TextButton(onClick = { closing = false; model.close(session.id) }) { Text(if (session.remoteTarget.isEmpty()) "关闭终端" else "断开") } }, dismissButton = { TextButton(onClick = { closing = false }) { Text("取消") } })
    if (terminating) AlertDialog(onDismissRequest = { terminating = false }, title = { Text("结束电脑任务？") },
        text = { Text("这会停止电脑上的同一个 Agent 进程，电脑端也会看到任务结束。") },
        confirmButton = { TextButton(onClick = { terminating = false; model.terminateRemote(session.id) }) { Text("结束任务") } },
        dismissButton = { TextButton(onClick = { terminating = false }) { Text("取消") } })
}

private class TerminalCursor(var serial: Long = 0, var fontDelta: Int = 0, var scrollRequest: Int = 0, var bottomRequest: Int = 0, var theme: String = "")

@SuppressLint("SetJavaScriptEnabled")
@Composable private fun TerminalSurface(model: WorkbenchModel, session: TerminalSession, fontDelta: Int, keyboardRequest: Int, scrollRequest: Int, bottomRequest: Int,
    copyRequest: Int, pasteRequest: Int, onCopyText: (TextFieldValue) -> Unit, modifier: Modifier) {
    val context = LocalContext.current
    val palette = LocalWorkbenchPalette.current
    var ready by remember { mutableStateOf(false) }
    val cursor = remember { TerminalCursor() }
    val replayThrough = remember { session.after }
    val handler = remember { Handler(Looper.getMainLooper()) }
    val browser = remember {
        TerminalWebView(context) { model.send(session.id, it) }.apply {
            setOnFocusChangeListener { _, focused -> model.terminalFocusChanged(session.id, focused) }
            setBackgroundColor(AndroidColor.parseColor(palette["base"]))
            settings.javaScriptEnabled = true
            settings.allowFileAccess = false; settings.allowContentAccess = false
            settings.domStorageEnabled = false; settings.textZoom = 100
            addJavascriptInterface(object {
                @JavascriptInterface fun input(value: String) { model.send(session.id, value) }
                @JavascriptInterface fun inputBytes(value: String) { model.sendBytes(session.id, Base64.decode(value, Base64.NO_WRAP)) }
                @JavascriptInterface fun resize(cols: Int, rows: Int) { model.resize(session.id, cols, rows) }
                @JavascriptInterface fun ready() { handler.post { terminalReady = true; ready = true } }
            }, "Workbench")
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?) = true
                override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?): WebResourceResponse {
                    val uri = request?.url
                    val file = uri?.lastPathSegment
                    if (uri?.host != "workbench.local" || file !in setOf("terminal.html", "xterm.js", "addon-fit.js", "xterm.css")) {
                        return WebResourceResponse("text/plain", "UTF-8", 403, "Blocked", emptyMap(), ByteArrayInputStream(ByteArray(0)))
                    }
                    val mime = when { file!!.endsWith(".js") -> "application/javascript"; file.endsWith(".css") -> "text/css"; else -> "text/html" }
                    return WebResourceResponse(mime, "UTF-8", context.assets.open("terminal/$file"))
                }
            }
            loadUrl("https://workbench.local/terminal.html")
        }
    }
    SideEffect { browser.onCopyText = onCopyText }
    DisposableEffect(browser) { onDispose {
        model.terminalFocusChanged(session.id, false)
        browser.setOnFocusChangeListener(null)
        browser.onCopyText = null
        browser.removeJavascriptInterface("Workbench"); browser.destroy()
    } }
    LaunchedEffect(ready, session.canWrite) {
        if (ready && session.canWrite && !session.conversationOpen) {
            browser.requestFocus()
            browser.evaluateJavascript("window.focusTerminal()", null)
            context.getSystemService(android.view.inputmethod.InputMethodManager::class.java).restartInput(browser)
        }
    }
    LaunchedEffect(keyboardRequest, ready) {
        if (ready && keyboardRequest > 0 && session.canWrite) browser.showTerminalKeyboard()
    }
    LaunchedEffect(copyRequest) {
        if (copyRequest > 0) browser.requestCopyText()
    }
    LaunchedEffect(pasteRequest) {
        if (pasteRequest > 0 && session.canWrite) browser.pasteClipboard()
    }
    Box(modifier) {
        AndroidView(factory = { browser }, modifier = Modifier.fillMaxSize(), update = { view ->
            view.inputEnabled = session.canWrite
            if (ready) {
                if (cursor.theme != palette.name) {
                    view.setBackgroundColor(AndroidColor.parseColor(palette["base"]))
                    view.evaluateJavascript("window.setTerminalTheme(${palette.terminalTheme()})", null)
                    cursor.theme = palette.name
                }
                view.evaluateJavascript("window.setInputEnabled(${session.canWrite})", null)
                session.output.filter { it.serial > cursor.serial }.forEach { chunk ->
                    view.evaluateJavascript("window.writeChunk(${JSONObject.quote(chunk.encoded)}, ${chunk.replay || chunk.serial <= replayThrough})", null)
                    cursor.serial = chunk.serial
                }
                if (cursor.fontDelta != fontDelta) {
                    view.evaluateJavascript("window.changeFont(${fontDelta - cursor.fontDelta})", null)
                    cursor.fontDelta = fontDelta
                }
                if (cursor.scrollRequest != scrollRequest) {
                    view.evaluateJavascript("window.scrollByButton(${scrollRequest - cursor.scrollRequest}, ${JSONObject.quote(session.client)})", null)
                    cursor.scrollRequest = scrollRequest
                }
                if (cursor.bottomRequest != bottomRequest) {
                    view.evaluateJavascript("window.jumpToBottom(${JSONObject.quote(session.client)})", null)
                    cursor.bottomRequest = bottomRequest
                }
            }
        })
    }
}
