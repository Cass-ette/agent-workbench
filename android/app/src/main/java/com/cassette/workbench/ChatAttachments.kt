package com.cassette.workbench

import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.io.File

internal const val MAX_CHAT_FILES = 8
internal const val MAX_CHAT_BYTES = 20 * 1024 * 1024

// Keep drafts in app-private cache. A provider URI may expire or change after the picker returns.
internal data class ChatAttachment(val source: File, val name: String, val size: Long, val thumbnail: Bitmap?)
internal data class ChatFiles(val items: List<ChatAttachment> = emptyList(), val loading: Boolean = false,
    val error: String = "") {
    val available get() = !loading && error.isBlank()
    fun clear() = items.forEach { it.source.delete() }
}

internal val TerminalSession.draftOwner: String get() = if (remoteTarget.isNotEmpty())
    "remote:$remoteTarget:$remoteId" else "local:$bridgePort:$id"

internal fun attachmentName(display: String?, imageExtension: String?): String {
    val raw = display.orEmpty().substringAfterLast('/').substringAfterLast('\\')
        .replace(Regex("[^\\p{L}\\p{N} ._-]"), "_").trim(' ', '.').ifBlank { "附件" }
    val suffix = imageExtension ?: raw.substringAfterLast('.', "").takeIf { it.length in 1..12 }
    val stem = if (suffix == null) raw else raw.substringBeforeLast('.')
    return stem.take(52).ifBlank { "附件" } + (suffix?.let { ".$it" } ?: "")
}

internal fun readChatAttachment(context: Context, uri: Uri): ChatAttachment {
    require(uri.scheme == "content") { "请从系统文件选择器选择附件" }
    val resolver = context.contentResolver
    val display = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
        if (it.moveToFirst()) it.getString(0) else null
    }
    val file = File.createTempFile("chat-draft-", ".tmp", context.cacheDir)
    try {
        val size = file.outputStream().use { output ->
            checkNotNull(resolver.openInputStream(uri)) { "无法读取文件" }.use { input ->
                val bytes = ByteArray(65536)
                var total = 0L
                while (true) {
                    val n = input.read(bytes)
                    if (n < 0) break
                    total += n
                    require(total <= MAX_CHAT_BYTES) { "单个附件最多 20 MB" }
                    output.write(bytes, 0, n)
                }
                total
            }
        }
        require(size > 0) { "无法添加空文件" }
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, options)
        val suffix = when (options.outMimeType) {
            "image/png" -> "png"
            "image/jpeg" -> if (display?.endsWith(".jpeg", true) == true) "jpeg" else "jpg"
            "image/webp" -> "webp"
            else -> null
        }
        val name = attachmentName(display, suffix)
        require(suffix != null || name.substringAfterLast('.').lowercase() !in setOf("png", "jpg", "jpeg", "webp")) {
            "图片格式无效，请重新选择"
        }
        val preview = suffix?.let {
            val longest = maxOf(options.outWidth, options.outHeight)
            require(longest in 1..65536) { "无法读取图片尺寸" }
            options.inJustDecodeBounds = false; options.inSampleSize = 1
            while (longest / options.inSampleSize > 192) options.inSampleSize *= 2
            requireNotNull(BitmapFactory.decodeFile(file.path, options)) { "无法读取图片" }
        }
        return ChatAttachment(file, name, size, preview)
    } catch (error: Exception) {
        file.delete()
        throw error
    }
}

@Composable internal fun ChatAttachmentPicker(model: WorkbenchModel, session: TerminalSession, enabled: Boolean) {
    var expanded by remember(session.draftOwner) { mutableStateOf(false) }
    var target by rememberSaveable { mutableStateOf("") }
    val context = LocalContext.current
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        if (target == session.draftOwner && uris.isNotEmpty()) model.addChatFiles(session, uris)
        target = ""
    }
    Box {
        IconButton(onClick = { expanded = true }, enabled = enabled, modifier = Modifier.size(40.dp)) {
            Icon(Icons.Outlined.Add, "添加图片或文件")
        }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            DropdownMenuItem(text = { Text("选择图片或文件") }, onClick = {
                expanded = false
                target = session.draftOwner
                picker.launch(arrayOf("*/*"))
            })
            DropdownMenuItem(text = { Text("粘贴图片或文件") }, onClick = {
                expanded = false
                val clip = context.getSystemService(ClipboardManager::class.java)?.primaryClip
                val uris = if (clip == null) emptyList() else (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
                model.addChatFiles(session, uris)
            })
        }
    }
}

@Composable internal fun ChatAttachmentStrip(model: WorkbenchModel, session: TerminalSession, editable: Boolean) {
    val files = model.files(session)
    if (files.loading) LinearProgressIndicator(Modifier.fillMaxWidth().padding(bottom = 6.dp))
    if (files.error.isNotBlank()) Row(verticalAlignment = Alignment.CenterVertically) {
        Text(files.error, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.error)
        TextButton(onClick = { model.removeChatFile(session, null) }, enabled = editable) { Text("知道了") }
    }
    if (files.items.isEmpty()) return
    Row(Modifier.horizontalScroll(rememberScrollState()).padding(bottom = 6.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        files.items.forEach { file ->
            Surface(shape = RoundedCornerShape(12.dp), color = MaterialTheme.colorScheme.surfaceVariant) {
                Row(Modifier.padding(start = 8.dp, top = 4.dp, bottom = 4.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    file.thumbnail?.let {
                        Image(it.asImageBitmap(), null, Modifier.size(40.dp).clip(RoundedCornerShape(6.dp)),
                            contentScale = ContentScale.Crop)
                    }
                    Column(Modifier.widthIn(max = 118.dp)) {
                        Text(file.name, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelMedium)
                        Text(if (file.thumbnail != null) "图片 · 视觉输入" else "文件 · 路径引用",
                            style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    IconButton(onClick = { model.removeChatFile(session, file) },
                        enabled = editable && !files.loading, modifier = Modifier.size(40.dp)) {
                        Icon(Icons.Outlined.Close, "移除 ${file.name}", Modifier.size(18.dp))
                    }
                }
            }
        }
    }
}
