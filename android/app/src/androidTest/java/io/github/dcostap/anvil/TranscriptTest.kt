package io.github.dcostap.anvil

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith

// How `agent_transcript` entries become the text and tool rows of a conversation.
@RunWith(AndroidJUnit4::class)
class TranscriptTest {
    private fun entry(id: String, role: String, text: String, time: String? = null, vararg extra: Pair<String, Any>) =
        JSONObject().put("id", id).put("role", role).put("text", text).also { entry ->
            time?.let { entry.put("timestamp", it) }
            for ((name, value) in extra) entry.put(name, value)
        }

    @Test
    fun pairsParallelResultsWithTheirCallsByID() {
        val shown = blocks(listOf(
            entry("a1", "assistant", "Checking both.\n→ read {\"path\":\"a.txt\"}\n→ read {\"path\":\"b.txt\"}", "2026-12-01T10:00:00Z",
                "tool_call_ids" to org.json.JSONArray(listOf("ca", "cb"))),
            entry("r2", "toolResult", "bee", "2026-12-01T10:00:03Z", "tool_name" to "read", "tool_call_id" to "cb"),
            entry("r1", "toolResult", "ay", "2026-12-01T10:01:05Z", "tool_name" to "read", "tool_call_id" to "ca", "is_error" to true),
            entry("a2", "assistant", "Done."),
        ))
        assertEquals(listOf("Prose", "Call", "Call", "Prose"), shown.map { it::class.simpleName })
        val calls = shown.filterIsInstance<Call>()
        assertEquals(listOf("a.txt" to "ay", "b.txt" to "bee"), calls.map { it.summary to it.output?.text })
        assertEquals(listOf(true, false), calls.map { it.output?.failed })
    }

    // A Pi from before `tool_call_ids` sends no call IDs. Its results show on their own, in the order Pi wrote them.
    @Test
    fun showsResultsWithoutCallIDsOnTheirOwn() {
        val shown = blocks(listOf(
            entry("a1", "assistant", "→ read {\"path\":\"a.txt\"}\n→ read {\"path\":\"b.txt\"}"),
            entry("r2", "toolResult", "bee", null, "tool_name" to "read", "tool_call_id" to "cb"),
            entry("r1", "toolResult", "ay", null, "tool_name" to "read", "tool_call_id" to "ca"),
        ))
        assertEquals(listOf(null, null), shown.filterIsInstance<Call>().map { it.output })
        assertEquals(listOf("bee", "ay"), shown.filterIsInstance<Output>().map { it.text })
    }

    @Test
    fun marksTheTextThatEndsEachTurnAndHidesRepeatedModels() {
        val shown = blocks(listOf(
            entry("m1", "model", "openai/gpt"),
            entry("u1", "user", "Go"),
            entry("a1", "assistant", "Looking.\n→ bash {\"command\":\"ls\"}"),
            entry("a2", "assistant", "Found it."),
            entry("m2", "model", "openai/gpt"),
            entry("u2", "user", "Thanks"),
        )).filterIsInstance<Prose>()
        assertEquals(listOf("model", "user", "assistant", "assistant", "user"), shown.map { it.role })
        assertEquals(listOf(false, true, false, true, true), shown.map { it.last })
    }

    @Test
    fun showsAnyToolByItsFirstTextArgument() {
        val shown = blocks(listOf(entry("a1", "assistant",
            "→ deploy_site {\"retries\":2,\"target\":\"prod\\nnow\",\"notes\":\"x\"}\n→ cut_tool {\"input\":\"*** Begin Patch\\n+add…")))
        val (deploy, cut) = shown.map { it as Call }
        assertEquals("deploy_site", deploy.name)
        assertEquals("prod now", deploy.summary)
        assertEquals(listOf("retries" to "2", "target" to "prod\nnow", "notes" to "x"), deploy.fields())
        // The Machine cut these arguments, so they are no longer JSON. They show as written.
        assertEquals("{\"input\":\"*** Begin Patch\\n+add…", cut.summary)
        assertEquals(listOf("" to "{\"input\":\"*** Begin Patch\\n+add…"), cut.fields())
    }

    // Pi's terminal notices for cache misses, with the same labels and numbers.
    @Test
    fun showsACacheMissBeforeTheReplyThatPaidForIt() {
        val miss = { idle: Long, changed: Boolean, cost: Double -> JSONObject().put("tokens", 85_300).put("cost", cost)
            .put("idle_ms", idle).put("model_changed", changed) }
        val shown = blocks(listOf(
            entry("a1", "assistant", "Done.", null, "cache_miss" to miss(720_000, false, 0.42)),
            entry("a2", "assistant", "Again.", null, "cache_miss" to miss(1_000, true, 0.004)),
            entry("a3", "assistant", "Once more.", null, "cache_miss" to miss(1_000, false, 0.2)),
        )).filterIsInstance<Prose>()
        assertEquals(listOf("cache_miss", "assistant", "cache_miss", "assistant", "cache_miss", "assistant"), shown.map { it.role })
        assertEquals(listOf("Cache miss after 12m idle: 85k tokens re-billed (~\$0.42)",
            "Cache miss after model switch: 85k tokens re-billed", "Cache miss: 85k tokens re-billed (~\$0.20)"),
            shown.filter { it.role == "cache_miss" }.map { it.text })
    }

    // The context meter matches Pi's footer.
    @Test
    fun labelsContextUseAsPiFooterDoes() {
        fun label(tokens: Long?, window: Long, percent: Double?) = PiContext.from(JSONObject().put("tokens", tokens ?: JSONObject.NULL)
            .put("window", window).put("percent", percent ?: JSONObject.NULL).put("auto", true))!!.label
        assertEquals("14.1%/400k", label(56_400, 400_000, 14.1))
        assertEquals("?/1.0M", label(null, 1_000_000, null))
        assertEquals(listOf("999", "1.2k", "85k", "1.5M", "12M"), listOf(999L, 1_234L, 85_300L, 1_500_000L, 12_000_000L).map(::formatTokens))
    }

    @Test
    fun pairsAResultWithItsCallAcrossAnotherSendersMessage() {
        val shown = blocks(listOf(
            entry("a1", "assistant", "→ bash {\"command\":\"ls\"}", null, "tool_call_ids" to org.json.JSONArray(listOf("call1"))),
            entry("c1", "custom", "A background process finished.", null, "custom_type" to "anvil-task"),
            entry("r1", "toolResult", "files", null, "tool_name" to "bash", "tool_call_id" to "call1"),
        ))
        assertEquals(listOf("Call", "Prose"), shown.map { it::class.simpleName })
        assertEquals("files", (shown[0] as Call).output?.text)
    }
}
