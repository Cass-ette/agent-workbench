package com.cassette.workbench

import android.annotation.SuppressLint
import android.content.Context
import android.net.Uri
import android.util.Base64
import android.webkit.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import org.json.JSONArray
import org.json.JSONObject

private const val ORIGIN = "https://appassets.androidplatform.net/ChatMarkdown/"
private const val PAGE = ORIGIN + "mobile.html"
private val font = Regex("""vendor/fonts/KaTeX_[A-Za-z0-9]+-[A-Za-z]+\.woff2""")

internal fun chatAssetType(url: String): String? {
    if (!url.startsWith(ORIGIN)) return null
    return when (val path = url.removePrefix(ORIGIN)) {
        "mobile.html" -> "text/html"
        "chat.css", "vendor/katex.min.css" -> "text/css"
        "mobile.js", "chat.js", "math.js", "vendor/katex.min.js", "vendor/markdown-it.min.js" -> "application/javascript"
        else -> if (font.matches(path)) "font/woff2" else null
    }
}

internal fun commonMessages(previous: List<RemoteMessage>, next: List<RemoteMessage>): Int {
    val size = minOf(previous.size, next.size)
    return (0 until size).firstOrNull { previous[it] != next[it] } ?: size
}

internal class TranscriptPosition(val thread: String) {
    var top: Float? = null
    var index = 0
    var offset = 0
}

/** One offline renderer per visible conversation. No JS access to the terminal or the app. */
@SuppressLint("SetJavaScriptEnabled", "ViewConstructor")
internal class TranscriptView(context: Context, private val failed: () -> Unit, val bottom: (Boolean) -> Unit,
                              private val preview: Boolean = false, private val position: TranscriptPosition? = null,
                              private val link: (String) -> Unit) :
    WebView(context) {
    private var ready = false
    private var previous: List<RemoteMessage> = emptyList()
    private var palette: WorkbenchPalette? = null
    private var latest: List<RemoteMessage> = emptyList()
    private var latestPalette: WorkbenchPalette? = null
    private var lastJump = 0

    init {
        settings.apply {
            javaScriptEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            blockNetworkLoads = true
            cacheMode = WebSettings.LOAD_NO_CACHE
        }
        setBackgroundColor(android.graphics.Color.TRANSPARENT)
        setOnScrollChangeListener { _, _, y, _, _ ->
            if (height > 0 && previous.isNotEmpty() && (canScrollVertically(-1) || canScrollVertically(1))) {
                val following = !canScrollVertically(1)
                position?.top = if (following) null else y / resources.displayMetrics.density
                bottom(following)
            }
        }
        webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                val target = request.url.toString()
                if (ready && view.url == PAGE && request.isForMainFrame && request.hasGesture() && !request.isRedirect &&
                    target.startsWith(LINK_CALLBACK)) {
                    link(Uri.decode(target.removePrefix(LINK_CALLBACK)))
                }
                return true
            }
            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse {
                val url = request.url.toString()
                val mime = chatAssetType(url) ?: return WebResourceResponse("text/plain", null, null)
                val data = try { context.assets.open("ChatMarkdown/" + url.removePrefix(ORIGIN)) }
                    catch (_: java.io.IOException) { null }
                return WebResourceResponse(mime, if (mime.startsWith("font/")) null else "UTF-8", data)
            }
            override fun onPageFinished(view: WebView, url: String) {
                if (url == PAGE) {
                    ready = true
                    render()
                }
            }
            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                failed()
                return true
            }
        }
        loadUrl(PAGE)
    }

    fun update(messages: List<RemoteMessage>, colors: WorkbenchPalette, jump: Int) {
        latest = messages
        latestPalette = colors
        render()
        if (jump != lastJump) {
            lastJump = jump
            position?.top = null
            if (ready) evaluateJavascript("window.followChat()", null)
        }
    }

    private fun render() {
        val colors = latestPalette ?: return
        if (!ready || (palette == colors && previous == latest)) return
        val keep = commonMessages(previous, latest)
        val rows = JSONArray()
        for (i in keep until latest.size) {
            val row = latest[i]
            rows.put(JSONObject().put("role", row.role).put("text", row.text))
        }
        val patch = JSONObject().put("keep", keep).put("messages", rows)
            .put("colors", JSONObject(colors.colors).put("heading",
                if (colors == WorkbenchPalette.light) "#ae460c" else colors["peach"]))
            .put("preview", preview).put("title", clientLabel("codex"))
        if (palette == null) {
            val icon = resources.openRawResource(R.drawable.harness_codex).use { it.readBytes() }
            patch.put("icon", Base64.encodeToString(icon, Base64.NO_WRAP))
        }
        if (previous.isEmpty() && latest.isNotEmpty()) position?.top?.let { patch.put("restoreTop", it) }
        previous = latest
        palette = colors
        evaluateJavascript("window.patchChat($patch)") { result ->
            if (result != "true") failed()
            else post { if (isAttachedToWindow && position?.top == null) bottom(!canScrollVertically(1)) }
        }
    }
}

@Composable internal fun ChatTranscript(
    model: WorkbenchModel, session: TerminalSession, thread: String, messages: List<RemoteMessage>, truncated: Boolean, jump: Int,
    reportBottom: (Boolean) -> Unit, modifier: Modifier = Modifier,
) {
    if (messages.isEmpty()) {
        LaunchedEffect(Unit) { reportBottom(false) }
        Spacer(modifier)
        return
    }
    key(session.id, session.remoteTarget, session.remoteId, thread) {
        val position = remember { model.readingPosition(session.id, thread) }
        val palette = LocalWorkbenchPalette.current
        var fallback by remember { mutableStateOf(false) }
        var bottom by remember { mutableStateOf(position.top == null && position.index == 0 && position.offset == 0) }
        var extraJump by remember { mutableIntStateOf(0) }
        val report by rememberUpdatedState(reportBottom)
        val openLink by rememberUpdatedState(chatLinkHandler(model, session))
        LaunchedEffect(bottom) { report(bottom) }
        Column(modifier) {
            if (truncated) Text("仅显示最近的消息", style = MaterialTheme.typography.labelSmall)
            Box(Modifier.fillMaxWidth().weight(1f)) {
                if (fallback) {
                    val list = rememberLazyListState(position.index, position.offset)
                    val initialJump = remember { jump }
                    LaunchedEffect(jump, extraJump) { if (jump != initialJump || extraJump > 0) list.scrollToItem(0) }
                    LaunchedEffect(list) {
                        snapshotFlow { list.firstVisibleItemIndex to list.firstVisibleItemScrollOffset }.collect { (i, offset) ->
                            position.index = i
                            position.offset = offset
                            bottom = i == 0 && offset == 0
                        }
                    }
                    LazyColumn(Modifier.fillMaxSize(), state = list, reverseLayout = true,
                        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.Top)) {
                        items(messages.asReversed()) { message ->
                            Column { ChatMessage(session.client, message) }
                        }
                    }
                } else {
                    AndroidView(
                        factory = { TranscriptView(it, { fallback = true }, { bottom = it }, position = position) { href -> openLink(href) } },
                        modifier = Modifier.fillMaxSize(),
                        onRelease = { it.setOnScrollChangeListener(null); it.destroy() },
                        update = { it.update(messages, palette, jump + extraJump) },
                    )
                }
                if (!bottom) FilledTonalIconButton(onClick = { extraJump++ },
                    modifier = Modifier.align(Alignment.BottomCenter).padding(8.dp)) {
                    Icon(Icons.Outlined.KeyboardArrowDown, "回到最新消息")
                }
            }
        }
    }
}
