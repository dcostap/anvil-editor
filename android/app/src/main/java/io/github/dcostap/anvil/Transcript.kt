package io.github.dcostap.anvil

import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant

// What the conversation shows, built from `agent_transcript` entries. The Machine writes each tool call into the
// assistant text as one line, `→ name {json arguments}`, and each result as a separate `toolResult` entry. Calls
// carry no ID, so a result is never matched to a call: both show in the order that Pi wrote them.
// Nothing here knows a tool by its name. Extensions add tools, and every tool shows the same way.

sealed interface Block { val key: String }

// Text from the user, the assistant, or another sender. `message` is its entry, for "Read more".
data class Prose(override val key: String, val role: String, val text: String, val message: JSONObject) : Block

// The tool calls and results between two pieces of text. `seconds` is the time from the first to the last step.
data class Activity(override val key: String, val steps: List<Step>, val seconds: Long?) : Block {
    val calls: Int get() = steps.count { it is Call }
    val failed: Int get() = steps.count { it is Output && it.failed }
}

sealed interface Step { val key: String }

data class Call(override val key: String, val name: String, val arguments: String) : Step {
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
        val role = message.optString("role")
        when (role) {
            "toolResult" -> step(Output(id, message), message)
            "assistant" -> {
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
                    step(Call("$id:call:$index", call.groupValues[1], call.groupValues[2]), message)
                }
                flush()
            }
            else -> { close(); blocks += Prose(id, role, message.optString("text"), message) }
        }
    }
    close()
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
