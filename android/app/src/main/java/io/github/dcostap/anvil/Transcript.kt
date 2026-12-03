package io.github.dcostap.anvil

import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant

// What the conversation shows, built from `agent_transcript` entries. The Machine writes each tool call into the
// assistant text as one line, `→ name {json arguments}`, and lists the call IDs in `tool_call_ids`. Each result is a
// separate `toolResult` entry with the `tool_call_id` of its call. A Pi from before `tool_call_ids` sends no IDs; its
// results then show on their own, because a match by name or order can be wrong for parallel calls.
// Nothing here knows a tool by its name. Extensions add tools, and every tool shows the same way.

sealed interface Block { val key: String }

// Text from the user, the assistant, or another sender. `message` is its entry, for "Read more", time and copy.
// `last` is true for the last text before the user speaks again, or the newest text.
data class Prose(override val key: String, val role: String, val text: String, val message: JSONObject, val last: Boolean = false) : Block

// The tool calls and results between two pieces of text. `seconds` is the time from the first to the last step.
data class Activity(override val key: String, val steps: List<Step>, val seconds: Long?) : Block {
    val calls: Int get() = steps.count { it is Call }
    val failed: Int get() = steps.count { it is Call && it.output?.failed == true || it is Output && it.failed }
}

sealed interface Step { val key: String }

// `entry` is the assistant entry that holds the call. The Machine can cut long arguments; "Read more" loads the entry.
data class Call(override val key: String, val id: String, val name: String, val arguments: String, val entry: JSONObject,
    val output: Output? = null) : Step {
    val cut: Boolean get() = entry.optBoolean("capped") && parsed == null

    // The arguments as written, or null when the Machine cut them and they are no longer JSON.
    val parsed: JSONObject? get() = try { JSONObject(arguments) } catch (_: Exception) { null }

    // The first text argument on one line, for the folded row.
    val summary: String get() {
        val values = parsed ?: return arguments.oneLine()
        for (name in values.keys()) {
            val value = values.opt(name)
            if (value is String && value.isNotBlank()) return value.oneLine()
        }
        return if (values.length() == 0) "" else arguments.oneLine()
    }
}

data class Output(override val key: String, val message: JSONObject) : Step {
    val name: String get() = message.optString("tool_name")
    val failed: Boolean get() = message.optBoolean("is_error")
    val text: String get() = message.optString("text")
    val seconds: Double? get() = if (message.has("duration_ms")) message.optDouble("duration_ms") / 1000 else null
    // The start of the result on one line, for the folded row.
    val summary: String get() = text.take(300).oneLine()
}

private val callLine = Regex("""^→ (\S+) (\{.*)$""")

fun String.oneLine(): String = trim().replace(Regex("""\s+"""), " ")

// A diff shows its added and removed lines in colour. Other multi-line text shows as written.
fun String.looksLikeDiff(): Boolean = lineSequence().any { it.startsWith("@@") || it.startsWith("+++ ") || it.startsWith("--- ") }

private fun JSONObject.time(): Instant? = try { Instant.parse(optString("timestamp")) } catch (_: Exception) { null }

fun blocks(messages: List<JSONObject>): List<Block> {
    val blocks = mutableListOf<Block>()
    var steps: MutableList<Step>? = null
    var first: Instant? = null
    var last: Instant? = null
    var model = ""
    fun close() {
        val open = steps ?: return
        val seconds = if (first != null && last != null) (last!!.epochSecond - first!!.epochSecond).coerceAtLeast(0) else null
        blocks += Activity(open.first().key, open.toList(), seconds)
        steps = null; first = null; last = null
    }
    fun step(step: Step, message: JSONObject) {
        val time = message.time()
        if (steps == null) { steps = mutableListOf(); first = time }
        steps!! += step
        if (time != null) last = time
    }
    for (message in messages) {
        val id = message.optString("id")
        when (val role = message.optString("role")) {
            "toolResult" -> {
                val output = Output(id, message)
                val call = message.optString("tool_call_id").takeIf { it.isNotEmpty() }?.let { callId ->
                    steps?.indexOfFirst { it is Call && it.id == callId && it.output == null }?.takeIf { it >= 0 }
                }
                if (call == null) step(output, message)
                else { steps!![call] = (steps!![call] as Call).copy(output = output); message.time()?.let { last = it } }
            }
            "assistant" -> {
                val ids = message.optJSONArray("tool_call_ids")
                var calls = 0
                val prose = StringBuilder()
                var part = 0
                fun flush() {
                    if (prose.isBlank()) { prose.clear(); return }
                    close()
                    blocks += Prose("$id:${part++}", role, prose.toString().trim('\n'), message)
                    prose.clear()
                }
                for ((index, line) in message.optString("text").lines().withIndex()) {
                    val call = callLine.matchEntire(line)
                    if (call == null) { prose.appendLine(line); continue }
                    flush()
                    step(Call("$id:call:$index", ids?.optString(calls++).orEmpty(), call.groupValues[1], call.groupValues[2], message), message)
                }
                flush()
            }
            // A model or thinking change shows only when it changes something.
            "model", "thinking_level" -> {
                val text = role + message.optString("text")
                if (text == model) continue
                model = text
                close(); blocks += Prose(id, role, message.optString("text"), message)
            }
            else -> { close(); blocks += Prose(id, role, message.optString("text"), message) }
        }
    }
    close()
    // Mark the text that ends each turn: the last user or assistant text before the user speaks again.
    var turnEnd = true
    for (index in blocks.indices.reversed()) {
        val block = blocks[index] as? Prose ?: continue
        if (block.role == "user") { blocks[index] = block.copy(last = true); turnEnd = true }
        else if (block.role == "assistant" && turnEnd) { blocks[index] = block.copy(last = true); turnEnd = false }
    }
    return blocks
}

// Each argument as a name and a value. Text stays as written; other values show as JSON.
fun Call.fields(): List<Pair<String, String>> {
    val values = parsed ?: return listOf("" to arguments)
    return values.keys().asSequence().map { name ->
        name to when (val value = values.opt(name)) {
            is String -> value
            is JSONObject -> value.toString(2)
            is JSONArray -> value.toString(2)
            else -> value.toString()
        }
    }.toList()
}

fun duration(seconds: Long): String = when {
    seconds < 60 -> "${seconds}s"
    seconds < 3600 -> "${seconds / 60}m ${seconds % 60}s"
    else -> "${seconds / 3600}h ${seconds / 60 % 60}m"
}

// A tool's own time: tenths below ten seconds, as "0.4s".
fun shortDuration(seconds: Double): String =
    if (seconds < 10) "%.1fs".format(java.util.Locale.ROOT, seconds) else duration(seconds.toLong())
