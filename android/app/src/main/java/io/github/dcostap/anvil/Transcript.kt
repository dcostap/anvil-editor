package io.github.dcostap.anvil

import org.json.JSONArray
import org.json.JSONObject

// What the conversation shows, built from `agent_transcript` entries. The Machine writes each tool call into the
// assistant text as one line, `→ name {json arguments}`, and lists the call IDs in `tool_call_ids`. Each result is a
// separate `toolResult` entry with the `tool_call_id` of its call, and shows in the row of its call. A Pi from before
// `tool_call_ids` sends no IDs; its results then show on their own, because a match by name or order can be wrong for parallel calls.
// Every tool shows the same way, by its name and its first text argument. One tailored exception: the owner's
// Antigravity bridge reports each of agy's own actions as an `agy_action` call, which shows as the Pi tool that does
// the same job (`agyView`). Without that bridge, nothing changes.

sealed interface Block { val key: String }

// Only the selected process carries the command and recent output. These are live, not transcript entries.
internal data class BackgroundCommand(val id: String, val title: String, val seconds: Long,
    val command: String?, val cwd: String, val preview: String)

internal fun JSONObject.backgroundCommands(): List<BackgroundCommand> {
    val rows = optJSONArray("background") ?: return emptyList()
    return (0 until rows.length()).mapNotNull { index ->
        val row = rows.optJSONObject(index) ?: return@mapNotNull null
        val id = row.optString("id").ifBlank { return@mapNotNull null }
        BackgroundCommand(id, row.optString("title").ifBlank { id }, row.optLong("elapsed_ms") / 1000,
            row.opt("command") as? String, row.optString("cwd"), row.optString("preview"))
    }
}

// Text from the user, the assistant, or another sender. `message` is its entry, for "Read more", time and copy.
// An assistant entry can end in text or a tool call. A later entry never changes which it was.
data class Prose(override val key: String, val role: String, val text: String, val message: JSONObject, val endsEntry: Boolean = true) : Block

// A tool call, or a result without its call. Each shows as its own row.
sealed interface Step : Block

// `entry` is the assistant entry that holds the call. The Machine can cut long arguments; "Read more" loads the entry.
data class Call(override val key: String, val id: String, val name: String, val arguments: String, val entry: JSONObject,
    val output: Output? = null) : Step {
    val cut: Boolean get() = entry.optBoolean("capped") && parsed == null

    // The arguments as written, or null when the Machine cut them and they are no longer JSON.
    val parsed: JSONObject? get() = try { JSONObject(arguments) } catch (_: Exception) { null }

    // The name and summary that the folded row shows.
    val bridgeView: ToolView? get() = if (name == "agy_action") parsed?.let(::agyView) else null
    val view: ToolView get() = bridgeView ?: ToolView(name, summary)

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

// How a call shows in its folded row. `hidden` marks a call that shows only when it fails.
data class ToolView(val name: String, val summary: String, val hidden: Boolean = false)

// An Antigravity action as the Pi tool that does the same job, from its kind and input, as the desktop's `tool-rows`
// extension shows it. agy's status checks of its own background tasks are hidden.
private fun agyView(args: JSONObject): ToolView {
    val input = args.optJSONObject("input") ?: JSONObject()
    fun text(vararg keys: String) = keys.firstNotNullOfOrNull { key -> (input.opt(key) as? String)?.takeIf { it.isNotEmpty() } }
    val tool = args.optString("tool").ifEmpty { "agy" }
    val title = args.optString("title")
    val path = (args.optJSONArray("paths")?.opt(0) as? String)?.takeIf { it.isNotEmpty() }
        ?: text("Path", "AbsolutePath", "TargetFile", "FilePath", "DirectoryPath", "path", "file_path")
    if (tool == "manage_task" && text("Action").equals("status", ignoreCase = true)) return ToolView(tool, "status", hidden = true)
    when (args.optString("kind")) {
        "execute" -> return ToolView("run", (text("CommandLine", "Command", "command") ?: title).oneLine())
        "read" -> if (path != null) return ToolView("read", path)
        "edit" -> if (path != null) {
            val writes = listOf("CodeContent", "Content", "content").any { input.opt(it) is String }
            return ToolView(if (writes) "write" else "edit", path)
        }
        "search" -> {
            val pattern = text("Query", "Pattern", "query", "pattern")
            if (tool == "search_web") return ToolView(tool, (pattern ?: title).oneLine())
            if (pattern != null) return ToolView("grep", pattern.oneLine())
        }
        "fetch" -> text("Url", "url")?.let { return ToolView("fetch", it) }
    }
    // Other actions keep agy's tool name. A title like "Run manage_task" says nothing more.
    val first = input.keys().asSequence().mapNotNull { input.opt(it) as? String }.firstOrNull()
    return ToolView(tool, (if (title.isNotEmpty() && title != "Run $tool") title else first ?: "").oneLine())
}

data class Output(override val key: String, val message: JSONObject) : Step {
    val name: String get() = message.optString("tool_name")
    val failed: Boolean get() = message.optBoolean("is_error") || message.optBoolean("process_failed")
    val interruption: String? get() = when (message.optString("interrupted")) {
        "steer" -> if (name == "bash") "Moved to background" else "Wait interrupted"
        "timeout" -> if (name == "bash") "Moved to background after timeout" else "Wait timed out"
        "stopped" -> "Command stopped"
        else -> null
    }
    val text: String get() = message.optString("text")
    val seconds: Double? get() = if (message.has("duration_ms")) message.optDouble("duration_ms") / 1000 else null
    // The start of the result on one line, for the folded row.
    val summary: String get() = text.take(300).oneLine()
}

// The images of an entry, by the names that Pi gave them (`agent_transcript` with `images`).
val JSONObject.images: List<String> get() = optJSONArray("images")?.let { names -> List(names.length()) { names.optString(it) } }.orEmpty()

// Pi writes "[image]" for each image of an entry, and a size note for each image that it made smaller. The phone
// shows the images themselves.
private val SIZE_NOTE = Regex("""^\[Image: original \d+x\d+, displayed at \d+x\d+\..*]$""")
private fun isImageMark(line: String) = line.trim().let { it == "[image]" || SIZE_NOTE.matches(it) }
fun String.withoutImageMarks(): String = lines().filterNot(::isImageMark).joinToString("\n").trim()

// A file that this phone or a desktop paste sent: its path in the Machine's paste folder (`files.put_temp`), on its
// own line. The value is the file name.
val PASTE = Regex("""^@?"?(?:[A-Za-z]:)?[\\/].*[\\/]anvil-pastes[\\/][^\\/]+[\\/]([^\\/"]+)"?$""")
private val AUDIO_LABEL = Regex("""^\[Audio: ([^\\/]+) #[a-f0-9]{12}]$""")
private val MISSING_AUDIO = Regex("""^\[Audio unavailable: ([^\\/]+)]$""")
fun attachmentName(line: String) = (PASTE.matchEntire(line) ?: AUDIO_LABEL.matchEntire(line))?.groupValues?.get(1)

// A message as the transcript can show it. Pi turns a pasted image path into an image, which shows as "[image]".
fun comparable(text: String): String = text.replace("\r\n", "\n").lines()
    .mapNotNull { line ->
        // Leave an unavailable recording visible as a warning, but match its outbox entry.
        val name = attachmentName(line.trim()) ?: MISSING_AUDIO.matchEntire(line.trim())?.groupValues?.get(1)
        when {
            isImageMark(line) -> null
            name == null -> line
            name.isAudioFile() -> name
            else -> null
        }
    }.joinToString("\n").replace(Regex("\n{3,}"), "\n\n").trim()

// Pi's summary of earlier turns as Markdown. Pi lists the files that the turns read and changed in `<read-files>` and
// `<modified-files>`; they show as lists. Other tags, such as the `<previous-summary>` around an older summary, go.
private val SUMMARY_TAG = Regex("""^<(/?)([a-z][a-z-]*)>(.*)$""")
private val FILE_LISTS = mapOf("read-files" to "Read files", "modified-files" to "Changed files")
fun summaryMarkdown(text: String): String {
    val out = StringBuilder()
    var listing = false
    for (line in text.replace("\r\n", "\n").lines()) {
        val tag = SUMMARY_TAG.matchEntire(line.trim())
        val rest = if (tag == null) line else tag.groupValues[3]
        if (tag != null) {
            val title = FILE_LISTS[tag.groupValues[2]]
            listing = tag.groupValues[1].isEmpty() && title != null
            if (listing) out.append("\n### ").append(title).append("\n\n")
            if (rest.isBlank()) continue
        }
        out.append(if (listing && rest.isNotBlank()) "- " + rest.trim() else rest).append('\n')
    }
    return out.toString().replace(Regex("\n{3,}"), "\n\n").trim()
}

// The first line of a summary that is not a heading, such as its first goal, for a closed summary.
fun summaryPreview(markdown: String): String = markdown.lineSequence().map { it.trim() }
    .firstOrNull { it.isNotEmpty() && !it.startsWith("#") }?.replace(Regex("""^(\d+\.|[-*])\s+"""), "").orEmpty()

// Image files that a text names, as written, such as "out/chart.png" or "C:\shots\a.jpg". Web addresses do not count.
// Try each run of path characters once. Retrying at every character makes long identifiers quadratic.
private val IMAGE_PATH = Regex("""(?:[A-Za-z]:[\\/]|(?<![\w.\-\\/]))[\w.\-\\/]*[\w\-]\.(?:png|jpe?g|gif|webp)\b""", RegexOption.IGNORE_CASE)
private val URL = Regex("""(?<!\w)\w+://\S+""")
fun imagePaths(text: String): List<String> =
    IMAGE_PATH.findAll(if ("://" in text) text.replace(URL, " ") else text).map { it.value }.distinct().take(4).toList()

private val callLine = Regex("""^→ (\S+) (\{.*)$""")

private val WHITESPACE = Regex("""\s+""")
fun String.oneLine(): String = trim().replace(WHITESPACE, " ")

// A path in the Project `root` as a path from the root, such as "src\main.c". Other text stays.
fun String.inside(root: String): String {
    val prefix = root.replace('\\', '/').trimEnd('/') + "/"
    return if (prefix.length > 1 && replace('\\', '/').startsWith(prefix, ignoreCase = true)) substring(prefix.length) else this
}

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
                message.optJSONObject("cache_miss")?.let { blocks += Prose("$id:cache", "cache_miss", cacheMissText(it), message, endsEntry = false) }
                val ids = message.optJSONArray("tool_call_ids")
                var calls = 0
                val prose = StringBuilder()
                var part = 0
                fun flush(endsEntry: Boolean) {
                    if (prose.isNotBlank()) blocks += Prose("$id:${part++}", role, prose.toString().trim('\n'), message, endsEntry)
                    prose.clear()
                }
                for ((index, line) in message.optString("text").lines().withIndex()) {
                    val call = callLine.matchEntire(line)
                    if (call == null) { prose.appendLine(line); continue }
                    flush(endsEntry = false)
                    blocks += Call("$id:call:$index", ids?.optString(calls++).orEmpty(), call.groupValues[1], call.groupValues[2], message)
                }
                flush(endsEntry = true)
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
    // Only the bridge hides calls. Don't parse every tool's JSON to find those few rows.
    blocks.removeAll { it is Call && it.output?.failed != true && it.bridgeView?.hidden == true }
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
