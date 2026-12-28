package com.cassette.workbench

import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ProtocolException
import java.net.Proxy
import java.net.URL
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec

const val VAULT_FORMAT = "awb-vault-v1"
const val VAULT_KDF = "pbkdf2-hmac-sha256"
const val VAULT_CIPHER = "aes-256-gcm"
const val VAULT_DEFAULT_ITERATIONS = 600_000
private const val VAULT_MIN_ITERATIONS = 1_000
private const val VAULT_MAX_ITERATIONS = 2_000_000
const val VAULT_GIST_FILENAME = "agent-workbench-vault.json"
const val VAULT_PAIRING_PREFIX = "awb-sync://v1/"
const val VAULT_GITHUB_API_BASE = "https://api.github.com"

const val VAULT_SECRET_GITHUB_TOKEN = "sync:github_token"
const val VAULT_SECRET_WEBDAV_PASSWORD = "sync:webdav_password"
const val VAULT_SECRET_PASSPHRASE = "sync:passphrase"

enum class VaultSyncDirection(val id: String) {
    MERGE("merge"),
    PUSH("push"),
    PULL("pull"),
}

data class VaultEnvelope(
    val format: String,
    val kdf: String,
    val iterations: Int,
    val salt: String,
    val cipher: String,
    val nonce: String,
    val aad: String,
    val ciphertext: String,
    val updatedAt: Long = 0,
    val deviceName: String = "",
) {
    fun toJson(): JSONObject = JSONObject()
        .put("format", format)
        .put("kdf", kdf)
        .put("iterations", iterations)
        .put("salt", salt)
        .put("cipher", cipher)
        .put("nonce", nonce)
        .put("aad", aad)
        .put("ciphertext", ciphertext)
        .put("updated_at", updatedAt)
        .put("device_name", deviceName)

    companion object {
        fun fromJson(obj: JSONObject): VaultEnvelope = VaultEnvelope(
            format = obj.optString("format"),
            kdf = obj.optString("kdf"),
            iterations = obj.optInt("iterations", 0),
            salt = obj.optString("salt"),
            cipher = obj.optString("cipher"),
            nonce = obj.optString("nonce"),
            aad = obj.optString("aad"),
            ciphertext = obj.optString("ciphertext"),
            updatedAt = obj.optLong("updated_at", 0L),
            deviceName = obj.optString("device_name"),
        )
    }
}

data class SyncedProfile(
    val id: String,
    val name: String,
    val gateway: String,
    val modelCatalogUrl: String = "",
    val apiKey: String = "",
    val updatedAt: Long = 0L,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("id", id)
        .put("name", name)
        .put("gateway", gateway)
        .put("model_catalog_url", modelCatalogUrl)
        .put("api_key", apiKey)
        .put("updated_at", updatedAt)

    companion object {
        fun fromJson(obj: JSONObject): SyncedProfile = SyncedProfile(
            id = obj.optString("id"),
            name = obj.optString("name"),
            gateway = obj.optString("gateway"),
            modelCatalogUrl = obj.optString("model_catalog_url"),
            apiKey = obj.optString("api_key"),
            updatedAt = obj.optLong("updated_at", 0L),
        )
    }
}

data class VaultPayload(
    val schema: Int = 1,
    val updatedAt: Long = 0L,
    val profiles: List<SyncedProfile> = emptyList(),
    val routes: List<JSONObject> = emptyList(),
    val deletedProfiles: Map<String, Long> = emptyMap(),
    val deletedRoutes: Map<String, Long> = emptyMap(),
) {
    fun toJson(): JSONObject = JSONObject()
        .put("schema", schema)
        .put("updated_at", updatedAt)
        .put("profiles", JSONArray(profiles.map { it.toJson() }))
        .put("routes", JSONArray(routes))
        .put("deleted_profiles", JSONObject(deletedProfiles))
        .put("deleted_routes", JSONObject(deletedRoutes))

    companion object {
        fun fromJson(obj: JSONObject): VaultPayload {
            val schema = obj.optInt("schema", 0)
            require(schema == 1) { "暂不支持保险库数据结构版本 $schema" }
            val profilesArr = obj.optJSONArray("profiles") ?: JSONArray()
            val profiles = (0 until profilesArr.length()).mapNotNull { i ->
                profilesArr.optJSONObject(i)?.let(SyncedProfile::fromJson)
            }
            val routesArr = obj.optJSONArray("routes") ?: JSONArray()
            val routes = (0 until routesArr.length()).mapNotNull { i ->
                routesArr.optJSONObject(i)?.let { JSONObject(it.toString()) }
            }
            return VaultPayload(
                schema = schema,
                updatedAt = obj.optLong("updated_at", 0L),
                profiles = profiles,
                routes = routes,
                deletedProfiles = readLongMap(obj.optJSONObject("deleted_profiles")),
                deletedRoutes = readLongMap(obj.optJSONObject("deleted_routes")),
            )
        }
    }
}

private fun readLongMap(obj: JSONObject?): Map<String, Long> {
    if (obj == null) return emptyMap()
    val out = linkedMapOf<String, Long>()
    val keys = obj.keys()
    while (keys.hasNext()) {
        val k = keys.next()
        out[k] = obj.optLong(k, 0L)
    }
    return out
}

data class VaultPairingBundle(
    val v: Int = 1,
    val provider: String,
    val githubToken: String = "",
    val gistId: String = "",
    val webdavUrl: String = "",
    val webdavUser: String = "",
    val webdavPassword: String = "",
    val allowInsecureLan: Boolean = false,
    val passphrase: String = "",
) {
    fun toJson(): JSONObject = JSONObject()
        .put("v", v)
        .put("provider", provider)
        .apply {
            if (githubToken.isNotEmpty()) put("github_token", githubToken)
            if (gistId.isNotEmpty()) put("gist_id", gistId)
            if (webdavUrl.isNotEmpty()) put("webdav_url", webdavUrl)
            if (webdavUser.isNotEmpty()) put("webdav_user", webdavUser)
            if (webdavPassword.isNotEmpty()) put("webdav_password", webdavPassword)
            if (allowInsecureLan) put("allow_insecure_lan", true)
            if (passphrase.isNotEmpty()) put("passphrase", passphrase)
        }

    companion object {
        fun fromJson(obj: JSONObject): VaultPairingBundle = VaultPairingBundle(
            v = obj.optInt("v", 0),
            provider = obj.optString("provider"),
            githubToken = obj.optString("github_token"),
            gistId = obj.optString("gist_id"),
            webdavUrl = obj.optString("webdav_url"),
            webdavUser = obj.optString("webdav_user"),
            webdavPassword = obj.optString("webdav_password"),
            allowInsecureLan = obj.optBoolean("allow_insecure_lan", false),
            passphrase = obj.optString("passphrase"),
        )
    }
}

data class VaultSyncSettings(
    val provider: String = "",
    val githubLogin: String = "",
    val gistId: String = "",
    val webdavUrl: String = "",
    val webdavUser: String = "",
    val allowInsecureLan: Boolean = false,
    val lastSyncedAt: Long = 0L,
    val lastSyncSummary: String = "",
    val profileTimestamps: Map<String, Long> = emptyMap(),
    val routeTimestamps: Map<String, Long> = emptyMap(),
    val deletedProfiles: Map<String, Long> = emptyMap(),
    val deletedRoutes: Map<String, Long> = emptyMap(),
) {
    fun toJson(): JSONObject = JSONObject()
        .put("provider", provider)
        .put("github_login", githubLogin)
        .put("gist_id", gistId)
        .put("webdav_url", webdavUrl)
        .put("webdav_user", webdavUser)
        .put("allow_insecure_lan", allowInsecureLan)
        .put("last_synced_at", lastSyncedAt)
        .put("last_sync_summary", lastSyncSummary)
        .put("profile_timestamps", JSONObject(profileTimestamps))
        .put("route_timestamps", JSONObject(routeTimestamps))
        .put("deleted_profiles", JSONObject(deletedProfiles))
        .put("deleted_routes", JSONObject(deletedRoutes))

    companion object {
        fun fromJson(obj: JSONObject): VaultSyncSettings = VaultSyncSettings(
            provider = obj.optString("provider"),
            githubLogin = obj.optString("github_login"),
            gistId = obj.optString("gist_id"),
            webdavUrl = obj.optString("webdav_url"),
            webdavUser = obj.optString("webdav_user"),
            allowInsecureLan = obj.optBoolean("allow_insecure_lan", false),
            lastSyncedAt = obj.optLong("last_synced_at", 0L),
            lastSyncSummary = obj.optString("last_sync_summary"),
            profileTimestamps = readLongMap(obj.optJSONObject("profile_timestamps")),
            routeTimestamps = readLongMap(obj.optJSONObject("route_timestamps")),
            deletedProfiles = readLongMap(obj.optJSONObject("deleted_profiles")),
            deletedRoutes = readLongMap(obj.optJSONObject("deleted_routes")),
        )
    }
}

data class VaultSyncStatus(
    val connected: Boolean = false,
    val provider: String = "",
    val githubLogin: String = "",
    val gistId: String = "",
    val webdavUrl: String = "",
    val webdavUser: String = "",
    val allowInsecureLan: Boolean = false,
    val hasPassphrase: Boolean = false,
    val lastSyncedAt: Long = 0L,
    val lastSyncSummary: String = "",
    val syncedRouteCount: Int = 0,
)

data class VaultSyncDiffSummary(
    val addedProfiles: Int = 0,
    val updatedProfiles: Int = 0,
    val removedProfiles: Int = 0,
    val addedRoutes: Int = 0,
    val updatedRoutes: Int = 0,
    val removedRoutes: Int = 0,
    val totalProfiles: Int = 0,
    val totalRoutes: Int = 0,
) {
    fun formatZh(direction: VaultSyncDirection): String {
        val verb = when (direction) {
            VaultSyncDirection.MERGE -> "已完成双向合并同步"
            VaultSyncDirection.PUSH -> "已加密推送到远端"
            VaultSyncDirection.PULL -> "已从远端拉取覆盖"
        }
        return "$verb：共 $totalProfiles 个调用配置（+$addedProfiles / ~$updatedProfiles / -$removedProfiles），$totalRoutes 个路由方案（+$addedRoutes / ~$updatedRoutes / -$removedRoutes）"
    }
}

// ---------------------------------------------------------------------------
// E2EE Crypto (PBKDF2-HMAC-SHA256 + AES-256-GCM + AAD "awb-vault-v1")
// ---------------------------------------------------------------------------

object VaultCrypto {
    private val rng = SecureRandom()
    private val b64Enc = Base64.getEncoder()
    private val b64Dec = Base64.getDecoder()
    private val b64UrlEnc = Base64.getUrlEncoder().withoutPadding()
    private val b64UrlDec = Base64.getUrlDecoder()

    fun deriveKey(passphrase: String, salt: ByteArray, iterations: Int): ByteArray {
        require(passphrase.trim().isNotEmpty()) { "请填写同步口令" }
        require(iterations in VAULT_MIN_ITERATIONS..VAULT_MAX_ITERATIONS) { "保险库加密迭代次数超出允许范围" }
        val spec = PBEKeySpec(passphrase.toCharArray(), salt, iterations, 256)
        return try {
            SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256").generateSecret(spec).encoded
        } finally {
            spec.clearPassword()
        }
    }

    fun encryptBytes(
        plaintext: ByteArray,
        passphrase: String,
        salt: ByteArray,
        nonce: ByteArray,
        iterations: Int = VAULT_DEFAULT_ITERATIONS,
        updatedAt: Long = System.currentTimeMillis() / 1000L,
        deviceName: String = "Android",
    ): VaultEnvelope {
        require(salt.size == 16 && nonce.size == 12) { "加密盐或 Nonce 长度无效" }
        val keyBytes = deriveKey(passphrase, salt, iterations)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(keyBytes, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(VAULT_FORMAT.toByteArray(Charsets.UTF_8))
        val sealed = cipher.doFinal(plaintext)
        return VaultEnvelope(
            format = VAULT_FORMAT,
            kdf = VAULT_KDF,
            iterations = iterations,
            salt = b64Enc.encodeToString(salt),
            cipher = VAULT_CIPHER,
            nonce = b64Enc.encodeToString(nonce),
            aad = VAULT_FORMAT,
            ciphertext = b64Enc.encodeToString(sealed),
            updatedAt = updatedAt,
            deviceName = deviceName,
        )
    }

    fun encryptPayload(payload: VaultPayload, passphrase: String, deviceName: String = "Android"): VaultEnvelope {
        val salt = ByteArray(16).also { rng.nextBytes(it) }
        val nonce = ByteArray(12).also { rng.nextBytes(it) }
        val bytes = payload.toJson().toString().toByteArray(Charsets.UTF_8)
        val now = maxOf(payload.updatedAt, System.currentTimeMillis() / 1000L)
        return encryptBytes(bytes, passphrase, salt, nonce, VAULT_DEFAULT_ITERATIONS, now, deviceName)
    }

    fun decryptBytes(envelope: VaultEnvelope, passphrase: String): ByteArray {
        require(envelope.format == VAULT_FORMAT) { "不支持的保险库格式：${envelope.format}" }
        require(envelope.kdf == VAULT_KDF && envelope.cipher == VAULT_CIPHER && envelope.aad == VAULT_FORMAT) {
            "保险库加密算法声明与预期不符，已拒绝解密"
        }
        val salt = runCatching { b64Dec.decode(envelope.salt.trim()) }.getOrElse { error("保险库 salt 编码无效") }
        val nonce = runCatching { b64Dec.decode(envelope.nonce.trim()) }.getOrElse { error("保险库 nonce 编码无效") }
        val ct = runCatching { b64Dec.decode(envelope.ciphertext.trim()) }.getOrElse { error("保险库密文编码无效") }
        require(salt.size == 16 && nonce.size == 12 && ct.size >= 16) { "保险库加密参数长度无效" }
        val keyBytes = deriveKey(passphrase, salt, envelope.iterations)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(keyBytes, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(VAULT_FORMAT.toByteArray(Charsets.UTF_8))
        return try {
            cipher.doFinal(ct)
        } catch (_: Exception) {
            error("同步口令不正确，或远端保险库数据已被修改")
        }
    }

    fun decryptPayload(envelope: VaultEnvelope, passphrase: String): VaultPayload {
        val plaintext = decryptBytes(envelope, passphrase)
        val json = runCatching { JSONObject(String(plaintext, Charsets.UTF_8)) }
            .getOrElse { error("解密后的保险库 JSON 格式损坏") }
        return VaultPayload.fromJson(json)
    }

    fun encodePairingCode(bundle: VaultPairingBundle): String {
        val bytes = bundle.toJson().toString().toByteArray(Charsets.UTF_8)
        return VAULT_PAIRING_PREFIX + b64UrlEnc.encodeToString(bytes)
    }

    fun decodePairingCode(raw: String): VaultPairingBundle {
        val trimmed = raw.trim()
        require(trimmed.startsWith(VAULT_PAIRING_PREFIX)) { "同步码格式无效，应以 $VAULT_PAIRING_PREFIX 开头" }
        val encoded = trimmed.removePrefix(VAULT_PAIRING_PREFIX).trim()
        val bytes = runCatching { b64UrlDec.decode(encoded) }.getOrElse { error("同步码解码失败，请确认粘贴完整") }
        val obj = runCatching { JSONObject(String(bytes, Charsets.UTF_8)) }.getOrElse { error("同步码内容无效") }
        val bundle = VaultPairingBundle.fromJson(obj)
        require(bundle.v == 1 && bundle.provider in listOf("github_gist", "webdav")) { "不支持的同步码版本或存储后端" }
        return bundle
    }
}

// ---------------------------------------------------------------------------
// Deterministic Merge Engine
// ---------------------------------------------------------------------------

object VaultMerger {
    private fun dedupKey(p: SyncedProfile): Pair<String, String> =
        p.name.trim().lowercase() to p.gateway.trim().trimEnd('/').lowercase()

    private fun remapRoute(raw: JSONObject, remap: Map<String, String>): JSONObject {
        val copy = JSONObject(raw.toString())
        if (remap.isEmpty()) return copy
        val rules = copy.optJSONArray("rules") ?: return copy
        for (i in 0 until rules.length()) {
            val rule = rules.optJSONObject(i) ?: continue
            val nodes = rule.optJSONArray("nodes") ?: continue
            for (j in 0 until nodes.length()) {
                val node = nodes.optJSONObject(j) ?: continue
                val pid = node.optString("profile_id")
                val target = remap[pid]
                if (target != null) node.put("profile_id", target)
            }
        }
        return copy
    }

    fun merge(
        local: VaultPayload,
        remote: VaultPayload,
        direction: VaultSyncDirection,
        now: Long = System.currentTimeMillis() / 1000L,
    ): Pair<VaultPayload, VaultSyncDiffSummary> {
        val localProfileMap = local.profiles.associateBy { it.id }
        val localRouteMap = local.routes.mapNotNull { r ->
            val id = r.optString("id").trim()
            if (id.isEmpty()) null else id to r
        }.toMap()

        val merged = when (direction) {
            VaultSyncDirection.PUSH -> local.copy(updatedAt = maxOf(local.updatedAt, now))
            VaultSyncDirection.PULL -> remote.copy(updatedAt = maxOf(remote.updatedAt, now))
            VaultSyncDirection.MERGE -> {
                val delProfiles = local.deletedProfiles.toMutableMap()
                remote.deletedProfiles.forEach { (id, ts) -> delProfiles[id] = maxOf(delProfiles[id] ?: 0L, ts) }
                val delRoutes = local.deletedRoutes.toMutableMap()
                remote.deletedRoutes.forEach { (id, ts) -> delRoutes[id] = maxOf(delRoutes[id] ?: 0L, ts) }

                val byId = linkedMapOf<String, SyncedProfile>()
                for (p in local.profiles) {
                    if ((delProfiles[p.id] ?: 0L) > p.updatedAt) continue
                    byId[p.id] = p
                }

                val remap = mutableMapOf<String, String>()
                for (rp in remote.profiles) {
                    if ((delProfiles[rp.id] ?: 0L) > rp.updatedAt) continue
                    val existing = byId[rp.id]
                    if (existing != null) {
                        if (rp.updatedAt > existing.updatedAt || (existing.apiKey.isEmpty() && rp.apiKey.isNotEmpty())) {
                            byId[rp.id] = rp
                        }
                        continue
                    }
                    val rkey = dedupKey(rp)
                    val matchId = byId.entries.firstOrNull { dedupKey(it.value) == rkey }?.key
                    if (matchId != null) {
                        val localItem = byId[matchId]!!
                        if (rp.updatedAt > localItem.updatedAt) {
                            byId.remove(matchId)
                            remap[matchId] = rp.id
                            byId[rp.id] = rp
                        } else {
                            remap[rp.id] = matchId
                        }
                    } else {
                        byId[rp.id] = rp
                    }
                }

                val profiles = byId.values.sortedWith(compareBy<SyncedProfile>({ it.name.lowercase() }, { it.id }))

                val routesById = linkedMapOf<String, Pair<Long, JSONObject>>()
                for (lr in local.routes) {
                    val id = lr.optString("id").trim()
                    if (id.isEmpty()) continue
                    val ts = lr.optLong("updated_at", 0L)
                    if ((delRoutes[id] ?: 0L) > ts) continue
                    routesById[id] = ts to remapRoute(lr, remap)
                }
                for (rr in remote.routes) {
                    val id = rr.optString("id").trim()
                    if (id.isEmpty()) continue
                    val ts = rr.optLong("updated_at", 0L)
                    if ((delRoutes[id] ?: 0L) > ts) continue
                    val prev = routesById[id]
                    if (prev != null && prev.first >= ts) continue
                    routesById[id] = ts to remapRoute(rr, remap)
                }
                val routes = routesById.values.map { it.second }.sortedWith(
                    compareBy<JSONObject>({ it.optString("name").lowercase() }, { it.optString("id") })
                )

                VaultPayload(
                    schema = 1,
                    updatedAt = maxOf(now, local.updatedAt, remote.updatedAt),
                    profiles = profiles,
                    routes = routes,
                    deletedProfiles = delProfiles,
                    deletedRoutes = delRoutes,
                )
            }
        }

        val mergedProfileIds = merged.profiles.map { it.id }.toSet()
        var addedP = 0
        var updatedP = 0
        for (p in merged.profiles) {
            val old = localProfileMap[p.id]
            if (old == null) addedP++
            else if (old.name != p.name || old.gateway != p.gateway || old.modelCatalogUrl != p.modelCatalogUrl || old.apiKey != p.apiKey) {
                updatedP++
            }
        }
        val removedP = localProfileMap.keys.count { it !in mergedProfileIds }

        val mergedRouteIds = merged.routes.mapNotNull { it.optString("id").trim().takeIf(String::isNotEmpty) }.toSet()
        var addedR = 0
        var updatedR = 0
        for (r in merged.routes) {
            val id = r.optString("id").trim()
            if (id.isEmpty()) continue
            val old = localRouteMap[id]
            if (old == null) addedR++
            else if (old.toString() != r.toString()) updatedR++
        }
        val removedR = localRouteMap.keys.count { it !in mergedRouteIds }

        val summary = VaultSyncDiffSummary(
            addedProfiles = addedP,
            updatedProfiles = updatedP,
            removedProfiles = removedP,
            addedRoutes = addedR,
            updatedRoutes = updatedR,
            removedRoutes = removedR,
            totalProfiles = merged.profiles.size,
            totalRoutes = merged.routes.size,
        )
        return merged to summary
    }
}

// ---------------------------------------------------------------------------
// HTTP Transports (GitHub Private Gist & WebDAV / HTTPS Single-File)
// ---------------------------------------------------------------------------

object VaultTransport {
    fun validateWebDavUrl(raw: String, allowInsecureLan: Boolean): String {
        val trimmed = raw.trim()
        val url = runCatching { URL(trimmed) }.getOrElse { error("WebDAV 同步地址必须是完整的 http(s):// URL") }
        val scheme = url.protocol.lowercase()
        val host = url.host.orEmpty()
        require(scheme in listOf("https", "http") && host.isNotBlank()) { "WebDAV 同步地址仅支持 HTTPS（或本机/可信局域网 HTTP）" }
        require(url.userInfo.isNullOrEmpty()) { "请勿将账号密码写在 URL 中，请填写在下方凭据栏" }
        if (scheme == "http") {
            val low = host.lowercase()
            val loopback = low == "localhost" || low == "127.0.0.1" || low == "::1"
            val lan = loopback || low.endsWith(".local") || low.endsWith(".lan") || runCatching {
                val addr = InetAddress.getByName(host)
                addr.isLoopbackAddress || addr.isSiteLocalAddress || addr.isLinkLocalAddress
            }.getOrDefault(false)
            require(loopback || (allowInsecureLan && lan)) {
                "远程 WebDAV 地址必须使用 HTTPS；如为可信局域网请勾选允许局域网 HTTP"
            }
        }
        return trimmed
    }

    private fun openConn(urlStr: String, method: String, headers: Map<String, String>, body: ByteArray? = null): Pair<Int, Pair<Map<String, String>, String>> {
        val url = URL(urlStr)
        val isLoopback = url.host.equals("localhost", ignoreCase = true) || url.host == "127.0.0.1" || url.host == "::1"
        val conn = (if (isLoopback) url.openConnection(Proxy.NO_PROXY) else url.openConnection()) as HttpURLConnection
        conn.connectTimeout = 20_000
        conn.readTimeout = 25_000
        conn.instanceFollowRedirects = true
        if (method == "PATCH") {
            try {
                conn.requestMethod = "PATCH"
            } catch (_: ProtocolException) {
                conn.requestMethod = "POST"
                conn.setRequestProperty("X-HTTP-Method-Override", "PATCH")
            }
        } else {
            conn.requestMethod = method
        }
        conn.setRequestProperty("User-Agent", "AgentWorkbench-Android/1.2")
        headers.forEach { (k, v) -> conn.setRequestProperty(k, v) }
        try {
            if (body != null) {
                conn.doOutput = true
                conn.outputStream.use { it.write(body) }
            }
            val status = conn.responseCode
            val stream = if (status in 200..299) conn.inputStream else conn.errorStream
            val text = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }.orEmpty()
            val respHeaders = linkedMapOf<String, String>()
            conn.headerFields.forEach { (k, v) ->
                if (k != null && !v.isNullOrEmpty()) respHeaders[k.lowercase()] = v.joinToString(", ")
            }
            return status to (respHeaders to text)
        } finally {
            conn.disconnect()
        }
    }

    private fun githubHeaders(token: String, jsonBody: Boolean = false): Map<String, String> = linkedMapOf(
        "Authorization" to "Bearer $token",
        "Accept" to "application/vnd.github+json",
        "X-GitHub-Api-Version" to "2022-11-28",
    ).apply {
        if (jsonBody) put("Content-Type", "application/json; charset=utf-8")
    }

    fun verifyGitHubToken(token: String, apiBase: String = VAULT_GITHUB_API_BASE): String {
        val clean = token.trim()
        require(clean.isNotEmpty() && clean.none(Char::isWhitespace)) { "请粘贴有效的 GitHub Token（需包含 gist 权限）" }
        val base = apiBase.trimEnd('/')
        val (status, pair) = openConn("$base/user", "GET", githubHeaders(clean))
        val (headers, body) = pair
        if (status == 401) error("GitHub Token 无效或已过期，请重新生成")
        if (status !in 200..299) error("验证 GitHub 身份失败：HTTP $status")
        val scopes = headers["x-oauth-scopes"].orEmpty().trim()
        if (scopes.isNotEmpty()) {
            val list = scopes.split(",").map(String::trim)
            if ("gist" !in list) error("该 GitHub Token 缺少 gist 权限，请勾选 gist 后重新生成")
        }
        val login = runCatching { JSONObject(body).optString("login").trim() }.getOrDefault("")
        require(login.isNotEmpty()) { "无法读取 GitHub 用户名" }
        return login
    }

    fun githubPull(token: String, gistId: String?, apiBase: String = VAULT_GITHUB_API_BASE): Pair<String?, VaultEnvelope?> {
        val base = apiBase.trimEnd('/')
        var targetId = gistId?.trim()?.takeIf(String::isNotEmpty)

        if (targetId == null) {
            val (status, pair) = openConn("$base/gists?per_page=100", "GET", githubHeaders(token))
            if (status == 401 || status == 403) error("GitHub Token 无权访问 Gist，请确认已勾选 gist 权限")
            if (status !in 200..299) error("查询 GitHub Gist 失败：HTTP $status")
            val rows = runCatching { JSONArray(pair.second) }.getOrElse { error("GitHub Gist 列表格式无效") }
            for (i in 0 until rows.length()) {
                val row = rows.optJSONObject(i) ?: continue
                val files = row.optJSONObject("files") ?: continue
                if (files.has(VAULT_GIST_FILENAME)) {
                    if (row.optBoolean("public", false)) {
                        error("检测到同名公开 Gist，为防数据暴露已拒绝使用；请删除该公开 Gist 后重试")
                    }
                    targetId = row.optString("id").takeIf(String::isNotEmpty)
                    break
                }
            }
        }

        val id = targetId ?: return null to null
        val (status, pair) = openConn("$base/gists/$id", "GET", githubHeaders(token))
        if (status == 404) return null to null
        if (status !in 200..299) error("读取 GitHub Gist 失败：HTTP $status")
        val gist = runCatching { JSONObject(pair.second) }.getOrElse { error("GitHub Gist 响应格式无效") }
        if (gist.optBoolean("public", false)) {
            error("目标 Gist 为公开状态，已拒绝同步；请仅使用私有 Secret Gist")
        }
        val fileObj = gist.optJSONObject("files")?.optJSONObject(VAULT_GIST_FILENAME) ?: return id to null
        val content = if (fileObj.optBoolean("truncated", false)) {
            val rawUrl = fileObj.optString("raw_url").takeIf(String::isNotEmpty) ?: error("远端保险库文件被截断且缺少 raw_url")
            val (rawStatus, rawPair) = openConn(rawUrl, "GET", mapOf("Authorization" to "Bearer $token"))
            if (rawStatus !in 200..299) error("下载完整保险库失败：HTTP $rawStatus")
            rawPair.second
        } else {
            fileObj.optString("content")
        }
        if (content.isBlank()) return id to null
        val env = runCatching { VaultEnvelope.fromJson(JSONObject(content)) }.getOrElse { error("远端 Gist 中的保险库 JSON 格式损坏") }
        return id to env
    }

    fun githubPush(token: String, gistId: String?, envelope: VaultEnvelope, apiBase: String = VAULT_GITHUB_API_BASE): String {
        val base = apiBase.trimEnd('/')
        val cleanId = gistId?.trim()?.takeIf(String::isNotEmpty)
        val content = envelope.toJson().toString(2)
        val payload = JSONObject()
            .put("description", "Agent Workbench Encrypted Vault (E2EE)")
            .put("files", JSONObject().put(VAULT_GIST_FILENAME, JSONObject().put("content", content)))
        if (cleanId == null) payload.put("public", false)
        val url = if (cleanId != null) "$base/gists/$cleanId" else "$base/gists"
        val method = if (cleanId != null) "PATCH" else "POST"
        val (status, pair) = openConn(url, method, githubHeaders(token, jsonBody = true), payload.toString().toByteArray(Charsets.UTF_8))
        if (status == 401 || status == 403) error("GitHub Token 无权写入 Gist，请确认已勾选 gist 权限")
        if (status !in 200..299) error("写入 GitHub Gist 失败：HTTP $status")
        val saved = runCatching { JSONObject(pair.second) }.getOrElse { error("GitHub 返回的 Gist 响应无效") }
        if (saved.optBoolean("public", false)) error("安全校验失败：远端 Gist 必须为私有")
        return saved.optString("id").takeIf(String::isNotEmpty) ?: cleanId ?: error("未收到远端 Gist ID")
    }

    private fun webdavHeaders(user: String, password: String, putJson: Boolean = false): Map<String, String> = linkedMapOf<String, String>().apply {
        val u = user.trim()
        val p = password.trim()
        if (u.isNotEmpty()) {
            val encoded = Base64.getEncoder().encodeToString("$u:$p".toByteArray(Charsets.UTF_8))
            put("Authorization", "Basic $encoded")
        } else if (p.isNotEmpty()) {
            put("Authorization", "Bearer $p")
        }
        if (putJson) put("Content-Type", "application/json; charset=utf-8")
    }

    fun webdavPull(url: String, user: String, password: String, allowInsecureLan: Boolean): VaultEnvelope? {
        val valid = validateWebDavUrl(url, allowInsecureLan)
        val (status, pair) = openConn(valid, "GET", webdavHeaders(user, password))
        if (status == 404) return null
        if (status == 401 || status == 403) error("WebDAV 认证失败，请检查用户名或密码/Token")
        if (status !in 200..299) error("读取 WebDAV 保险库失败：HTTP $status")
        if (pair.second.isBlank()) return null
        return runCatching { VaultEnvelope.fromJson(JSONObject(pair.second)) }.getOrElse { error("WebDAV 保险库文件格式无效") }
    }

    fun webdavPush(url: String, user: String, password: String, allowInsecureLan: Boolean, envelope: VaultEnvelope) {
        val valid = validateWebDavUrl(url, allowInsecureLan)
        val body = envelope.toJson().toString(2).toByteArray(Charsets.UTF_8)
        val (status, _) = openConn(valid, "PUT", webdavHeaders(user, password, putJson = true), body)
        if (status == 401 || status == 403) error("WebDAV 写入被拒绝，请检查权限与凭据")
        if (status !in 200..299) error("写入 WebDAV 保险库失败：HTTP $status")
    }
}
