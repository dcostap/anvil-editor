package io.github.dcostap.anvil

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith

// How `agent_transcript` entries become the text and tool rows of a conversation.
@RunWith(AndroidJUnit4::class)
class TranscriptTest {
    @Test
    fun findsImagePathsInProseAndSkipsUrls() {
        val text = "See `src/a.PNG` and C:\\art\\b.webp, https://example.com/web.jpg, ./a.gif and src/a.PNG. Then ../z.jpeg."
        assertEquals(listOf("src/a.PNG", "C:\\art\\b.webp", "./a.gif", "../z.jpeg"), imagePaths(text))
        assertEquals(emptyList<String>(), imagePaths("image.pn.md5xjpg image.pngx https://site/dir/image.webp"))
        assertEquals(listOf("a.png"), imagePaths("a".repeat(8192) + " a.png"))
    }

    private fun entry(id: String, role: String, text: String, time: String? = null, vararg extra: Pair<String, Any>) =
        JSONObject().put("id", id).put("role", role).put("text", text).also { entry ->
            time?.let { entry.put("timestamp", it) }
            for ((name, value) in extra) entry.put(name, value)
        }

    // A four-backtick fence shows a three-backtick block inside it, and only a fence of four closes it.
    @Test
    fun keepsAShorterFenceInsideALongerOne() {
        val text = "Use this:\n````markdown\n```kotlin\nwater(rose)\n```\n````\nDone."
        val parts = messageParts(text)
        assertEquals(listOf("Text", "Code", "Text"), parts.map { it::class.simpleName })
        val code = parts[1] as Part.Code
        assertEquals("markdown" to "```kotlin\nwater(rose)\n```", code.language to code.code)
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

    @Test
    fun distinguishesABackgroundTransferFromAFailedCommand() {
        val results = blocks(listOf(
            entry("r1", "toolResult", "", null, "tool_name" to "bash", "interrupted" to "timeout"),
            entry("r2", "toolResult", "", null, "tool_name" to "bash_bg_wait", "process_failed" to true),
        )).filterIsInstance<Output>()
        assertEquals(listOf(false, true), results.map { it.failed })
        assertEquals(listOf("Moved to background after timeout", null), results.map { it.interruption })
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
    fun keepsSeparateAnswersWithoutAnotherUserMessageAndHidesRepeatedModels() {
        val shown = blocks(listOf(
            entry("m1", "model", "openai/gpt"),
            entry("u1", "user", "Go"),
            entry("a1", "assistant", "Looking.\n→ bash {\"command\":\"ls\"}"),
            entry("a2", "assistant", "Found it."),
            entry("m2", "model", "openai/gpt"),
            entry("a3", "assistant", "One more thing."),
            entry("u2", "user", "Thanks"),
        )).filterIsInstance<Prose>()
        assertEquals(listOf("model", "user", "assistant", "assistant", "assistant", "user"), shown.map { it.role })
        assertEquals(listOf("Found it.", "One more thing."), shown.filter { it.role == "assistant" && it.endsEntry }.map { it.text })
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

    // The composer warns of the fullest usage limit above 80% that has not reset. Vanilla Pi sends no limits.
    @Test
    fun warnsOfTheFullestUsageLimitThatHasNotReset() {
        fun context(limits: JSONObject?) = PiContext.from(JSONObject().put("tokens", 1).put("window", 100).put("percent", 1.0)
            .put("auto", true).apply { limits?.let { put("limits", it) } })!!
        assertEquals(null, context(null).limits)
        val limits = context(JSONObject().put("name", "Codex").put("session", 91).put("sessionResetAt", 1_000)
            .put("weekly", 84).put("weeklyResetAt", 5_000)).limits!!
        assertEquals(listOf("5-hour" to 91, "Weekly" to 84), limits.windows.map { it.label to it.percent })
        assertEquals("5-hour", limits.warning(500)?.label)
        assertEquals("The 5-hour window reset", "Weekly", limits.warning(2_000)?.label)
        assertEquals(null, limits.warning(6_000))
        assertEquals(null, context(JSONObject().put("name", "Claude").put("weekly", 80)).limits!!.warning(0))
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

    // Antigravity's actions show as the Pi tool that does the same job, as on the desktop. Its status checks of its own
    // tasks show only when they fail. Other tools keep their own name.
    @Test
    fun showsAntigravityActionsAsThePiToolThatDoesTheSameJob() {
        val calls = listOf(
            """{"tool":"run_command","title":"cargo","kind":"execute","input":{"CommandLine":"cargo build --release"}}""",
            """{"tool":"read_file","title":"File a.ts","kind":"read","input":{"Path":"C:/repo/a.ts"},"paths":["C:/repo/a.ts"]}""",
            """{"tool":"replace_file_content","kind":"edit","input":{"TargetFile":"C:/repo/b.ts","ReplacementChunks":[]}}""",
            """{"tool":"write_to_file","kind":"edit","input":{"TargetFile":"C:/repo/c.ts","CodeContent":"x"}}""",
            """{"tool":"grep_search","kind":"search","input":{"Query":"TODO"}}""",
            """{"tool":"manage_task","title":"Run manage_task","kind":"other","input":{"Action":"status","TaskId":"t-1"}}""",
            """{"tool":"manage_task","title":"Run manage_task","kind":"other","input":{"Action":"status","TaskId":"t-2"}}""",
            """{"tool":"manage_task","title":"Run manage_task","kind":"other","input":{"Action":"kill","TaskId":"t-1"}}""",
        )
        val text = calls.joinToString("\n") { "→ agy_action $it" } + "\n→ read {\"path\":\"notes.md\"}"
        val ids = org.json.JSONArray(List(calls.size + 1) { "c$it" })
        val shown = blocks(listOf(entry("a1", "assistant", text, null, "tool_call_ids" to ids),
            entry("r6", "toolResult", "No such task", null, "tool_call_id" to "c6", "is_error" to true)))
        assertEquals(listOf("run" to "cargo build --release", "read" to "C:/repo/a.ts", "edit" to "C:/repo/b.ts",
            "write" to "C:/repo/c.ts", "grep" to "TODO", "manage_task" to "status", "manage_task" to "kill", "read" to "notes.md"),
            shown.filterIsInstance<Call>().map { it.view.name to it.view.summary })
        // A row shows a path in the Project from the Project's folder.
        assertEquals("src\\main.c", "C:\\Projects\\Garden\\src\\main.c".inside("C:\\Projects\\Garden"))
        assertEquals("src/a.ts", "c:/projects/garden/src/a.ts".inside("C:\\Projects\\Garden\\"))
        assertEquals("cargo build", "cargo build".inside("C:\\Projects\\Garden"))
    }

    // A summary shows its first goal while closed. Open, it shows its Markdown and its files as lists, without tags.
    @Test
    fun showsSummariesWithoutTheirTags() {
        val text = "<previous-summary>\n## Goal\n1. Make the **roses** grow.\n</previous-summary>\n\n<read-files>\nC:\\garden\\plan.md\n" +
            "</read-files>\n<modified-files>\nC:\\garden\\roses.txt\n</modified-files>"
        assertEquals("## Goal\n1. Make the **roses** grow.\n\n### Read files\n\n- C:\\garden\\plan.md\n\n### Changed files\n\n" +
            "- C:\\garden\\roses.txt", summaryMarkdown(text))
        assertEquals("Make the **roses** grow.", summaryPreview(summaryMarkdown(text)))
        assertEquals("Plain words", summaryPreview("Plain words"))
    }
}
