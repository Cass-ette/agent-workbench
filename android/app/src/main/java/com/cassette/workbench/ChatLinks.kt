package com.cassette.workbench

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.CancellationException
import java.net.URI
import java.net.URLDecoder

internal const val LINK_CALLBACK = "workbench-link://open/"
private val markdown = setOf("md", "mdx", "markdown")
private val previewable = markdown + setOf("rst", "txt", "csv")
private val scheme = Regex("^[A-Za-z][A-Za-z0-9.+-]*:")
private val drive = Regex("^/?[a-zA-Z]:[/\\\\]")
private fun String.invalidLink() = isBlank() || length > 16384 ||
    any { it.isISOControl() || it in '\u202a'..'\u202e' || it in '\u2066'..'\u2069' || it == '\ufffd' }

internal sealed class ChatLink {
    data class Web(val url: String) : ChatLink()
    data class Document(val path: String, val preview: Boolean) : ChatLink()
}

/** The WebView callback has already decoded its transport envelope. Only file
 * destinations need URL decoding here. Keep +, %23 and %25 in filenames intact. */
internal fun chatLink(raw: String, parent: String? = null): ChatLink? {
    if (raw.invalidLink()) return null
    if (raw.startsWith("https://", true) || raw.startsWith("http://", true)) {
        val uri = runCatching { URI(raw) }.getOrNull() ?: return null
        if (uri.host.isNullOrBlank() || uri.rawUserInfo != null || uri.port > 65535 || '\\' in raw) return null
        return ChatLink.Web(raw)
    }
    val target = raw.substringBefore('#').substringBefore('?')
    val decoded = runCatching { URLDecoder.decode(target.replace("+", "%2B"), "UTF-8") }.getOrNull() ?: return null
    if (decoded.invalidLink() || decoded.replace('\\', '/').startsWith("//") ||
        scheme.containsMatchIn(decoded) && !drive.containsMatchIn(decoded)) return null
    val base = parent?.replace('\\', '/')?.substringBeforeLast('/', "").orEmpty()
    val path = if (base.isEmpty() || decoded.startsWith('/') || drive.containsMatchIn(decoded)) decoded
        else base + "/" + decoded
    val preview = path.substringAfterLast('.', "").lowercase() in previewable &&
        path.toByteArray().size <= 4096 && path.split('/', '\\').none { it == ".." }
    return ChatLink.Document(path, preview)
}

internal data class ChatFile(val name: String, val text: String)

internal fun checkedChatFile(path: String, name: String, text: String): ChatFile {
    require(!name.invalidLink() && name == path.substringAfterLast('/').substringAfterLast('\\') &&
        name.substringAfterLast('.', "").lowercase() in previewable)
    require(text.toByteArray().size <= 256 * 1024 && text.none { it.isISOControl() && it !in "\r\n\t" })
    return ChatFile(name, text.removePrefix("\ufeff"))
}

private fun Context.openChatWebLink(url: String) {
    try {
        startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url).normalizeScheme())
            .addCategory(Intent.CATEGORY_BROWSABLE).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    } catch (_: android.content.ActivityNotFoundException) {
        android.widget.Toast.makeText(this, "本机没有可打开此网页的应用", android.widget.Toast.LENGTH_SHORT).show()
    } catch (_: SecurityException) {
        android.widget.Toast.makeText(this, "本机无法打开此网页", android.widget.Toast.LENGTH_SHORT).show()
    }
}

@Composable internal fun chatLinkHandler(model: WorkbenchModel, session: TerminalSession): (String) -> Unit {
    val context = LocalContext.current
    var document by remember { mutableStateOf<ChatLink.Document?>(null) }
    val open: (String) -> Unit = { href ->
        when (val link = chatLink(href, document?.path)) {
            is ChatLink.Web -> context.openChatWebLink(link.url)
            is ChatLink.Document -> document = link
            null -> Unit
        }
    }
    document?.let { target ->
        key(target.path) { ChatFilePreview(model, session, target, open) { document = null } }
    }
    return open
}

@Composable private fun ChatFilePreview(model: WorkbenchModel, session: TerminalSession, target: ChatLink.Document,
                                        open: (String) -> Unit, close: () -> Unit) {
    var file by remember { mutableStateOf<ChatFile?>(null) }
    var loading by remember { mutableStateOf(target.preview) }
    var fallback by remember { mutableStateOf(false) }
    val clipboard = LocalClipboardManager.current
    val colors = LocalWorkbenchPalette.current
    val onLink by rememberUpdatedState(open)
    LaunchedEffect(Unit) {
        if (!target.preview) return@LaunchedEffect
        try {
            file = model.previewChatFile(session, target.path)
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            // Preserve the destination for copying. Never open the host editor
            // or send a second request when the original connection changes.
        } finally {
            loading = false
        }
    }
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize().safeDrawingPadding(), color = MaterialTheme.colorScheme.surface) {
            Column(Modifier.padding(horizontal = 16.dp)) {
                val content = file
                Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                    Text(content?.name ?: "文件预览", style = MaterialTheme.typography.titleMedium,
                        maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                    TextButton(onClick = { clipboard.setText(AnnotatedString(target.path)) }) { Text("复制路径") }
                    TextButton(onClick = close) { Text("关闭") }
                }
                HorizontalDivider()
                Spacer(Modifier.height(12.dp))
                when {
                    loading -> LinearProgressIndicator(Modifier.fillMaxWidth())
                    content == null -> SelectionContainer {
                        Column(Modifier.verticalScroll(rememberScrollState())) {
                            Text("暂时无法预览。仅支持当前项目中不超过 256 KiB 的 UTF-8 文本文档，需连接支持预览的工作台。")
                            Spacer(Modifier.height(12.dp))
                            Text(target.path, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                    content.text.isEmpty() -> Text("文件为空")
                    !fallback && content.name.substringAfterLast('.').lowercase() in markdown -> AndroidView(
                        factory = { TranscriptView(it, { fallback = true }, {}, preview = true) { href -> onLink(href) } },
                        modifier = Modifier.fillMaxSize(),
                        onRelease = { it.destroy() },
                        update = { it.update(listOf(RemoteMessage("assistant", content.text)), colors, 0) },
                    )
                    else -> SelectionContainer {
                        Text(content.text, modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()))
                    }
                }
            }
        }
    }
}
