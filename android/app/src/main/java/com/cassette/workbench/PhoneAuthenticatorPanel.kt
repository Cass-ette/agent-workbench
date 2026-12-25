package com.cassette.workbench

import android.os.Build
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable internal fun PhoneAuthenticatorEntry(model: WorkbenchModel) {
    val target = model.sshTarget ?: return
    val phone = model.remoteWorkbench?.phoneAuth ?: return
    if (!model.connected || target.platform.isEmpty()) return
    var open by remember(target.id, phone.origin, phone.hostId) { mutableStateOf(false) }
    val supported = Build.VERSION.SDK_INT >= 30
    val identity by produceState<String?>(null, target.id, phone.hostId, phone.origin, phone.candidate, phone.enrolled) {
        value = null
        if (supported) value = withContext(Dispatchers.IO) {
            runCatching { PhoneKey(target, phone).fingerprint().orEmpty() }.getOrDefault("")
        }
    }
    val trusted = identity != null && identity == phone.enrolled
    val count = if (trusted) phone.requests.size else 0
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(if (count > 0) "$count 个浏览器等待确认" else "${target.name} · ${if (trusted) "已绑定" else "浏览器授权"}",
            style = MaterialTheme.typography.bodySmall, maxLines = 1, modifier = Modifier.weight(1f))
        TextButton(onClick = { open = true }) { Text("手机验证器") }
    }
    if (!open) return
    val available = !model.busy && !model.phoneWorking
    AlertDialog(onDismissRequest = { open = false }, title = { Text("手机验证器") }, text = {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(target.name, style = MaterialTheme.typography.titleMedium)
            Text(phone.origin, style = MaterialTheme.typography.bodySmall)
            Text("电脑指纹 ${phone.hostId}", fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
            HorizontalDivider()
            when {
                !supported -> Text("手机验证器需要 Android 11 或更高版本。你仍可在电脑端授权浏览器。")
                identity == null -> Text("正在核对手机密钥…")
                trusted -> {
                    Text("本机指纹 $identity", fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
                    if (count == 0) Text("暂无待确认的浏览器。保持工作台在前台并连接这台电脑。")
                    else Text("请与新浏览器核对电脑和浏览器指纹。仅批准自己的请求；授权会保留，直到在电脑撤销。")
                    phone.requests.forEach { request -> key(request.nonce) {
                        HorizontalDivider()
                        Text("浏览器指纹", style = MaterialTheme.typography.labelMedium)
                        Text(request.id, fontFamily = FontFamily.Monospace)
                        TextButton(onClick = { model.answerLogin(phone, request, LoginDecision.Deny) }, enabled = available) { Text("拒绝") }
                        OutlinedButton(onClick = { model.answerLogin(phone, request, LoginDecision.View) }, enabled = available,
                            modifier = Modifier.fillMaxWidth()) { Text("仅查看") }
                        OutlinedButton(onClick = { model.answerLogin(phone, request, LoginDecision.Control) }, enabled = available,
                            modifier = Modifier.fillMaxWidth()) { Text("允许接管输入和审批") }
                    } }
                }
                phone.enrolled != null -> Text("电脑已绑定其他验证器。要更换手机，请先在电脑解除绑定。")
                phone.candidate != null && identity == phone.candidate -> {
                    Text("本机指纹")
                    Text(identity.orEmpty(), fontFamily = FontFamily.Monospace)
                    Text("请在电脑「手机连接 → 浏览器 Remote Control」核对指纹后点「绑定验证器」。申请两分钟内有效。")
                }
                phone.candidate != null -> Text("有其他手机正在申请绑定，请在电脑上处理。")
                else -> {
                    Text("绑定后，你可以在这台手机上批准新浏览器查看或控制电脑任务。每次决定都需要系统验证。")
                    Button(onClick = { model.enrollPhone(phone) }, enabled = available) { Text("申请绑定这台手机") }
                }
            }
            if (model.phoneFeedback.isNotBlank()) Text(model.phoneFeedback, style = MaterialTheme.typography.bodySmall)
            if (model.error.isNotBlank()) Text(model.error, color = MaterialTheme.colorScheme.error)
        }
    }, confirmButton = { TextButton(onClick = { open = false }) { Text("关闭") } })
}
