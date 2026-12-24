package com.cassette.workbench

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt
import org.json.JSONObject

data class EffortOptions(val levels: List<String>, val source: String) {
    fun effective(value: String) = value.takeIf { it in levels } ?: "default"
}

object ReasoningEffort {
    val levels = listOf("default", "low", "medium", "high", "xhigh", "max")
    fun label(value: String) = if(value == "default") "客户端默认" else value
    fun key(client: String, profile: String, model: String, gateway: String = "", protocol: String = "openai") = buildList {
        add(client); add(profile); add(model)
        if (gateway.isNotEmpty()) add(gateway)
        if (client == "agy" && protocol != "openai") add(protocol)
    }.joinToString("|") { "${it.length}:$it" }

    // Only migrate the old three-part keys. The model itself may contain '|'.
    fun scoped(saved: Map<String, String>, routes: Map<String, Pair<String, String>>): Map<String, String> {
        val result = saved.toMutableMap()
        for ((old, value) in saved) {
            var rest = old
            fun part(): String? {
                val size = rest.substringBefore(':').toIntOrNull() ?: return null
                rest = rest.substringAfter(':', "")
                if (size !in 0..rest.length) return null
                return rest.take(size).also { rest = rest.drop(size).removePrefix("|") }
            }
            val client = part() ?: continue
            val profile = part() ?: continue
            val model = part() ?: continue
            if (key(client, profile, model) != old) continue
            val (gateway, protocol) = routes[profile] ?: continue
            if (gateway.isEmpty()) continue
            result.putIfAbsent(key(client, profile, model, gateway, protocol), value)
            result.remove(old)
        }
        return result
    }

    fun options(client: String, gateway: String, model: String, declared: List<String>? = null) = when {
        declared != null -> EffortOptions(levels.filter { it == "default" || it in declared }, "模型目录声明")
        client == "codex" && gateway == "https://open.bigmodel.cn/api/v1" && model == "glm-5.3" ->
            EffortOptions(listOf("default", "low", "high", "max"), "智谱 Responses · 内置参考")
        else -> EffortOptions(levels, "目录未声明 · 手动档位未经验证")
    }

    fun declared(row: JSONObject): List<String>? {
        val values = row.optJSONObject("effort")?.optJSONArray("supported_levels")
            ?: row.optJSONArray("supported_reasoning_efforts") ?: row.optJSONArray("supportedReasoningEfforts")
            ?: row.optJSONArray("reasoning_efforts") ?: return null
        val names = (0 until values.length()).mapNotNull { index ->
            val item = values.opt(index)
            if (item is JSONObject) (item.opt("effort") ?: item.opt("reasoningEffort")) as? String else item as? String
        }
        return levels.drop(1).filter { it in names }
    }

    fun readCatalog(data: JSONObject): Map<String, List<String>> {
        val declared = data.optJSONObject("effort_levels") ?: return emptyMap()
        return declared.keys().asSequence().mapNotNull { id ->
            declared.optJSONArray(id)?.strings()?.let { values -> id to levels.drop(1).filter { it in values } }
        }.toMap()
    }
    fun command(client: String, value: String): String? {
        if(value !in levels || client !in agentClients) return null
        if(value == "default") return if(client == "codex") "/model" else "/effort"
        return if(client == "codex") "/model --reasoning=$value" else "/effort $value"
    }
}

@Composable internal fun ReasoningEffortSlider(value: String, onChange: (String) -> Unit, label: String, options: EffortOptions) {
    val levels = options.levels
    val current = options.effective(value)
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row { Text(label, modifier = Modifier.weight(1f)); Text(ReasoningEffort.label(current)) }
        if (levels.size > 1) Slider(value = levels.indexOf(current).toFloat(),
            onValueChange = { onChange(levels[it.roundToInt().coerceIn(levels.indices)]) },
            valueRange = 0f..levels.lastIndex.toFloat(), steps = levels.size - 2)
        Row(Modifier.fillMaxWidth()) {
            levels.forEach { level ->
                TextButton(onClick = { onChange(level) }, contentPadding = PaddingValues(0.dp), modifier = Modifier.weight(1f)) {
                    Text(if(level == "default") "默认" else level, style = MaterialTheme.typography.labelSmall)
                }
            }
        }
        if (value != current) Text("旧选择 $value 不在当前档位中，暂不额外指定。", style = MaterialTheme.typography.labelSmall)
        Text(options.source + if (levels.size == 1) " · 暂无兼容档位" else " · 以客户端实际支持为准", style = MaterialTheme.typography.labelSmall)
    }
}
