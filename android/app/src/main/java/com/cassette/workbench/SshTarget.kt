package com.cassette.workbench

import java.util.UUID
import java.util.Base64
import org.json.JSONObject

data class SshTarget(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val host: String,
    val user: String = "",
    val port: Int = 22,
    val platform: String = "",
    val hostKey: String = "",
    val remember: Boolean = false,
    val configPort: Boolean = false,
    val jump: String = "",
    val route: String = "",
) {
    val destination get() = if (jump.isNotEmpty()) "$name · 经 $jump" else
        (if (user.isBlank()) "" else "$user@") + host + (if (configPort) "" else ":$port")
    val label get() = when {
        jump.isNotEmpty() -> "接回 $name · 经 $jump"
        platform.isNotEmpty() -> "接回 $name · 局域网"
        else -> "服务器 · $name"
    }
}

object SshTargetPolicy {
    private const val CODE_PREFIX = "workbench-ssh-v1:"
    const val JUMP_PREFIX = "workbench-jump-v1:"
    private val hostKeyPattern = Regex("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}")

    // A verified computer/account keeps its pairing when its Wi-Fi address or
    // forwarded port changes. An IP alone must never establish this identity.
    fun sameComputer(first: SshTarget, second: SshTarget): Boolean =
        first.platform.isNotEmpty() && first.platform == second.platform && first.jump == second.jump &&
            first.user == second.user && first.user.isNotBlank() &&
            hostKeyPattern.matches(first.hostKey) && first.hostKey == second.hostKey

    private val jumpPattern = Regex("[A-Za-z0-9][A-Za-z0-9._-]{0,252}")
    private val pairingFields = setOf("name", "host", "user", "port", "host_key", "platform", "remember", "route")

    // A scan is a preview, not permission to save a target or connect.
    fun previewCode(input: String): SshTarget {
        val code = input.trim()
        val viaJump = code.startsWith(JUMP_PREFIX)
        val prefix = if (viaJump) JUMP_PREFIX else CODE_PREFIX
        require(code.length <= 2048 && code.startsWith(prefix)) { "请扫描或粘贴工作台的 SSH 连接码" }
        val data = runCatching {
            JSONObject(Base64.getDecoder().decode(code.removePrefix(prefix)).decodeToString(throwOnInvalidSequence = true))
        }.getOrElse { throw IllegalArgumentException("连接码格式无效") }
        require(data.keys().asSequence().all { it in pairingFields } && viaJump == data.has("route") &&
            listOf("name", "host", "user", "host_key", "platform").all { data.opt(it) is String } &&
            data.opt("port") is Int && (!data.has("remember") || data.opt("remember") is Boolean)) { "连接码类型不匹配" }
        val route = if (viaJump) data.remove("route") as? String ?: error("中转标识无效") else ""
        val target = fromConnectionInfo(data, remember = true)
        require(target.platform.isNotEmpty() && target.name.none { it.isISOControl() || it.category == CharCategory.FORMAT }) { "电脑信息无效" }
        if (viaJump) require(validRoute(target, route)) { "SSH 中转信息无效" }
        return target.copy(route = route)
    }

    private fun validRoute(target: SshTarget, route: String) = target.host == "127.0.0.1" && target.port == 22 &&
        runCatching { UUID.fromString(route).toString() == route }.getOrDefault(false)

    fun connectionCode(input: String, remember: Boolean, jump: String = ""): SshTarget {
        val target = previewCode(input)
        // Only the phone can choose a trusted alias; never take it from the clipboard or a QR code.
        val alias = if (target.route.isEmpty()) "" else jump.trim().also {
            require(jumpPattern.matches(it)) { "请填写 Termux 中已验证的中转 SSH 别名" }
        }
        return target.copy(jump = alias, remember = target.remember && remember)
    }

    fun fromConnectionInfo(data: JSONObject, remember: Boolean = false): SshTarget {
        val target = validate(data.getString("name"), data.getString("host"), data.optString("user"),
            if (data.optBoolean("config_port")) "" else data.optInt("port", 22).toString())
        val platform = data.optString("platform")
        val jump = data.optString("jump")
        val route = data.optString("route")
        if (jump.isNotEmpty() || route.isNotEmpty()) {
            require(jumpPattern.matches(jump) && platform.isNotEmpty() && validRoute(target, route)) { "SSH 中转信息无效" }
        }
        if (platform.isEmpty()) return target
        val hostKey = data.optString("host_key")
        require(!target.configPort && platform in listOf("macos", "windows") && hostKeyPattern.matches(hostKey) && target.user.isNotBlank()) {
            "连接码缺少电脑账号或主机密钥"
        }
        return target.copy(platform = platform, hostKey = hostKey, remember = data.optBoolean("remember") && remember,
            jump = jump, route = route)
    }

    fun validate(name: String, host: String, user: String, port: String): SshTarget {
        val cleanHost = host.trim().removeSurrounding("[", "]")
        val cleanUser = user.trim()
        require(name.trim().isNotEmpty() && name.trim().length <= 80) { "请填写电脑名称（最多 80 字）" }
        require(cleanHost.length in 1..253 && (
            cleanHost.matches(Regex("[A-Za-z0-9][A-Za-z0-9._-]*")) ||
            (cleanHost.contains(':') && cleanHost.matches(Regex("[0-9A-Fa-f:]+")))
        )) { "主机填写 IP、域名或 Termux SSH 配置中的别名，不包含 ssh:// 或用户名" }
        require(cleanUser.length <= 80 && (cleanUser.isEmpty() || cleanUser.matches(Regex("[\\p{L}\\p{N}_][\\p{L}\\p{N}_.@\\\\-]*")))) { "SSH 用户名无效" }
        val number = if (port.isBlank()) 22 else port.trim().toIntOrNull()
        require(number != null && number in 1..65535) { "SSH 端口应为 1–65535" }
        return SshTarget(name = name.trim(), host = cleanHost, user = cleanUser, port = number, configPort = port.isBlank())
    }
}
