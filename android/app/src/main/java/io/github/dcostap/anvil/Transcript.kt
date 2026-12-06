package io.github.dcostap.anvil

import org.json.JSONArray
import org.json.JSONObject

// What the conversation shows, built from `agent_transcript` entries. The Machine writes each tool call into the
// assistant text as one line, `→ name {json arguments}`, and lists the call IDs in `tool_call_ids`. Each result is a
// separate `toolResult` entry with the `tool_call_id` of its call, and shows in the row of its call. A Pi from before
// `tool_call_ids` sends no IDs; its results then show on their own, because a match by name or order can be wrong for parallel calls.
// Nothing here knows a tool by its name. Extensions add tools, and every tool shows the same way.

sealed interface Block { val key: String }

// Text from the user, the assistant, or another sender. `message` is its entry, for "Read more", time and copy.
// `last` is true for the last text before the user speaks again, or the newest text.
data class Prose(override val key: String, val role: String, val text: String, val message: JSONObject, val last: Boolean = false) : Block

// A tool call, or a result without its call. Each shows as its own row.
sealed interface Step : Block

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

// The images of an entry, by the names that Pi gave them (`agent_transcript` with `images`).
val JSONObject.images: List<String> get() = optJSONArray("images")?.let { names -> List(names.length()) { names.optString(it) } }.orEmpty()

// Pi writes "[image]" for each image of an entry. The phone shows the images themselves.
fun String.withoutImageMarks(): String = lines().filterNot { it.trim() == "[image]" }.joinToString("\n").trim()

// A file that this phone or a desktop paste sent: its path in the Machine's paste folder (`files.put_temp`), on its
// own line. The value is the file name.
val PASTE = Regex("""^"?(?:[A-Za-z]:)?[\\/].*[\\/]anvil-pastes[\\/][^\\/]+[\\/]([^\\/"]+)"?$""")

// A message as the transcript can show it. Pi turns a pasted image path into an image, which shows as "[image]".
fun comparable(text: String): String = text.replace("\r\n", "\n").lines()
    .filterNot { it.trim() == "[image]" || PASTE.matches(it.trim()) }.joinToString("\n").replace(Regex("\n{3,}"), "\n\n").trim()

// Image files that a text names, as written, such as "out/chart.png" or "C:\shots\a.jpg". Web addresses do not count.
private val IMAGE_PATH = Regex("""(?:[A-Za-z]:[\\/])?[\w.\-\\/]*[\w\-]\.(?:png|jpe?g|gif|webp)\b""", RegexOption.IGNORE_CASE)
fun imagePaths(text: String): List<String> =
    IMAGE_PATH.findAll(text.replace(Regex("""\w+://\S+"""), " ")).map { it.value }.distinct().take(4).toList()

private val callLine = Regex("""^→ (\S+) (\{.*)$""")

fun String.oneLine(): String = trim().replace(Regex("""\s+"""), " ")

// A diff shows its added and removed lines in colour. Other multi-line text shows as written.
fun String.looksLikeDiff(): Boolean = lineSequence().any { it.startsWith("@@") || it.startsWith("+++ ") || it.startsWith("--- ") }

fun blocks(messages: List<JSONObject>): List<Block> {
    val blocks = mutableListOf<Block>()
    var model = ""
    for (message in messages) {
        val id = message.optString("id")
        when (val role = message.optString("role")) {
            "toolResult" -> {
                val output = Output(id, message)
                val callId = message.optString("tool_call_id")
                val call = if (callId.isEmpty()) -1 else blocks.indexOfLast { it is Call && it.id == callId && it.output == null }
                if (call < 0) blocks += output else blocks[call] = (blocks[call] as Call).copy(output = output)
            }
            "assistant" -> {
                // Pi's notice for a cache miss goes before the reply that paid for it.
                message.optJSONObject("cache_miss")?.let { blocks += Prose("$id:cache", "cache_miss", cacheMissText(it), message) }
                val ids = message.optJSONArray("tool_call_ids")
                var calls = 0
                val prose = StringBuilder()
                var part = 0
                fun flush() {
                    if (prose.isNotBlank()) blocks += Prose("$id:${part++}", role, prose.toString().trim('\n'), message)
                    prose.clear()
                }
                for ((index, line) in message.optString("text").lines().withIndex()) {
                    val call = callLine.matchEntire(line)
                    if (call == null) { prose.appendLine(line); continue }
                    flush()
                    blocks += Call("$id:call:$index", ids?.optString(calls++).orEmpty(), call.groupValues[1], call.groupValues[2], message)
                }
                flush()
            }
            // A model or thinking change shows only when it changes something.
            "model", "thinking_level" -> {
                val text = role + message.optString("text")
                if (text == model) continue
                model = text
                blocks += Prose(id, role, message.optString("text"), message)
            }
            else -> blocks += Prose(id, role, message.optString("text"), message)
        }
    }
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
