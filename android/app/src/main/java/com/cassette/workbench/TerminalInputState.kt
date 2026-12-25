package com.cassette.workbench

enum class RemoteControlState(val label: String) {
    Checking("正在确认输入控制权"),
    Controlled("控制电脑会话"),
    Desktop("只读 · 电脑端输入已接管"),
    Expired("只读 · 输入控制权已超时"),
    OtherDevice("只读 · 另一设备正在控制"),
    ReadOnly("只读 · 尚未取得输入控制权"),
    Unavailable("暂时无法连接电脑，正在重试"),
}

internal fun remoteTime(millis: Long): String =
    java.text.SimpleDateFormat("MM-dd HH:mm:ss", java.util.Locale.getDefault()).format(java.util.Date(millis))

internal enum class RemoteTaskAction(val label: String) {
    ShowTab("切换到会话"),
    Observe("只读查看"),
    LegacyAttach("接续并控制");

    companion object {
        fun forTask(alreadyOpen: Boolean, capabilities: List<String>) = when {
            alreadyOpen -> ShowTab
            "observe" in capabilities -> Observe
            else -> LegacyAttach
        }
    }
}

/** Input feedback belongs to its terminal, including when another tab is selected. */
data class TerminalInputState(
    val control: RemoteControlState = RemoteControlState.Controlled,
    val error: String = "",
    val epoch: Int = 0,
    val observing: Boolean = false,
    val lastSync: Long? = null,
) {
    val canWrite get() = !observing && control == RemoteControlState.Controlled
    val statusLabel get() = if (control == RemoteControlState.Unavailable && lastSync != null)
        control.label + " · 上次同步 " + remoteTime(lastSync) else control.label

    fun claimed() = TerminalInputState(epoch = epoch + 1)
    fun locked(state: RemoteControlState = RemoteControlState.Checking) =
        copy(control = state, error = "", epoch = epoch + 1, observing = true)

    fun remoteSnapshot(writable: Boolean, reason: String, expectedEpoch: Int, time: Long) =
        snapshot(canWrite && writable, reason, expectedEpoch, time)

    fun snapshot(canWrite: Boolean, reason: String, expectedEpoch: Int = epoch, syncedAt: Long? = null): TerminalInputState {
        if (expectedEpoch != epoch) return this
        // Older computers only return can_write. Never infer a desktop takeover.
        val next = if (canWrite && !observing) RemoteControlState.Controlled else when (reason) {
            "desktop" -> RemoteControlState.Desktop
            "expired" -> RemoteControlState.Expired
            "other_device" -> RemoteControlState.OtherDevice
            else -> RemoteControlState.ReadOnly
        }
        return copy(control = next, error = if (next != control || !canWrite) "" else error, lastSync = syncedAt ?: lastSync)
    }

    fun failed(message: String, expectedEpoch: Int = epoch): TerminalInputState =
        if (expectedEpoch != epoch) this
        else if (message.contains("只读查看") || message.contains("接续并控制")) {
            copy(control = RemoteControlState.ReadOnly, error = "")
        } else copy(error = "终端输入未送达：$message")
}

// Some IMEs commit LF instead of a key event. Raw CLI menus expect CR (Enter);
// LF is Ctrl+J and can insert a draft newline. Preserve multiline pasted text.
fun terminalImeCommit(text: String): String = if (text == "\n" || text == "\r\n") "\r" else text
