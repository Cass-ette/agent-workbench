package com.cassette.workbench

import org.junit.Assert.*
import org.junit.Test
import org.json.JSONObject

class ReasoningEffortTest {
    @Test fun declaredLevelsAreWhitelistedAndSurviveCacheAndRemoteTransport() {
        val catalog = ModelCatalog.parse(JSONObject("""{"data":[
            {"id":"deepseek-v4-pro","effort":{"supported_levels":["low","high","max"]}},
            {"id":"manual","reasoning_effort":"high"}, {"id":"empty","supported_reasoning_efforts":[]},
            {"id":"objects","supportedReasoningEfforts":[{"reasoningEffort":"high"},{"effort":"low"},"high","bad\ntext"]}
        ]}"""))
        assertEquals(listOf("low", "high", "max"), catalog.efforts["deepseek-v4-pro"])
        assertEquals(listOf("low", "high"), catalog.efforts["objects"])
        assertFalse(catalog.efforts.containsKey("manual"))
        assertEquals(listOf("default"), ReasoningEffort.options("codex", "", "empty", catalog.efforts["empty"]).levels)
        val cached = KeyProfile(name = "local", gateway = "https://api.test", models = catalog.models, effortLevels = catalog.efforts).json()
        assertEquals(catalog, ModelCatalog.remote(JSONObject(cached.toString())))
        assertEquals(catalog, ModelCatalog.remote(JSONObject().put("models", cached)))
    }

    @Test fun referenceIsScopedToTheExactGatewayClientAndModel() {
        val url = "https://open.bigmodel.cn/api/v1"
        val options = ReasoningEffort.options("codex", url, "glm-5.3")
        assertEquals(listOf("default", "low", "high", "max"), options.levels)
        assertEquals("default", options.effective("medium"))
        assertEquals(ReasoningEffort.levels, ReasoningEffort.options("codex", "https://gateway.test", "glm-5.3").levels)
        assertEquals(ReasoningEffort.levels, ReasoningEffort.options("claude", url, "glm-5.3").levels)
        assertEquals(listOf("default", "medium"), ReasoningEffort.options("codex", url, "glm-5.3", listOf("medium")).levels)
        assertNotEquals(ReasoningEffort.key("agy", "p", "m", url), ReasoningEffort.key("agy", "p", "m", url, "genai"))
    }

    @Test fun nativeCommandsKeepModelAndDoNotSubmit() {
        ReasoningEffort.levels.drop(1).forEach { level ->
            assertEquals("/model --reasoning=$level", ReasoningEffort.command("codex", level))
            assertEquals("/effort $level", ReasoningEffort.command("claude", level))
            assertFalse(ReasoningEffort.command("codex", level)!!.any(Char::isISOControl))
        }
        assertNull(ReasoningEffort.command("codex", "high\n/model other"))
        assertNull(ReasoningEffort.command("ssh", "high"))
        assertEquals("/effort", ReasoningEffort.command("claude", "default"))
    }
    @Test fun preferencesDoNotLeakBetweenClientsProfilesOrModels() {
        val legacy = ReasoningEffort.key("agy", "p|1", "model|1")
        val scoped = ReasoningEffort.key("agy", "p|1", "model|1", "https://gateway.test", "genai")
        val migrated = ReasoningEffort.scoped(mapOf(legacy to "high"), mapOf("p|1" to ("https://gateway.test" to "genai")))
        assertEquals(mapOf(scoped to "high"), migrated)
        assertEquals(migrated, ReasoningEffort.scoped(migrated, mapOf("p|1" to ("https://other.test" to "openai"))))
        val key = ReasoningEffort.key("codex", "p", "glm")
        assertNotEquals(key, ReasoningEffort.key("claude", "p", "glm"))
        assertNotEquals(key, ReasoningEffort.key("codex", "q", "glm"))
        assertNotEquals(key, ReasoningEffort.key("codex", "p", "other"))
        assertNotEquals(ReasoningEffort.key("codex", "a|b", "c"), ReasoningEffort.key("codex", "a", "b|c"))
    }
}
