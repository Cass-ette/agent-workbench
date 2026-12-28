package com.cassette.workbench

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

val agentClients = linkedMapOf("codex" to "Codex", "claude" to "Claude", "agy" to "Antigravity")
fun clientLabel(id: String) = agentClients[id] ?: id

data class KeyProfile(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val gateway: String,
    val models: List<String> = emptyList(),
    val favorites: Set<String> = emptySet(),
    val allowInsecureLan: Boolean = false,
    val modelCatalogUrl: String = "",
    val effortLevels: Map<String, List<String>> = emptyMap(),
) {
    fun json() = JSONObject().put("id", id).put("name", name).put("gateway", gateway)
        .put("models", JSONArray(models)).put("favorites", JSONArray(favorites.toList())).put("allowInsecureLan", allowInsecureLan)
        .put("model_catalog_url", modelCatalogUrl)
        .put("effort_levels", JSONObject(effortLevels))
}

data class TaskOptions(
    val profileId: String = "", val client: String = "codex", val model: String = "",
    val workspace: String = "~/projects", val mode: String = "new",
    val executionId: String = "local",
    val codexCompatibility: Boolean = false,
    val codexPermission: String = "restricted",
    val claudePermission: String = "standard",
    val permissionsReviewed: Boolean = false,
    val agyPermission: String = "standard",
)

class ProfileStore(context: Context) {
    private val prefs = context.getSharedPreferences("workbench", Context.MODE_PRIVATE)
    private val secrets = context.getSharedPreferences("credentials", Context.MODE_PRIVATE)
    private val alias = "agent-workbench-aes-v1"
    internal fun appearance() = AppearanceMode.parse(prefs.getString("appearance.mode", "system").orEmpty())
    internal fun saveAppearance(value: AppearanceMode) {
        check(prefs.edit().putString("appearance.mode", value.id).commit()) { "无法保存外观设置" }
    }
    fun loadReasoningPreferences(): Map<String, String> = runCatching {
        val value = JSONObject(prefs.getString("reasoning.preferences", "{}") ?: "{}")
        value.keys().asSequence().mapNotNull { key -> value.optString(key).takeIf { it in ReasoningEffort.levels }?.let { key to it } }.toMap()
    }.getOrDefault(emptyMap())
    fun saveReasoningPreferences(value: Map<String, String>) {
        check(prefs.edit().putString("reasoning.preferences", JSONObject(value).toString()).commit()) { "无法保存思考强度设置" }
    }

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true).build())
        }.generateKey()
    }

    @Synchronized fun saveSecret(id: String, value: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        cipher.updateAAD(id.toByteArray())
        val encrypted = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val data = JSONObject().put("iv", Base64.encodeToString(cipher.iv, Base64.NO_WRAP))
            .put("data", Base64.encodeToString(encrypted, Base64.NO_WRAP)).toString()
        check(secrets.edit().putString(id, data).commit()) { "无法保存加密密钥" }
    }

    @Synchronized fun secret(id: String): String {
        val raw = secrets.getString(id, null) ?: error("请先填写调用 Key")
        try {
            val data = JSONObject(raw)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, Base64.decode(data.getString("iv"), Base64.NO_WRAP)))
            cipher.updateAAD(id.toByteArray())
            return String(cipher.doFinal(Base64.decode(data.getString("data"), Base64.NO_WRAP)), Charsets.UTF_8)
        } catch (_: Exception) { error("密钥无法解密，请重新填写；原配置仍保留") }
    }

    fun profiles(): List<KeyProfile> = try {
        val values = JSONArray(prefs.getString("profiles", "[]"))
        (0 until values.length()).map { index ->
            val row = values.getJSONObject(index)
            KeyProfile(row.getString("id"), row.getString("name"), row.getString("gateway"),
                row.optJSONArray("models").strings(), row.optJSONArray("favorites").strings().toSet(), row.optBoolean("allowInsecureLan", false), row.optString("model_catalog_url"),
                ReasoningEffort.readCatalog(row))
        }
    } catch (_: Exception) { emptyList() }

    fun saveProfiles(profiles: List<KeyProfile>) {
        check(prefs.edit().putString("profiles", JSONArray(profiles.map { it.json() }).toString()).commit()) { "无法保存调用配置" }
    }

    fun options(): TaskOptions {
        val data = try { JSONObject(prefs.getString("options", "{}") ?: "{}") } catch (_: Exception) { JSONObject() }
        return TaskOptions(data.optString("profile"), data.optString("client", "codex"), data.optString("model"),
            data.optString("workspace", "~/projects"), data.optString("mode", "new"), data.optString("execution", "local"),
            data.optBoolean("codex_compatibility", false),
            data.optString("codex_permission", "restricted").takeIf { it in listOf("restricted", "standard", "full", "dangerous") } ?: "restricted",
            data.optString("claude_permission", "standard").takeIf { it in listOf("standard", "full", "dangerous") } ?: "standard",
            data.optBoolean("permissions_reviewed", false),
            data.optString("agy_permission", "standard").takeIf { it in listOf("standard", "restricted", "dangerous") } ?: "standard")
    }

    fun saveOptions(options: TaskOptions) {
        prefs.edit().putString("options", JSONObject().put("profile", options.profileId).put("client", options.client)
            .put("model", options.model).put("workspace", options.workspace).put("mode", options.mode)
            .put("execution", options.executionId).put("codex_compatibility", options.codexCompatibility)
            .put("codex_permission", options.codexPermission).put("claude_permission", options.claudePermission)
            .put("agy_permission", options.agyPermission).put("permissions_reviewed", options.permissionsReviewed).toString()).apply()
    }

    fun sshTargets(): List<SshTarget> = try {
        val rows = JSONArray(prefs.getString("ssh_targets", "[]"))
        (0 until rows.length()).mapNotNull { index -> runCatching {
            val row = rows.getJSONObject(index)
            SshTargetPolicy.fromConnectionInfo(row, remember = true)
                .copy(id = row.getString("id"))
        }.getOrNull() }
    } catch (_: Exception) { emptyList() }

    fun saveSshTargets(targets: List<SshTarget>) {
        val rows = JSONArray(targets.map { JSONObject().put("id", it.id).put("name", it.name)
            .put("host", it.host).put("user", it.user).put("port", it.port)
            .put("config_port", it.configPort).put("jump", it.jump).put("route", it.route)
            .put("platform", it.platform).put("host_key", it.hostKey).put("remember", it.remember) })
        check(prefs.edit().putString("ssh_targets", rows.toString()).commit()) { "无法保存电脑配置" }
    }

    fun removeSecret(id: String) { secrets.edit().remove(id).apply() }
    fun hasSecret(id: String): Boolean = !secrets.getString(id, null).isNullOrBlank()
    fun optionalSecret(id: String): String? = if (!hasSecret(id)) null else runCatching { secret(id) }.getOrNull()

    fun vaultSyncSettings(): VaultSyncSettings = runCatching {
        VaultSyncSettings.fromJson(JSONObject(prefs.getString("vault_sync_settings", "{}") ?: "{}"))
    }.getOrDefault(VaultSyncSettings())

    fun saveVaultSyncSettings(settings: VaultSyncSettings) {
        check(prefs.edit().putString("vault_sync_settings", settings.toJson().toString()).commit()) { "无法保存同步设置" }
    }

    fun syncedRoutes(): List<JSONObject> = runCatching {
        val arr = JSONArray(prefs.getString("vault_synced_routes", "[]") ?: "[]")
        (0 until arr.length()).mapNotNull { arr.optJSONObject(it)?.let { obj -> JSONObject(obj.toString()) } }
    }.getOrDefault(emptyList())

    fun saveSyncedRoutes(routes: List<JSONObject>) {
        check(prefs.edit().putString("vault_synced_routes", JSONArray(routes).toString()).commit()) { "无法保存路由同步缓存" }
    }

    fun noteProfileSyncChanged(id: String) {
        val current = vaultSyncSettings()
        val now = System.currentTimeMillis() / 1000L
        saveVaultSyncSettings(current.copy(
            profileTimestamps = current.profileTimestamps + (id to now),
            deletedProfiles = current.deletedProfiles - id,
        ))
    }

    fun noteProfileSyncDeleted(id: String) {
        val current = vaultSyncSettings()
        val now = System.currentTimeMillis() / 1000L
        saveVaultSyncSettings(current.copy(
            profileTimestamps = current.profileTimestamps - id,
            deletedProfiles = current.deletedProfiles + (id to now),
        ))
    }
    fun runtimeEnvironment() = prefs.getString("runtime_environment", "debian").orEmpty().takeIf { it in listOf("debian", "vm") } ?: "debian"
    fun saveRuntimeEnvironment(value: String) { prefs.edit().putString("runtime_environment", value).apply() }
    fun agyProtocol(profile: String) = prefs.getString("agy.protocol.$profile", "openai") ?: "openai"
    fun saveAgyProtocol(profile: String, protocol: String) {
        require(protocol in listOf("openai", "genai"))
        prefs.edit().putString("agy.protocol.$profile", protocol).apply()
    }
    fun bridgePort() = prefs.getInt("bridge_port", 0)
    fun saveBridgePort(port: Int) { prefs.edit().putInt("bridge_port", port).apply() }
    fun bootstrapOperation() = prefs.getString("bootstrap_operation", "").orEmpty()
    fun saveBootstrapOperation(id: String) { prefs.edit().putString("bootstrap_operation", id).remove("bootstrap_error").apply() }
    fun bootstrapError() = prefs.getString("bootstrap_error", "").orEmpty()
    fun saveBootstrapError(text: String) { prefs.edit().putString("bootstrap_error", text.take(1000)).apply() }
    var activeTab: String
        get() = prefs.getString("active_tab", null).orEmpty()
        set(value) { prefs.edit().putString("active_tab", value).apply() }

    fun sessionRows(): JSONArray = try { JSONArray(prefs.getString("sessions", "[]")) } catch (_: Exception) { JSONArray() }
    fun saveSessions(rows: JSONArray) { prefs.edit().putString("sessions", rows.toString()).apply() }
}

fun JSONArray?.strings(): List<String> = if (this == null) emptyList() else (0 until length()).mapNotNull {
    optString(it).takeIf(String::isNotBlank)
}
