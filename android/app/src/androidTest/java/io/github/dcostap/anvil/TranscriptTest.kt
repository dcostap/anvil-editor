package io.github.dcostap.anvil

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith

// How `agent_transcript` entries become the text and tool groups of a conversation.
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
        assertEquals(listOf("Checking both.", "Done."), shown.filterIsInstance<Prose>().map { it.text })
        val activity = shown[1] as Activity
        val calls = activity.steps.map { it as Call }
        assertEquals(listOf("a.txt" to "ay", "b.txt" to "bee"), calls.map { it.summary to it.output?.text })
        assertEquals(2, activity.calls)
        assertEquals(1, activity.failed)
        assertEquals(65L, activity.seconds)
    }

    // A Pi from before `tool_call_ids` sends no call IDs. Its results show on their own, in the order Pi wrote them.
    @Test
    fun showsResultsWithoutCallIDsOnTheirOwn() {
        val shown = blocks(listOf(
            entry("a1", "assistant", "→ read {\"path\":\"a.txt\"}\n→ read {\"path\":\"b.txt\"}"),
            entry("r2", "toolResult", "bee", null, "tool_name" to "read", "tool_call_id" to "cb"),
            entry("r1", "toolResult", "ay", null, "tool_name" to "read", "tool_call_id" to "ca"),
        ))
        val steps = (shown.single() as Activity).steps
        assertEquals(listOf(null, null), steps.filterIsInstance<Call>().map { it.output })
        assertEquals(listOf("bee", "ay"), steps.filterIsInstance<Output>().map { it.text })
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
        val (deploy, cut) = (shown.single() as Activity).steps.map { it as Call }
        assertEquals("deploy_site", deploy.name)
        assertEquals("prod now", deploy.summary)
        assertEquals(listOf("retries" to "2", "target" to "prod\nnow", "notes" to "x"), deploy.fields())
        // The Machine cut these arguments, so they are no longer JSON. They show as written.
        assertEquals("{\"input\":\"*** Begin Patch\\n+add…", cut.summary)
        assertEquals(listOf("" to "{\"input\":\"*** Begin Patch\\n+add…"), cut.fields())
    }

    @Test
    fun aMessageFromAnotherSenderEndsTheToolGroup() {
        val shown = blocks(listOf(
            entry("a1", "assistant", "→ bash {\"command\":\"ls\"}"),
            entry("c1", "custom", "A background process finished.", null, "custom_type" to "anvil-task"),
            entry("r1", "toolResult", "files", null, "tool_name" to "bash"),
        ))
        assertEquals(listOf("Activity", "Prose", "Activity"), shown.map { it::class.simpleName })
    }
}
